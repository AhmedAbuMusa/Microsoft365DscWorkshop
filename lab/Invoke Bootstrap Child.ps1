[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ScriptPath,
    [Parameter(Mandatory)][string]$EncodedArguments,
    [Parameter(Mandatory)][string]$LogPath
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\InteractiveInput.ps1"
Import-Module "$PSScriptRoot\BootstrapLogging.psm1" -ErrorAction Stop
$arguments = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($EncodedArguments)) |
    ConvertFrom-Json -AsHashtable -ErrorAction Stop
try
{
    & $ScriptPath @arguments *>&1 | Write-M365DscBootstrapOutput -LogPath $LogPath
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
}
catch
{
    if (Test-M365DscInputCancellation -ErrorRecord $_)
    {
        'Input cancelled: bootstrap child stopped at the operator request.' | Write-M365DscBootstrapOutput -LogPath $LogPath
        exit 130
    }
    $_ | Write-M365DscBootstrapOutput -LogPath $LogPath
    exit 1
}
