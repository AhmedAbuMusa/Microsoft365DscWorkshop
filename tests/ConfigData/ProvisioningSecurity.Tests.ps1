Describe 'Certificate credential lifecycle safeguards' {
    BeforeAll {
        . "$PSScriptRoot\..\..\lab\Azure\CertificateLifecycle.ps1"
        function Get-MgApplication { [CmdletBinding()]param($ApplicationId,$Property) }
        function Update-MgApplication { [CmdletBinding()]param($ApplicationId,$BodyParameter) }
        function Test-M365DscSecret { param($Name) }
        function Get-M365DscStoredCertificate { param($EnvironmentName,$IdentityName,$RecordPrefix,[switch]$AllowExpired) }
        function Set-M365DscSecret { param($Name,$Value,$Attachment) }
        function Remove-M365DscPendingCertificate { param($EnvironmentName,$IdentityName) }
        function New-M365DscIdentity { param($Name,[switch]$GenereateCertificate,[switch]$PassThru) }
        function ConvertTo-M365DscSecureString {
            param([string]$Value)
            $secure = [securestring]::new()
            foreach ($character in $Value.ToCharArray()) { $secure.AppendChar($character) }
            $secure.MakeReadOnly()
            return $secure
        }
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=SyntheticRotation', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $certificate = $request.CreateSelfSigned([DateTimeOffset]::Now.AddMinutes(-1), [DateTimeOffset]::Now.AddDays(365).AddMinutes(-1))
    }
    AfterAll { $certificate.Dispose(); $rsa.Dispose() }
    BeforeEach {
        $events = [Collections.Generic.List[string]]::new()
        $arguments = @{ EnvironmentName='Dev';IdentityName='Automation';ApplicationName='synthetic';ApplicationId='app';TenantId='tenant' }
        Mock Write-Warning {}
        Mock Get-MgApplication {
            @{KeyCredentials=@(@{KeyId='preserve-old';Key=[byte[]]@(1,2);Type='AsymmetricX509Cert';Usage='Verify'})}
        }
        Mock Update-MgApplication {}
        Mock Test-M365DscSecret { $Name -like 'Certificate/*' -or $Name -like 'PendingCertificate/*' }
        Mock Get-M365DscStoredCertificate {
            $password = ConvertTo-SecureString 'synthetic-only' -AsPlainText -Force
            if ($RecordPrefix -eq 'PendingCertificate') {
                return @{Thumbprint='new';NotBefore=[DateTime]::Now.AddDays(-1);NotAfter=[DateTime]::Now.AddDays(364);Pfx=[byte[]]@(1,2);Password=$password}
            }
            @{Thumbprint='old';NotBefore=[DateTime]::Now.AddDays(-100);NotAfter=[DateTime]::Now.AddDays(600);Pfx=[byte[]]@(1,2);Password=$password}
        }
        Mock Set-M365DscSecret { $events.Add("save:$Name") }
        Mock Remove-M365DscPendingCertificate { $events.Add('clear-pending') }
        Mock New-M365DscIdentity { throw 'An existing staged candidate should be reused.' }
        Mock Test-M365DscCertificateAuthentication { $events.Add('authenticate') }
    }

    It 'Preserves existing Entra certificates when adding a compliant replacement' {
        Add-M365DscApplicationCertificate -ApplicationObjectId object-id -Certificate $certificate
        Should -Invoke Update-MgApplication -Times 1 -Exactly -ParameterFilter {
            $ApplicationId -eq 'object-id' -and $BodyParameter.keyCredentials.Count -eq 2 -and
            $BodyParameter.keyCredentials[0].keyId -eq 'preserve-old' -and
            ($BodyParameter.keyCredentials[1].endDateTime - $BodyParameter.keyCredentials[1].startDateTime).TotalDays -le 380
        }
    }

    It 'Refuses to overwrite a collection when Graph does not return the existing public key' {
        Mock Get-MgApplication { @{KeyCredentials=@(@{KeyId='unavailable'})} }
        { Add-M365DscApplicationCertificate -ApplicationObjectId object-id -Certificate $certificate } | Should -Throw '*Cannot preserve existing certificate*'
        Should -Invoke Update-MgApplication -Times 0
    }

    It 'Requires planned rotation for certificates with validity above 380 days' {
        { Set-M365DscRegistrationCertificate @arguments } | Should -Throw '*validity period above 380 days*'
        Should -Invoke Set-M365DscSecret -Times 0
    }

    It 'Accepts exactly 380 days but rejects 381 days when adding a replacement' {
        foreach ($days in 380,381) {
            $start = [DateTimeOffset]::Now.AddMinutes(-1)
            $boundary = $request.CreateSelfSigned($start, $start.AddDays($days))
            try {
                if ($days -eq 380) { Add-M365DscApplicationCertificate -ApplicationObjectId boundary-id -Certificate $boundary }
                else {
                    { Add-M365DscApplicationCertificate -ApplicationObjectId boundary-id -Certificate $boundary } | Should -Throw '*no greater than 380 days*'
                }
            }
            finally { $boundary.Dispose() }
        }
        Should -Invoke Update-MgApplication -Times 1 -Exactly
    }

    It 'Archives the old PFX and validates the staged replacement before promoting it' {
        $stored = Set-M365DscRegistrationCertificate @arguments -RotateCredentials
        try {
            @($events) | Should -Be @('save:CertificateHistory/Dev/Automation/old','authenticate','save:Certificate/Dev/Automation','clear-pending')
            $stored.Thumbprint | Should -Be new
            Should -Invoke New-M365DscIdentity -Times 0
        }

        Describe 'Certificate application-only token validation' {
            BeforeAll {
                . "$PSScriptRoot\..\..\lab\Azure\CertificateLifecycle.ps1"
            }
            It 'Signs a short-lived client assertion with the staged private key without returning a token' {
                $rsa = [Security.Cryptography.RSA]::Create(2048)
                $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
                    'CN=SyntheticTokenValidation', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
                    [Security.Cryptography.RSASignaturePadding]::Pkcs1)
                $start = [DateTimeOffset]::Now.AddMinutes(-1)
                $cert = $request.CreateSelfSigned($start,$start.AddDays(365))
                $password = ConvertTo-SecureString 'synthetic-only-pfx' -AsPlainText -Force
                $stored = @{ Pfx = $cert.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx,$password); Password = $password }
                Mock Invoke-RestMethod {
                    param($Uri,$Body)
                    $parts = $Body.client_assertion.Split('.')
                    $parts.Count | Should -Be 3
                    $decode = {
                        param([string]$Text)
                        $base64 = $Text.Replace('-','+').Replace('_','/')
                        [Convert]::FromBase64String($base64.PadRight([int]([Math]::Ceiling($base64.Length / 4.0) * 4),'='))
                    }
                    $claims = [Text.Encoding]::UTF8.GetString((& $decode $parts[1])) | ConvertFrom-Json
                    $claims.aud | Should -Be $Uri
                    $claims.iss | Should -Be synthetic-app
                    $claims.sub | Should -Be synthetic-app
                    ($claims.exp - $claims.nbf) | Should -BeLessOrEqual 360
                    $rsa.VerifyData([Text.Encoding]::UTF8.GetBytes("$($parts[0]).$($parts[1])"), (& $decode $parts[2]),
                        [Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1) | Should -BeTrue
                    @{access_token='synthetic-only-not-returned'}
                }
                try {
                    Test-M365DscCertificateAuthentication -TenantId synthetic-tenant -ApplicationId synthetic-app -StoredCertificate $stored | Should -BeNullOrEmpty
                    Should -Invoke Invoke-RestMethod -Times 1 -Exactly
                }
                finally {
                    $password.Dispose()
                    [Array]::Clear($stored.Pfx,0,$stored.Pfx.Length)
                    $cert.Dispose()
                    $rsa.Dispose()
                }
            }
        }
        finally { $stored.Password.Dispose() }
    }

    It 'Does not promote or discard the staged certificate on authentication failure' {
        Mock Test-M365DscCertificateAuthentication { throw 'Replacement authentication failed' }
        { Set-M365DscRegistrationCertificate @arguments -RotateCredentials } | Should -Throw '*authentication failed*'
        Should -Invoke Set-M365DscSecret -Times 0 -ParameterFilter { $Name -eq 'Certificate/Dev/Automation' }
        Should -Invoke Remove-M365DscPendingCertificate -Times 0
    }

    It 'Does not authenticate or promote a noncompliant staged certificate' {
        Mock Get-M365DscStoredCertificate {
            @{Thumbprint='old';NotBefore=[DateTime]::Now.AddDays(-1);NotAfter=[DateTime]::Now.AddDays(700);Pfx=[byte[]]@(1);Password=(ConvertTo-SecureString 'synthetic' -AsPlainText -Force)}
        }
        { Set-M365DscRegistrationCertificate @arguments -RotateCredentials } | Should -Throw '*Pending certificate*380-day*'
        Should -Invoke Test-M365DscCertificateAuthentication -Times 0
    }
}
