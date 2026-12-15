[CmdletBinding()]
param(
    [string]$Path = $env:M365DSC_SECRET_STORE,
    [string]$ProjectSettingsPath = "$PSScriptRoot\..\..\source\Global\ProjectSettings.yml",
    [string]$AzureSettingsPath = "$PSScriptRoot\..\..\source\Global\Azure.yml",
    [switch]$RetainPasswordForSession
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\InteractiveInput.ps1"
& "$PSScriptRoot\..\Secrets\Kdbx\Restore Dependencies.ps1"
Import-Module "$PSScriptRoot\..\Secrets\Kdbx\Store.psm1" -Force -ErrorAction Stop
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
if ([string]::IsNullOrWhiteSpace($Path)) { $Path = [string]$configuredSettings.SecretStorePath }
$Path = Resolve-M365DscKdbxPath -Path $Path
Open-M365DscSecretStore -Path $Path -Create:(-not (Test-Path -LiteralPath $Path)) `
    -RetainPasswordForSession:$RetainPasswordForSession
$selectedPath = Resolve-M365DscKdbxPath
$developmentRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$savedPath = if ($selectedPath.StartsWith($developmentRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))
{
    [IO.Path]::GetRelativePath($developmentRoot, $selectedPath)
}
else { $selectedPath }
$content = Get-Content -LiteralPath $ProjectSettingsPath -Raw -ErrorAction Stop
$pattern = '(?m)^SecretStorePath:[^\r\n]*'
if ([regex]::Matches($content, $pattern).Count -gt 1) { throw 'ProjectSettings.yml contains duplicate SecretStorePath settings.' }
$pathSetting = "SecretStorePath: '$($savedPath.Replace("'", "''"))'"
$updated = if ($content -match $pattern)
{
    [regex]::Replace($content, $pattern, [Text.RegularExpressions.MatchEvaluator]{ $pathSetting })
}
else { "$pathSetting`r`n$content" }
if ($updated -ne $content) { [IO.File]::WriteAllText($ProjectSettingsPath, $updated, [Text.UTF8Encoding]::new($false)) }
Write-Host "[KDBX] Using '$selectedPath'; its path is saved in ProjectSettings.yml for future runs."
Move-M365DscKdbxEnvironmentConfiguration -Path $AzureSettingsPath
$settings = if (Test-M365DscSecret 'ProjectSettings') { Get-M365DscKdbxProjectCredentials }
    else { [ordered]@{ PersonalAccessToken = $null; BuildAgents = @{} } }
$pat = $null
$vmPassword = $null
try
{
    if ([string]::IsNullOrWhiteSpace($settings.PersonalAccessToken))
    {
        $pat = Read-M365DscValidatedInput -Prompt 'Short-lived bootstrap Azure DevOps PAT' -AsSecureString `
            -Rules "Non-empty, unexpired PAT for '$($configuredSettings.OrganizationName)', with permission to list projects and the permissions needed by the workshop." `
            -Validate { param($Value) Get-M365DscAzureDevOpsPatValidationError -OrganizationName $configuredSettings.OrganizationName -PersonalAccessToken $Value }
        $settings.PersonalAccessToken = [Net.NetworkCredential]::new('', $pat).Password
        Set-M365DscSecretJson -Name 'ProjectSettings' -Value $settings
        Write-Host '[KDBX] Validated PAT saved immediately in the selected database.'
    }
    else { Write-Host '[KDBX] Reusing the PAT already saved in the selected database.' }
    if ([string]::IsNullOrWhiteSpace($settings.BuildAgents.Password))
    {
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
        $settings.BuildAgents.Password = [Net.NetworkCredential]::new('', $vmPassword).Password
        Set-M365DscSecretJson -Name 'ProjectSettings' -Value $settings
        Write-Host '[KDBX] Validated worker password saved immediately in the selected database.'
    }
    Write-Host '[KDBX] Project credentials are ready; non-secret configuration remains in YAML. No Key Vault was accessed.'
}
finally
{
    if ($pat) { $pat.Dispose() }
    if ($vmPassword) { $vmPassword.Dispose() }
    $configuredPassword = $null
    $configuredSettings = $null
    $configuredWorker = $null
    $settings.PersonalAccessToken = $null
    $settings.BuildAgents.Password = $null
}
