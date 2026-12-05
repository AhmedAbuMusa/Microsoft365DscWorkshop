[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName
)

$requiredModulesPath = (Resolve-Path -Path $PSScriptRoot\..\..\output\RequiredModules).Path
if ($env:PSModulePath -notlike "*$requiredModulesPath*")
{
    $env:PSModulePath = $env:PSModulePath + ";$requiredModulesPath"
}

Import-Module -Name $PSScriptRoot\AzHelpers.psm1 -Force
Import-Module -Name $PSScriptRoot\..\Secrets\Kdbx\Store.psm1 -ErrorAction Stop
$deploymentId = Get-M365DscDeploymentId
$datum = New-DatumStructure -DefinitionFile $PSScriptRoot\..\..\source\Datum.yml
$environments = $datum.Global.Azure.Environments.Keys
if ($EnvironmentName)
{
    $environments = $environments | Where-Object { $EnvironmentName -contains $_ }
}
$selectedEnvironmentNames = @($environments)
Update-M365DscEnvironmentMetadata `
    -Datum $datum `
    -ProjectName $datum.Global.ProjectSettings.ProjectName `
    -EnvironmentName $selectedEnvironmentNames | Out-Null

foreach ($envName in $environments)
{
    $environment = $datum.Global.Azure.Environments.$envName
    Write-Host "Working in environment '$envName'" -ForegroundColor Magenta
    Write-Host "Connecting to environment '$envName'."

    # 'HasExchangeOnline' is maintained by the user and controls whether Exchange Online is expected.
    $skipExchangeOnline = $environment.HasExchangeOnline -eq $false

    Connect-M365Dsc -TenantId $environment.AzTenantId -TenantName $environment.AzTenantName -SubscriptionId $environment.AzSubscriptionId -SkipExchangeOnline:$skipExchangeOnline
    if (-not (Test-M365DscConnection -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId -SkipExchangeOnline:$skipExchangeOnline))
    {
        Write-Error "Failed to connect to Azure subscription '$($environment.AzSubscriptionId)' in tenant '$($environment.AzTenantId)'" -ErrorAction Stop
    }

    $environment.Identities += @{
        Name = "M365DscLcm$($datum.Global.ProjectSettings.ProjectName)$($envName)Identity"
    }
    foreach ($identity in $environment.Identities.GetEnumerator())
    {
        $applicationName = if ($identity.ApplicationId) { "$($identity.Name)-$deploymentId" } else { $identity.Name }
        $azIdentity = Get-M365DscIdentity -Name $applicationName

        if (-not $azIdentity)
        {
            Write-Host "The application '$($identity.Name)' for environment '$envName' does not exist."
            continue
        }
        if ($identity.ApplicationId -and $azIdentity.AppId -ne $identity.ApplicationId)
        {
            throw "The application '$applicationName' does not match its encrypted KDBX binding; no permissions or application were removed."
        }

        Write-Host "Removing the permissions for the application '$($identity.Name)' for environment '$envName'."
        Remove-M365DscIdentityPermission -Identity $azIdentity -SkipGraphApiPermissions

        Write-Host "Removing the application '$($identity.Name)' for environment '$envName'."
        Remove-M365DscIdentity -Identity $azIdentity

        if ($null -ne $azIdentity.CertificateThumbprint)
        {
            $certPath = "Cert:\LocalMachine\My\$($azIdentity.CertificateThumbprint)"
            if (Test-Path -Path $certPath)
            {
                Remove-Item -Path "Cert:\LocalMachine\My\$($azIdentity.CertificateThumbprint)" -Force
            }
            else
            {
                Write-Host "The certificate with thumbprint '$($azIdentity.CertificateThumbprint)' does not exist or has already been removed."
            }
        }

    }

    Disconnect-M365Dsc
    Write-Host "Finished working in environment '$envName'."

}

Write-Host 'Finished working in all environments'
