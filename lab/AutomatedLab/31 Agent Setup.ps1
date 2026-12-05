[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName
)

$ErrorActionPreference = 'Stop'
& "$PSScriptRoot\..\Azure\31 Agent Setup.ps1" @PSBoundParameters
