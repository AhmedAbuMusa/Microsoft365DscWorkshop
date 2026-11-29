[CmdletBinding()]
param(
    [string]$Path = $env:M365DSC_SECRET_STORE,
    [string]$ProjectSettingsPath = "$PSScriptRoot\..\..\..\source\Global\ProjectSettings.yml",
    [string]$AzureSettingsPath = "$PSScriptRoot\..\..\..\source\Global\Azure.yml"
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\..\InteractiveInput.ps1"
& "$PSScriptRoot\Restore Dependencies.ps1"
Import-Module $PSScriptRoot\Store.psm1 -ErrorAction Stop
$Path = Resolve-M365DscKdbxPath -Path $Path
Open-M365DscSecretStore -Path $Path -Create:(-not (Test-Path -LiteralPath $Path))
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
$pat = $null
$vmPassword = $null
try
{
    $pat = Read-M365DscValidatedInput -Prompt 'Short-lived bootstrap Azure DevOps PAT' -AsSecureString `
        -Rules "Non-empty, unexpired PAT for '$($configuredSettings.OrganizationName)', with permission to list projects and the permissions needed by the workshop." `
        -Validate { param($Value) Get-M365DscAzureDevOpsPatValidationError -OrganizationName $configuredSettings.OrganizationName -PersonalAccessToken $Value }
    $configuredPassword = [string]$configuredWorker.Password
    $initialPassword = $null
    if (-not [string]::IsNullOrWhiteSpace($configuredPassword) -and $configuredPassword -notmatch '^\s*<.*>\s*$')
    {
        $initialPassword = [securestring]::new()
        foreach ($character in $configuredPassword.ToCharArray()) { $initialPassword.AppendChar($character) }
        $initialPassword.MakeReadOnly()
    }
    $vmPassword = Read-M365DscValidatedInput -Prompt 'Worker VM administrator password' -AsSecureString -InitialValue $initialPassword `
        -Rules 'At least 12 characters; include at least three of uppercase letters, lowercase letters, digits, and symbols.' `
        -Validate { param($Value) Get-M365DscBuildAgentPasswordValidationError -Password $Value }
    $plainPassword = [Net.NetworkCredential]::new('', $vmPassword).Password
    $plainToken = [Net.NetworkCredential]::new('', $pat).Password
    $settings.PersonalAccessToken = $plainToken
    $settings.BuildAgents.Password = $plainPassword
    Set-M365DscSecretJson -Name 'ProjectSettings' -Value $settings
    Write-Host 'Credentials saved in KDBX; non-secret configuration remains in YAML. No Key Vault was accessed.'
}
finally
{
    if ($pat) { $pat.Dispose() }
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
