function Add-M365DscApplicationCertificate
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ApplicationObjectId,
        [Parameter(Mandatory)][Security.Cryptography.X509Certificates.X509Certificate2]$Certificate
    )
    if (($Certificate.NotAfter - $Certificate.NotBefore).TotalDays -gt 380 -or $Certificate.NotAfter -le [DateTime]::Now)
    {
        throw 'A new application certificate must be unexpired and have a validity period no greater than 380 days.'
    }
    $application = Get-MgApplication -ApplicationId $ApplicationObjectId -Property KeyCredentials -ErrorAction Stop
    if (-not $application) { throw 'Graph did not return the application; existing credentials were not changed.' }
    $publicKey = $Certificate.Export('Cert')
    foreach ($key in $application.KeyCredentials)
    {
        if ($key.Key -and $key.Type -eq 'AsymmetricX509Cert' -and $key.Usage -eq 'Verify' -and
            [Convert]::ToBase64String($key.Key) -eq [Convert]::ToBase64String($publicKey))
        {
            return
        }
    }
    $keys = @(foreach ($key in $application.KeyCredentials)
    {
        if (-not $key.Key) { throw "Cannot preserve existing certificate '$($key.KeyId)': Graph did not return its public key. No credentials were replaced." }
        @{
            keyId = $key.KeyId
            type = $key.Type
            usage = $key.Usage
            key = $key.Key
            customKeyIdentifier = $key.CustomKeyIdentifier
            displayName = $key.DisplayName
            startDateTime = $key.StartDateTime
            endDateTime = $key.EndDateTime
        }
    })
    $keys += @{
        type = 'AsymmetricX509Cert'
        usage = 'Verify'
        key = $publicKey
        displayName = 'GeneratedByM365DscWorkshop'
        startDateTime = $Certificate.NotBefore.ToUniversalTime()
        endDateTime = $Certificate.NotAfter.ToUniversalTime()
    }
    Update-MgApplication -ApplicationId $ApplicationObjectId -BodyParameter @{ keyCredentials = $keys } -ErrorAction Stop
}

