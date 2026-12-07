[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName,

    [Parameter()]
    [switch]$RotateCredentials
)

$ErrorActionPreference = 'Stop'
& "$PSScriptRoot\..\Secrets\Kdbx\Register Applications.ps1" -EnvironmentName $EnvironmentName -RotateCredentials:$RotateCredentials
