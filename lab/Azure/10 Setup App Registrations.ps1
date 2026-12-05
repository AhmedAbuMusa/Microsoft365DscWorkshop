[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName,

    [Parameter()]
    [switch]$RotateCredentials
)

$ErrorActionPreference = 'Stop'
if ($RotateCredentials)
{
    throw 'KDBX credential rotation requires a separate planned credential replacement; existing recovery records are not overwritten.'
}

& "$PSScriptRoot\..\Secrets\Kdbx\Register Applications.ps1" -EnvironmentName $EnvironmentName
