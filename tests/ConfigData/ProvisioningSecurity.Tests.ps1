Describe 'Certificate credential lifecycle safeguards' {
    BeforeAll {
        . "$PSScriptRoot\..\..\lab\Azure\CertificateLifecycle.ps1"
        function Get-MgApplication { [CmdletBinding()]param($ApplicationId,$Property,$Filter) }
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
            @{Id='object-id';KeyCredentials=@(@{KeyId='preserve-old';Key=[byte[]]@(1,2);CustomKeyIdentifier=[byte[]]@(3,4);Type='AsymmetricX509Cert';Usage='Verify'})}
        }
        Mock Update-MgApplication { $events.Add('register-certificate') }
        Mock Test-M365DscSecret { $Name -like 'Certificate/*' -or $Name -like 'PendingCertificate/*' }
        Mock Get-M365DscStoredCertificate {
            $password = ConvertTo-SecureString 'synthetic-only' -AsPlainText -Force
            if ($RecordPrefix -eq 'PendingCertificate') {
                return @{Thumbprint=$certificate.Thumbprint;NotBefore=$certificate.NotBefore;NotAfter=$certificate.NotAfter;Pfx=$certificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx,$password);Password=$password}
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
            [Convert]::ToBase64String($BodyParameter.keyCredentials[0].customKeyIdentifier) -eq [Convert]::ToBase64String([byte[]]@(3,4)) -and
            ($BodyParameter.keyCredentials[1].endDateTime - $BodyParameter.keyCredentials[1].startDateTime).TotalDays -le 380
        }
    }

    It 'Refuses to overwrite a collection when Graph does not return the existing public key' {
        Mock Get-MgApplication { @{KeyCredentials=@(@{KeyId='unavailable'})} }
        { Add-M365DscApplicationCertificate -ApplicationObjectId object-id -Certificate $certificate } | Should -Throw '*Cannot preserve existing certificate*'
        Should -Invoke Update-MgApplication -Times 0
    }

    It 'Does not append a duplicate when the candidate public key is already registered' {
        Mock Get-MgApplication {
            @{KeyCredentials=@(@{Key=$certificate.RawData;Type='AsymmetricX509Cert';Usage='Verify'})}
        }
        Add-M365DscApplicationCertificate -ApplicationObjectId object-id -Certificate $certificate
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
            @($events) | Should -Be @('save:CertificateHistory/Dev/Automation/old','register-certificate','authenticate','save:Certificate/Dev/Automation','clear-pending')
            $stored.Thumbprint | Should -Be $certificate.Thumbprint
            Should -Invoke Get-MgApplication -Times 1 -Exactly -ParameterFilter { $Filter -eq "appId eq 'app'" }
            Should -Invoke New-M365DscIdentity -Times 0
        }
        finally { $stored.Password.Dispose() }
    }

    It 'Does not promote or discard the staged certificate on authentication failure' {
        Mock Test-M365DscCertificateAuthentication { throw 'Replacement authentication failed' }
        { Set-M365DscRegistrationCertificate @arguments -RotateCredentials } | Should -Throw '*authentication failed*'
        Should -Invoke Set-M365DscSecret -Times 0 -ParameterFilter { $Name -eq 'Certificate/Dev/Automation' }
        Should -Invoke Remove-M365DscPendingCertificate -Times 0
    }

    It 'Repairs a pending first-registration certificate before authenticating without generating another key' {
        Mock Test-M365DscSecret { $Name -like 'PendingCertificate/*' }
        $stored = Set-M365DscRegistrationCertificate @arguments
        try {
            @($events) | Should -Be @('register-certificate','authenticate','save:Certificate/Dev/Automation','clear-pending')
            Should -Invoke Update-MgApplication -Times 1 -Exactly -ParameterFilter {
                $ApplicationId -eq 'object-id' -and
                [Convert]::ToBase64String($BodyParameter.keyCredentials[1].key) -eq [Convert]::ToBase64String($certificate.RawData)
            }
            Should -Invoke New-M365DscIdentity -Times 0
        }
        finally { $stored.Password.Dispose() }
    }

    It 'Retains pending credentials without authenticating when registration repair fails' {
        Mock Update-MgApplication { throw 'Synthetic registration repair failure' }
        { Set-M365DscRegistrationCertificate @arguments -RotateCredentials } | Should -Throw '*registration repair failure*'
        Should -Invoke Test-M365DscCertificateAuthentication -Times 0
        Should -Invoke Set-M365DscSecret -Times 0 -ParameterFilter { $Name -eq 'Certificate/Dev/Automation' }
        Should -Invoke Remove-M365DscPendingCertificate -Times 0
    }

    It 'Stops pending recovery when the target app lookup returns <Count> applications' -TestCases @(
        @{ Count = 0 }, @{ Count = 2 }
    ) {
        param($Count)
        Mock Get-MgApplication { @(for ($i = 0; $i -lt $Count; $i++) { @{Id="object-$i"} }) } -ParameterFilter { $Filter }
        { Set-M365DscRegistrationCertificate @arguments -RotateCredentials } | Should -Throw '*uniquely resolve*'
        Should -Invoke Update-MgApplication -Times 0
        Should -Invoke Test-M365DscCertificateAuthentication -Times 0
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

Describe 'Certificate application-only token validation' {
    BeforeAll {
        . "$PSScriptRoot\..\..\lab\Azure\CertificateLifecycle.ps1"
        function New-SyntheticTokenError {
            param(
                [string]$Description = 'AADSTS700027: The certificate is not registered. [Reason - The key was not found.]',
                [Net.HttpStatusCode]$StatusCode = [Net.HttpStatusCode]::Unauthorized
            )
            $response = [Net.Http.HttpResponseMessage]::new($StatusCode)
            $exception = [Microsoft.PowerShell.Commands.HttpResponseException]::new('Synthetic token failure', $response)
            $record = [Management.Automation.ErrorRecord]::new(
                $exception, 'SyntheticTokenFailure', [Management.Automation.ErrorCategory]::AuthenticationError, $null)
            $record.ErrorDetails = [Management.Automation.ErrorDetails]::new(
                (@{ error = 'invalid_client'; error_description = $Description } | ConvertTo-Json -Compress))
            return $record
        }
    }
    BeforeEach {
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=SyntheticTokenValidation', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $start = [DateTimeOffset]::Now.AddMinutes(-1)
        $cert = $request.CreateSelfSigned($start,$start.AddDays(365))
        $password = ConvertTo-SecureString 'synthetic-only-pfx' -AsPlainText -Force
        $stored = @{ Pfx = $cert.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx,$password); Password = $password }
        Mock Start-Sleep {}
        Mock Write-Warning {}
    }
    AfterEach {
        $password.Dispose()
        [Array]::Clear($stored.Pfx,0,$stored.Pfx.Length)
        $cert.Dispose()
        $rsa.Dispose()
    }
    It 'Signs a short-lived client assertion with the staged private key without returning a token' {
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
        Test-M365DscCertificateAuthentication -TenantId synthetic-tenant -ApplicationId synthetic-app -StoredCertificate $stored | Should -BeNullOrEmpty
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0
    }
    It 'Retries a newly registered key until Entra accepts it without changing the app or certificate' {
        $attempts = [Collections.Generic.List[hashtable]]::new()
        Mock Invoke-RestMethod {
            $attempts.Add($Body)
            if ($attempts.Count -lt 3) { throw (New-SyntheticTokenError) }
            @{ access_token = 'synthetic-only-not-returned' }
        }
        Test-M365DscCertificateAuthentication -TenantId synthetic-tenant -ApplicationId synthetic-app -StoredCertificate $stored | Should -BeNullOrEmpty
        Should -Invoke Invoke-RestMethod -Times 3 -Exactly
        Should -Invoke Start-Sleep -Times 2 -Exactly -ParameterFilter { $Seconds -eq 10 }
        Should -Invoke Write-Warning -Times 2 -Exactly
        @($attempts.client_id | Select-Object -Unique) | Should -Be @('synthetic-app')
        @($attempts.client_assertion | Select-Object -Unique).Count | Should -Be 3
    }
    It 'Stops after two minutes of retry delays and preserves the original Entra error' {
        Mock Invoke-RestMethod { throw (New-SyntheticTokenError) }
        $failure = { Test-M365DscCertificateAuthentication -TenantId synthetic-tenant -ApplicationId synthetic-app -StoredCertificate $stored } |
            Should -Throw '*Synthetic token failure*' -PassThru
        $failure.ErrorDetails.Message | Should -Match 'AADSTS700027.*key was not found'
        Should -Invoke Invoke-RestMethod -Times 13 -Exactly
        Should -Invoke Start-Sleep -Times 12 -Exactly -ParameterFilter { $Seconds -eq 10 }
        Should -Invoke Write-Warning -Times 12 -Exactly
    }
    It 'Does not retry other token failures: <Description>' -TestCases @(
        @{ Description = 'AADSTS700027: Signature validation failed.'; StatusCode = 401 },
        @{ Description = 'AADSTS7000215: Invalid client secret. [Reason - The key was not found.]'; StatusCode = 401 },
        @{ Description = 'AADSTS700027: [Reason - The key was not found.]'; StatusCode = 403 }
    ) {
        param($Description, $StatusCode)
        Mock Invoke-RestMethod { throw (New-SyntheticTokenError -Description $Description -StatusCode $StatusCode) }
        $failure = { Test-M365DscCertificateAuthentication -TenantId synthetic-tenant -ApplicationId synthetic-app -StoredCertificate $stored } |
            Should -Throw '*Synthetic token failure*' -PassThru
        ($failure.ErrorDetails.Message | ConvertFrom-Json).error_description | Should -Be $Description
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0
    }
    It 'Does not retry transport errors or a response without an access token' {
        Mock Invoke-RestMethod { throw [Net.Http.HttpRequestException]::new('Synthetic network failure') }
        { Test-M365DscCertificateAuthentication -TenantId synthetic-tenant -ApplicationId synthetic-app -StoredCertificate $stored } |
            Should -Throw '*Synthetic network failure*'
        Mock Invoke-RestMethod { @{} }
        { Test-M365DscCertificateAuthentication -TenantId synthetic-tenant -ApplicationId synthetic-app -StoredCertificate $stored } |
            Should -Throw '*did not return an access token*'
        Should -Invoke Start-Sleep -Times 0
    }
}