function Test-M365DscCertificateAuthentication
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ApplicationId,
        [Parameter(Mandatory)][hashtable]$StoredCertificate
    )
    $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new(
        $StoredCertificate.Pfx, $StoredCertificate.Password,
        [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
    $rsa = $null
    $token = $null
    try
    {
        $encode = { param([byte[]]$Bytes) [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+','-').Replace('/','_') }
        $endpoint = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
        $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($certificate)
        $maxAttempts = 13
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++)
        {
            $now = [DateTimeOffset]::UtcNow
            $header = @{ alg = 'RS256'; typ = 'JWT'; x5t = (& $encode $certificate.GetCertHash()) } | ConvertTo-Json -Compress
            $claims = @{
                aud = $endpoint; iss = $ApplicationId; sub = $ApplicationId
                jti = [Guid]::NewGuid().ToString()
                nbf = $now.AddMinutes(-1).ToUnixTimeSeconds()
                exp = $now.AddMinutes(5).ToUnixTimeSeconds()
            } | ConvertTo-Json -Compress
            $unsigned = (& $encode ([Text.Encoding]::UTF8.GetBytes($header))) + '.' + (& $encode ([Text.Encoding]::UTF8.GetBytes($claims)))
            $signature = $rsa.SignData([Text.Encoding]::UTF8.GetBytes($unsigned),
                [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $assertion = $unsigned + '.' + (& $encode $signature)
            try
            {
                $token = Invoke-RestMethod -Method Post -Uri $endpoint -ContentType 'application/x-www-form-urlencoded' -Body @{
                    client_id = $ApplicationId
                    scope = 'https://graph.microsoft.com/.default'
                    grant_type = 'client_credentials'
                    client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
                    client_assertion = $assertion
                } -ErrorAction Stop
                break
            }
            catch
            {
                if ($attempt -eq $maxAttempts -or
                    $_.Exception -isnot [Microsoft.PowerShell.Commands.HttpResponseException] -or
                    $_.Exception.Response.StatusCode -ne [Net.HttpStatusCode]::Unauthorized -or
                    -not $_.ErrorDetails -or
                    $_.ErrorDetails.Message -notmatch '\bAADSTS700027\b' -or
                    $_.ErrorDetails.Message -notmatch 'Reason\s*-\s*The key was not found\.')
                {
                    throw
                }
                Write-Warning "Entra has not recognized the registered certificate for application '$ApplicationId' yet (attempt $attempt/$maxAttempts). Retrying in 10 seconds; active credentials remain unchanged."
                Start-Sleep -Seconds 10
            }
        }
        if (-not $token.access_token) { throw 'Replacement certificate authentication did not return an access token; the active KDBX certificate was not changed.' }
    }
    finally
    {
        $token = $null
        $assertion = $null
        if ($rsa) { $rsa.Dispose() }
        $certificate.Dispose()
    }
}

function Set-M365DscRegistrationCertificate
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][string]$IdentityName,
        [Parameter(Mandatory)][string]$ApplicationName,
        [Parameter(Mandatory)][string]$ApplicationId,
        [Parameter(Mandatory)][string]$TenantId,
        [switch]$RotateCredentials
    )
    $record = "Certificate/$EnvironmentName/$IdentityName"
    $pendingRecord = "PendingCertificate/$EnvironmentName/$IdentityName"
    $hasCertificate = Test-M365DscSecret $record
    if ($hasCertificate -and -not $RotateCredentials)
    {
        $current = Get-M365DscStoredCertificate -EnvironmentName $EnvironmentName -IdentityName $IdentityName
        if (($current.NotAfter - $current.NotBefore).TotalDays -gt 380)
        {
            $current.Password.Dispose()
            [Array]::Clear($current.Pfx, 0, $current.Pfx.Length)
            throw "Certificate '$record' has a validity period above 380 days. Plan replacement using 10 Setup App Registrations.ps1 -RotateCredentials, then update dependents before retiring the old credential."
        }
        if ($current.NotAfter -le [DateTime]::Now.AddDays(30))
        {
            Write-Warning "Certificate '$record' expires within 30 days. Schedule planned credential replacement and dependent authentication validation."
        }
        return $current
    }
    $old = $null
    $candidate = $null
    try
    {
        if ($hasCertificate)
        {
            $old = Get-M365DscStoredCertificate -EnvironmentName $EnvironmentName -IdentityName $IdentityName -AllowExpired
            $history = "CertificateHistory/$EnvironmentName/$IdentityName/$($old.Thumbprint)"
            if (-not (Test-M365DscSecret $history))
            {
                Set-M365DscSecret -Name $history -Value $old.Password -Attachment $old.Pfx
            }
        }
        $resumePendingCertificate = Test-M365DscSecret $pendingRecord
        if (-not $resumePendingCertificate)
        {
            $application = New-M365DscIdentity -Name $ApplicationName -GenereateCertificate -PassThru
            $certificate = Get-Item -LiteralPath "Cert:\LocalMachine\My\$($application.CertificateThumbprint)" -ErrorAction Stop
            $random = [Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
            $password = ConvertTo-M365DscSecureString ([Convert]::ToBase64String($random))
            $pfx = $null
            try
            {
                $pfx = $certificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $password)
                Set-M365DscSecret -Name $pendingRecord -Value $password -Attachment $pfx
            }
            finally
            {
                $password.Dispose()
                [Array]::Clear($random, 0, $random.Length)
                if ($pfx) { [Array]::Clear($pfx, 0, $pfx.Length) }
            }
        }
        $candidate = Get-M365DscStoredCertificate -EnvironmentName $EnvironmentName -IdentityName $IdentityName -RecordPrefix PendingCertificate
        if (($candidate.NotAfter - $candidate.NotBefore).TotalDays -gt 380)
        {
            throw "Pending certificate '$pendingRecord' exceeds the 380-day validity limit; review the staged record before retrying."
        }
        if ($resumePendingCertificate)
        {
            $applications = @(Get-MgApplication -Filter "appId eq '$ApplicationId'" -Property Id -ErrorAction Stop)
            if ($applications.Count -ne 1 -or -not $applications[0].Id)
            {
                throw "Cannot uniquely resolve application '$ApplicationId' to recover pending certificate '$pendingRecord'. No active credentials were changed."
            }
            $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new(
                $candidate.Pfx, $candidate.Password,
                [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
            try
            {
                Add-M365DscApplicationCertificate -ApplicationObjectId $applications[0].Id -Certificate $certificate
            }
            finally { $certificate.Dispose() }
        }
        Test-M365DscCertificateAuthentication -TenantId $TenantId -ApplicationId $ApplicationId -StoredCertificate $candidate
        Set-M365DscSecret -Name $record -Value $candidate.Password -Attachment $candidate.Pfx
        Remove-M365DscPendingCertificate -EnvironmentName $EnvironmentName -IdentityName $IdentityName
        if ($hasCertificate)
        {
            Write-Warning "Replacement active for '$record'. Old Entra credentials and encrypted history are retained. Update workers and pipeline credentials, validate each dependent workload, then retire only the verified superseded credential in Entra. The S360 finding is not closed by staging a replacement."
        }
        $result = $candidate
        $candidate = $null
        return $result
    }
    finally
    {
        foreach ($stored in @($old, $candidate))
        {
            if ($stored)
            {
                $stored.Password.Dispose()
                [Array]::Clear($stored.Pfx, 0, $stored.Pfx.Length)
            }
        }
    }
}
