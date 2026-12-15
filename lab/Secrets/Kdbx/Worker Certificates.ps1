[CmdletBinding()]
param(
    [Parameter(Mandatory)][object]$VM,
    [Parameter(Mandatory)][object]$Environment,
    [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][scriptblock]$InvokeCommand,
    [switch]$VerifyExportOnly,
    [switch]$LcmOnly,
    [object]$WorkloadEnvironment
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\..\InteractiveInput.ps1"
Import-Module $PSScriptRoot\Store.psm1 -ErrorAction Stop
if ($VerifyExportOnly -and $LcmOnly) { throw 'VerifyExportOnly and LcmOnly cannot be combined.' }
$roles = if ($VerifyExportOnly) { @('M365DscExportApplication') }
    elseif ($LcmOnly) { @('M365DscLcmApplication') }
    else { @('M365DscLcmApplication', 'M365DscExportApplication') }
foreach ($role in $roles)
{
    $stored = Get-M365DscStoredCertificate -EnvironmentName $EnvironmentName -IdentityName $role
    try
    {
        $identity = @($Environment.Identities | Where-Object Name -EQ $role)
        if ($identity.Count -ne 1 -or $identity[0].CertificateThumbprint -ne $stored.Thumbprint)
        {
            throw "Recovery certificate mismatch for '$EnvironmentName/$role'."
        }
        if ($VerifyExportOnly)
        {
            if (-not $WorkloadEnvironment)
            {
                throw "No workload tenant configuration exists for '$EnvironmentName'. No certificate was installed."
            }
            $workloadIdentity = @($WorkloadEnvironment.Identities | Where-Object Name -EQ $role)
            if ($WorkloadEnvironment.AzTenantName -ne $Environment.AzTenantName -or
                $WorkloadEnvironment.AzTenantId -ne $Environment.AzTenantId -or
                $workloadIdentity.Count -ne 1 -or
                $workloadIdentity[0].ApplicationId -ne $identity[0].ApplicationId -or
                $workloadIdentity[0].CertificateThumbprint -ne $stored.Thumbprint)
            {
                throw "Workload tenant or export identity does not match KDBX for '$EnvironmentName'. No certificate was installed; synchronize and verify the workload configuration first."
            }
            Write-Host "[Progress] Verifying export application certificate authentication for '$EnvironmentName'."
            try
            {
                Test-M365DscCertificateAuthentication -TenantId $Environment.AzTenantId `
                    -ApplicationId $identity[0].ApplicationId -StoredCertificate $stored -ErrorAction Stop
            }
            catch
            {
                throw [InvalidOperationException]::new(
                    "Export application certificate authentication failed for '$EnvironmentName'; no worker certificate was installed. Verify the app registration and stored credential. $($_.Exception.Message)", $_.Exception)
            }
            $checkCertificate = {
                param([string]$Thumbprint)
                $ErrorActionPreference = 'Stop'
                $services = @(Get-CimInstance -ClassName Win32_Service -Filter "Name LIKE 'vstsagent.%'" -ErrorAction Stop)
                if (-not $services.Count -or @($services | Where-Object {
                            $_.StartName -notin 'LocalSystem', 'NT AUTHORITY\SYSTEM', '.\LocalSystem'
                        }).Count)
                {
                    throw 'Cannot verify private-key access: the worker agents are missing or do not all use LocalSystem.'
                }
                if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ne 'S-1-5-18')
                {
                    throw 'Cannot verify private-key access: the VM command is not running as LocalSystem.'
                }
                $certificate = @(Get-ChildItem -LiteralPath 'Cert:\LocalMachine\My' -ErrorAction Stop |
                    Where-Object Thumbprint -EQ $Thumbprint)
                if ($certificate.Count -eq 1 -and $certificate[0].HasPrivateKey -and
                    $certificate[0].NotBefore -le [DateTime]::Now -and $certificate[0].NotAfter -gt [DateTime]::Now)
                {
                    $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($certificate[0])
                    if (-not $rsa) { throw 'The worker export certificate has no accessible RSA private key.' }
                    try
                    {
                        [void]$rsa.SignData([byte[]]@(1, 2, 3),
                            [Security.Cryptography.HashAlgorithmName]::SHA256,
                            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
                    }
                    finally { $rsa.Dispose() }
                    Write-Output 'M365DSC_EXPORT_CERTIFICATE=Present'
                }
                else { Write-Output 'M365DSC_EXPORT_CERTIFICATE=Missing' }
            }
            $status = & $InvokeCommand -VM $VM -TimeoutInSeconds 600 -PassThru -ScriptBlock $checkCertificate `
                -Parameters @{ Thumbprint = $stored.Thumbprint }
            $markers = @([regex]::Matches([string]$status, '(?m)^M365DSC_EXPORT_CERTIFICATE=(Present|Missing)\s*$'))
            if ($markers.Count -ne 1)
            {
                throw "Could not determine export certificate status on worker '$($VM.Name)'; no certificate was installed."
            }
            if ($markers[0].Groups[1].Value -eq 'Present')
            {
                Write-Host "[Progress] The expected export certificate is present on worker '$($VM.Name)'."
                Write-Warning "Export API permissions for '$EnvironmentName' were not checked by the certificate verification."
                continue
            }
            Write-Warning "The export certificate for '$EnvironmentName' is missing or unusable on worker '$($VM.Name)'."
            $choice = Read-M365DscValidatedInput -Prompt "Install the existing KDBX export certificate on '$($VM.Name)'? [y/N]" `
                -DefaultValue 'n' -Rules 'Choose y/yes to install or n/no to stop without changes.' `
                -Validate { param($Value) if ($Value -notin 'y','yes','n','no') { 'Choose y/yes or n/no.' } }
            if ($choice -notin 'y','yes')
            {
                throw [OperationCanceledException]::new('Input cancelled by the operator. Export certificate repair was not approved.')
            }
        }
        & $InvokeCommand -VM $VM -TimeoutInSeconds 600 -ScriptBlock {
            param([string]$PfxBase64, [string]$PfxPassword, [string]$Thumbprint)
            $ErrorActionPreference = 'Stop'
            $folder = Join-Path $env:TEMP ([Guid]::NewGuid().ToString('N'))
            $path = Join-Path $folder 'authentication.pfx'
            $password = [securestring]::new()
            try
            {
                $null = New-Item $folder -ItemType Directory
                $acl = [Security.AccessControl.DirectorySecurity]::new()
                $acl.SetAccessRuleProtection($true, $false)
                $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                    [Security.Principal.WindowsIdentity]::GetCurrent().User,
                    'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
                Set-Acl -LiteralPath $folder -AclObject $acl -ErrorAction Stop
                [IO.File]::WriteAllBytes($path, [Convert]::FromBase64String($PfxBase64))
                foreach ($character in $PfxPassword.ToCharArray()) { $password.AppendChar($character) }
                $password.MakeReadOnly()
                Import-PfxCertificate -FilePath $path -Password $password -CertStoreLocation Cert:\LocalMachine\My -ErrorAction Stop | Out-Null
                $certificate = Get-Item -LiteralPath "Cert:\LocalMachine\My\$Thumbprint" -ErrorAction Stop
                if (-not $certificate.HasPrivateKey) { throw 'The worker certificate was imported without a private key.' }
            }
            finally
            {
                $password.Dispose()
                if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -ErrorAction Stop }
                if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -ErrorAction Stop }
                $PfxBase64 = $null
                $PfxPassword = $null
            }
            Write-Output 'Worker authentication certificate installed.'
        } -Parameters @{
            PfxBase64 = [Convert]::ToBase64String($stored.Pfx)
            PfxPassword = [Net.NetworkCredential]::new('', $stored.Password).Password
            Thumbprint = $stored.Thumbprint
        }
        if ($VerifyExportOnly)
        {
            $verified = & $InvokeCommand -VM $VM -TimeoutInSeconds 600 -PassThru -ScriptBlock $checkCertificate `
                -Parameters @{ Thumbprint = $stored.Thumbprint }
            $verificationMarkers = @([regex]::Matches([string]$verified, '(?m)^M365DSC_EXPORT_CERTIFICATE=(Present|Missing)\s*$'))
            if ($verificationMarkers.Count -ne 1 -or $verificationMarkers[0].Groups[1].Value -ne 'Present')
            {
                throw "Export certificate installation could not be verified on worker '$($VM.Name)'."
            }
            Write-Host "[Progress] Export certificate and LocalSystem private-key access verified on worker '$($VM.Name)'."
            Write-Warning "Export API permissions for '$EnvironmentName' were not checked by the certificate verification."
        }
    }
    finally
    {
        $stored.Password.Dispose()
        [Array]::Clear($stored.Pfx, 0, $stored.Pfx.Length)
    }
}
