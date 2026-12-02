<#
.SYNOPSIS
    Reports local bootstrap checkpoint progress without signing in or changing resources.
.PARAMETER CheckpointPath
    Explicitly reads a saved checkpoint. Legacy checkpoints cannot be deployment-matched.
.PARAMETER SelectCheckpoint
    Offers one-time adoption of legacy progress when this checkout has no current
    deployment binding. The local selection is retained across sessions.
#>
[CmdletBinding()]
param(
    [string]$CheckpointPath,
    [switch]$SelectCheckpoint
)

$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\AzureLabManagement.psm1" -ErrorAction Stop
Get-M365DscAzureLabStatus @PSBoundParameters
