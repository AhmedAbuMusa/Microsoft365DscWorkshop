function Get-M365DscSecretBackend
{
    param([object]$Datum)
    $backend = if ($env:M365DSC_SECRET_BACKEND) { $env:M365DSC_SECRET_BACKEND }
        elseif ($Datum -and $Datum.Global.ProjectSettings.SecretStorage) { $Datum.Global.ProjectSettings.SecretStorage }
        else { 'Kdbx' }
    if ($backend -ne 'Kdbx') { throw "Unsupported secret backend '$backend'. Only Kdbx is supported." }
    return 'Kdbx'
}

function Import-KdbxBackend
{
    Import-Module $PSScriptRoot\Kdbx\Store.psm1 -ErrorAction Stop
}

function Get-M365DscProjectConfiguration
{
    param([Parameter(Mandatory)][object]$Datum)
    return $Datum
}

function Get-M365DscProjectSecrets
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Datum,
        [ValidateSet('personal-access-token','build-agent-password')]
        [string[]]$CredentialType = @('personal-access-token','build-agent-password')
    )
    $null = Get-M365DscSecretBackend $Datum
    Import-KdbxBackend
    return Get-M365DscKdbxProjectSettings -Datum $Datum -CredentialType $CredentialType
}

function Update-M365DscEnvironmentMetadata
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Datum,
        [Parameter(Mandatory)][string]$ProjectName,
        [string[]]$EnvironmentName,
        [switch]$ManagedIdentity,
        [switch]$IncludeCredentials,
        [string[]]$CredentialIdentityName
    )
    $null = Get-M365DscSecretBackend $Datum
    if ($ManagedIdentity) { throw 'KDBX operator storage cannot be unlocked using a managed identity. Use native pipeline metadata on workers.' }
    Import-KdbxBackend
    return Update-M365DscDatumFromKdbx -Datum $Datum -EnvironmentName $EnvironmentName `
        -IncludeCredentials:$IncludeCredentials -CredentialIdentityName $CredentialIdentityName
}

function Select-M365DscSecretBackend
{
    param([ValidateSet('Kdbx')][string]$Backend, [object]$Datum)
    return Get-M365DscSecretBackend -Datum $Datum
}

function Set-M365DscSecretBackendSetting
{
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][ValidateSet('Kdbx')][string]$Backend)
    $content = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    $pattern = '(?m)^SecretStorage:[^\r\n]*'
    if ([regex]::Matches($content, $pattern).Count -gt 1) { throw 'ProjectSettings.yml contains duplicate SecretStorage settings.' }
    $updated = if ($content -match $pattern) { [regex]::Replace($content, $pattern, "SecretStorage: $Backend") }
        else { "SecretStorage: $Backend`r`n$content" }
    if ($updated -ne $content) { [IO.File]::WriteAllText($Path, $updated, [Text.UTF8Encoding]::new($false)) }
}

Export-ModuleMember -Function Get-M365DscSecretBackend,Get-M365DscProjectConfiguration,Get-M365DscProjectSecrets,Update-M365DscEnvironmentMetadata,Select-M365DscSecretBackend,Set-M365DscSecretBackendSetting
