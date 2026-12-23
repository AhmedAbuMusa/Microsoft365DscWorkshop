[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName
)

$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot '10 Setup App Registrations.ps1') `
    -EnvironmentName $EnvironmentName -RotateCredentials
