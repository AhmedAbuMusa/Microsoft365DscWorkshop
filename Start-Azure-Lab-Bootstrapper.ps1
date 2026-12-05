<#
.SYNOPSIS
    Opens the Azure lab management menu.
.DESCRIPTION
    Runs an explicitly selected operation from this [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper) in a clean,
    interactive PowerShell process. Changes require confirmation. Failed operations
    are reported without automatic retries; completed bootstrap checkpoints are retained.
.PARAMETER ListOperations
    Lists available operations without prompting, signing in, or changing the lab.
.EXAMPLE
    .\Start-Azure-Lab-Bootstrapper.ps1
.EXAMPLE
    .\Start-Azure-Lab-Bootstrapper.ps1 -ListOperations
.NOTES
    Requires Windows and PowerShell 7.6.10 or later. Run elevated for machine
    preparation or the full bootstrap. Child processes inherit the current elevation.
#>
#requires -Version 7.6.10
[CmdletBinding()]
param (
    [switch]$ListOperations
)

$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\lab\AzureLabManagement.psm1" -ErrorAction Stop
if ($ListOperations)
{
    Get-M365DscAzureLabOperation
    return
}
if (-not $IsWindows)
{
    throw 'Azure lab management requires Windows.'
}
Start-M365DscAzureLabMenu
