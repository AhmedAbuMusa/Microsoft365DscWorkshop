#Requires -Version 7.0
<#
    .SYNOPSIS
        Renames the Test tenant's delta report scenario group, or reverts the rename.

    .DESCRIPTION
        Uses the journal written by '46 Create Delta Report Reference Scenario.ps1'
        to find the Test tenant and the scenario group. Only that group's display
        name changes, so the Conditional Access policy that references it then
        differs by name from the other tenants. Use -Revert to restore the name.
        Nothing is created or deleted.

    .EXAMPLE
        & '.\lab\Azure\47 Rename Delta Report Reference Group.ps1'

    .EXAMPLE
        & '.\lab\Azure\47 Rename Delta Report Reference Group.ps1' -Revert
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param (
    [Parameter()]
    [switch]$Revert
)

$ErrorActionPreference = 'Stop'
$baseName = 'M365DSC-DeltaReferenceValidation'
$renamed = "$baseName-Renamed"
$fromName = if ($Revert) { $renamed } else { $baseName }
$toName = if ($Revert) { $baseName } else { $renamed }

$journalRoot = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Microsoft365DSC\DeltaReferenceScenario'
$journals = @(Get-ChildItem -LiteralPath $journalRoot -Filter 'scenario-Test-*.json' -ErrorAction Stop |
        ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -AsHashtable } |
        Where-Object { $_.Objects.Group -and $_.Objects.ConditionalAccessPolicy })
if ($journals.Count -ne 1)
{
    throw "Expected exactly one complete Test journal in '$journalRoot' but found $($journals.Count). Nothing was changed."
}
$tenantId = [string]$journals[0].TenantId
$groupId = [string]$journals[0].Objects.Group

if (-not $PSCmdlet.ShouldProcess("Test lab tenant $tenantId", "Rename the scenario group '$fromName' to '$toName'"))
{
    if ($WhatIfPreference) { return }
    throw 'The operation was declined. Nothing was changed.'
}

$connected = $false
try
{
    Write-Host 'Follow the device-code sign-in instructions for the Test tenant.'
    Connect-MgGraph -TenantId $tenantId -Scopes 'Group.ReadWrite.All' -UseDeviceCode `
        -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Host
    $connected = $true
    $context = Get-MgContext
    if ($context.AuthType -ne 'Delegated' -or [string]$context.TenantId -ne $tenantId)
    {
        throw 'The authenticated Graph context is not delegated to the Test tenant. Nothing was changed.'
    }
    $uri = "https://graph.microsoft.com/v1.0/groups/$groupId"
    $group = Invoke-MgGraphRequest -Method GET -Uri $uri -ErrorAction Stop
    if ($group.displayName -ne $fromName)
    {
        throw "The group is named '$($group.displayName)', not '$fromName'. Nothing was changed."
    }
    $body = @{
        displayName = $toName
    } | ConvertTo-Json -Compress
    Invoke-MgGraphRequest -Method PATCH -Uri $uri -Body $body `
        -ContentType 'application/json' -ErrorAction Stop | Out-Null
    $group = Invoke-MgGraphRequest -Method GET -Uri $uri -ErrorAction Stop
    if ($group.displayName -ne $toName)
    {
        throw "The group name is '$($group.displayName)' after the update; expected '$toName'."
    }
    Write-Host "The Test scenario group is now named '$toName'."
}
finally
{
    if ($connected) { Disconnect-MgGraph -ErrorAction Stop | Out-Null }
}
