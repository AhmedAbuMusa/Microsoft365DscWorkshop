[CmdletBinding()]
param(
    [string]$Path = $env:M365DSC_SECRET_STORE,
    [string]$ProjectSettingsPath = "$PSScriptRoot\..\..\..\source\Global\ProjectSettings.yml",
    [string]$AzureSettingsPath = "$PSScriptRoot\..\..\..\source\Global\Azure.yml"
)
$ErrorActionPreference = 'Stop'
& "$PSScriptRoot\Restore Dependencies.ps1"
Import-Module $PSScriptRoot\Store.psm1 -ErrorAction Stop
if (-not $Path) { $Path = Join-Path $env:LOCALAPPDATA 'Microsoft365DscWorkshop\Secrets\operator.kdbx' }
if (Test-Path -LiteralPath $Path) { Open-M365DscSecretStore -Path $Path }
else
{
    $password = Read-Host 'New KDBX passphrase (at least 16 characters)' -AsSecureString
    $confirmation = Read-Host 'Confirm KDBX passphrase' -AsSecureString
    try
    {
        if ([Net.NetworkCredential]::new('', $password).Password -cne [Net.NetworkCredential]::new('', $confirmation).Password)
        {
            throw 'The passphrases do not match.'
        }
        Open-M365DscSecretStore -Path $Path -Password $password -Create
    }
    finally { $password.Dispose(); $confirmation.Dispose() }
}
Import-Module powershell-yaml -ErrorAction Stop
$configuredSettings = Get-Content -LiteralPath $ProjectSettingsPath -Raw -ErrorAction Stop |
    ConvertFrom-Yaml -ErrorAction Stop
if ($configuredSettings -isnot [Collections.IDictionary]) { throw 'ProjectSettings.yml must contain a settings mapping.' }
$configuredWorker = if ($null -eq $configuredSettings.BuildAgents) { @{} } else { $configuredSettings.BuildAgents }
if ($configuredWorker -isnot [Collections.IDictionary]) { throw 'BuildAgents in ProjectSettings.yml must contain a settings mapping.' }

function Assert-KdbxInitialSetting
{
    param([object]$Value, [string]$Name)
    if ([string]::IsNullOrWhiteSpace([string]$Value) -or [string]$Value -match '^\s*<.*>\s*$')
    {
        throw "Configure '$Name' in '$ProjectSettingsPath'; non-secret settings are not stored in KDBX."
    }
}

foreach ($field in 'OrganizationName','ProjectName','RepositoryName','GitHubRepositoryUrl','LocalPath','GitUserName','GitUserEmail','AgentPoolName')
{
    Assert-KdbxInitialSetting -Value $configuredSettings[$field] -Name $field
}
$count = 0
$agentCount = [string]$configuredSettings.NumbertOfBuildAgents
if (-not [int]::TryParse($agentCount, [ref]$count) -or $count -lt 1)
{
    throw 'Agents per environment must be a positive integer.'
}
foreach ($field in 'UserName','AzureLocation','AzureRoleSize')
{
    Assert-KdbxInitialSetting -Value $configuredWorker[$field] -Name "BuildAgents.$field"
}
Move-M365DscKdbxEnvironmentConfiguration -Path $AzureSettingsPath
if (Test-M365DscSecret 'ProjectSettings')
{
    Get-M365DscKdbxProjectSettings -Datum @{ Global = @{ ProjectSettings = $configuredSettings } } | Out-Null
    return
}
$settings = [ordered]@{ BuildAgents = @{} }
$pat = Read-Host 'Short-lived bootstrap Azure DevOps PAT' -AsSecureString
$vmPassword = $null
try
{
    $configuredPassword = [string]$configuredWorker.Password
    if ([string]::IsNullOrWhiteSpace($configuredPassword) -or $configuredPassword -match '^\s*<.*>\s*$')
    {
        $vmPassword = Read-Host 'Worker VM administrator password' -AsSecureString
    }
    else
    {
        $vmPassword = [securestring]::new()
        foreach ($character in $configuredPassword.ToCharArray()) { $vmPassword.AppendChar($character) }
        $vmPassword.MakeReadOnly()
    }
    $plainPassword = [Net.NetworkCredential]::new('', $vmPassword).Password
    $classes = @([bool]($plainPassword -cmatch '[A-Z]'), [bool]($plainPassword -cmatch '[a-z]'),
        [bool]($plainPassword -match '\d'), [bool]($plainPassword -match '[^A-Za-z0-9]')).Where({ $_ }).Count
    if ($vmPassword.Length -lt 12 -or $classes -lt 3) { throw 'Use a VM password of at least 12 characters with three character classes.' }
    if (-not $pat.Length) { throw 'A non-empty bootstrap PAT is required.' }
    $plainToken = [Net.NetworkCredential]::new('', $pat).Password
    $authorization = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$plainToken"))
    Invoke-RestMethod -Uri "https://dev.azure.com/$($configuredSettings.OrganizationName)/_apis/projects?api-version=7.1" `
        -Headers @{ Authorization = "Basic $authorization" } -TimeoutSec 30 -ErrorAction Stop | Out-Null
    $settings.PersonalAccessToken = $plainToken
    $settings.BuildAgents.Password = $plainPassword
    Set-M365DscSecretJson -Name 'ProjectSettings' -Value $settings
    Write-Host 'Credentials saved in KDBX; non-secret configuration remains in YAML. No Key Vault was accessed.'
}
finally
{
    $pat.Dispose()
    if ($vmPassword) { $vmPassword.Dispose() }
    $configuredPassword = $null
    $configuredSettings = $null
    $configuredWorker = $null
    $plainToken = $null
    $plainPassword = $null
    $authorization = $null
    $settings.PersonalAccessToken = $null
    $settings.BuildAgents.Password = $null
}
