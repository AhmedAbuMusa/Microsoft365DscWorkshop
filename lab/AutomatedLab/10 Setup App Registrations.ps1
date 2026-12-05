[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName,

    [Parameter()]
    [switch]$RotateCredentials
)

$ErrorActionPreference = 'Stop'
& "$PSScriptRoot\..\Azure\10 Setup App Registrations.ps1" @PSBoundParameters
