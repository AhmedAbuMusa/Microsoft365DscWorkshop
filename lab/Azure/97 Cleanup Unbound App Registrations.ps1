[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param (
    [string[]]$EnvironmentName
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$requiredModulesPath = (Resolve-Path "$root\output\RequiredModules").Path
$env:PSModulePath = "$requiredModulesPath$([IO.Path]::PathSeparator)$env:PSModulePath"
$versions = Import-PowerShellDataFile -Path (Join-Path $root 'RequiredModules.psd1')
foreach ($moduleName in 'Microsoft.Graph.Authentication', 'Microsoft.Graph.Applications')
{
    Import-Module -Name $moduleName -RequiredVersion $versions[$moduleName] -ErrorAction Stop
}
Import-Module (Join-Path $root 'lab\Azure\AzHelpers.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'lab\Secrets\Kdbx\Store.psm1') -ErrorAction Stop
. (Join-Path $root 'lab\InteractiveInput.ps1')

$datum = New-DatumStructure -DefinitionFile (Join-Path $root 'source\Datum.yml')
$configured = @($datum.Global.Azure.Environments.Keys | ForEach-Object { [string]$_ })
if (-not $configured.Count) { throw 'Configure at least one environment in Azure.yml.' }
if ($EnvironmentName -and @($EnvironmentName | Where-Object { $_ -notin $configured }).Count)
{
    throw 'An unknown environment was requested.'
}
$selected = @($configured | Where-Object { -not $EnvironmentName -or $_ -in $EnvironmentName })
$roles = @('M365DscSetupApplication', 'M365DscLcmApplication', 'M365DscExportApplication')

Open-M365DscSecretStore -ExistingOnly
try
{
    $boundIds = @{}
    foreach ($secretName in @(Get-M365DscSecretName | Where-Object { $_ -like 'Application/*/*' }))
    {
        $secret = Get-M365DscSecret -Name $secretName
        try { $value = [Net.NetworkCredential]::new('', $secret).Password }
        finally { $secret.Dispose() }
        $id = [guid]::Empty
        if (-not [guid]::TryParse($value, [ref]$id))
        {
            throw "Invalid KDBX application binding '$secretName'; cannot safely review candidates."
        }
        $boundIds[$id.ToString()] = $true
    }

    $tenants = [ordered]@{}
    foreach ($name in $selected)
    {
        $secret = Get-M365DscSecret -Name "Environment/$name"
        try
        {
            $metadata = [Net.NetworkCredential]::new('', $secret).Password |
                ConvertFrom-Json -AsHashtable -ErrorAction Stop
        }
        finally { $secret.Dispose() }
        $tenantId = [guid]::Empty
        if ($metadata.AzTenantName -ne $datum.Global.Azure.Environments[$name].AzTenantName -or
            -not [guid]::TryParse([string]$metadata.AzTenantId, [ref]$tenantId))
        {
            throw "KDBX tenant metadata is missing or does not match '$name'."
        }
        $tenantKey = $tenantId.ToString()
        if (-not $tenants.Contains($tenantKey))
        {
            $tenants[$tenantKey] = @{ Name = $metadata.AzTenantName; Environments = [Collections.Generic.List[string]]::new() }
        }
        $tenants[$tenantKey].Environments.Add($name)
    }

    Write-Warning 'Name matches are not proof of ownership or inactivity. Verify each app and its consumers before deletion. This does not clean up roles, service principals, or checkpoints.'
    foreach ($tenantId in $tenants.Keys)
    {
        $tenant = $tenants[$tenantId]
        Write-Host "Connecting to tenant '$($tenant.Name)' ($tenantId), environments: $($tenant.Environments -join ', '). Use the Microsoft Graph device code."
        Connect-MgGraph -TenantId $tenantId -Scopes 'Application.ReadWrite.All' -UseDeviceCode `
            -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Host
        try
        {
            $context = Get-MgContext -ErrorAction Stop
            if (-not $context -or $context.TenantId -ne $tenantId)
            {
                throw "Microsoft Graph connected to an unexpected tenant for '$($tenant.Name)'."
            }
            $candidateCount = 0
            foreach ($role in $roles)
            {
                $candidates = @(Get-MgApplication -Filter "startsWith(displayName,'$role')" `
                    -Property Id,AppId,DisplayName -All -ErrorAction Stop | Where-Object {
                        $_.DisplayName -ieq $role -or ([string]$_.DisplayName).StartsWith("$role-", [StringComparison]::OrdinalIgnoreCase)
                    })
                foreach ($candidate in $candidates)
                {
                    $candidateCount++
                    $appId = [guid]::Empty
                    $objectId = [guid]::Empty
                    if (-not [guid]::TryParse([string]$candidate.AppId, [ref]$appId) -or
                        -not [guid]::TryParse([string]$candidate.Id, [ref]$objectId))
                    {
                        throw "A name-matching '$role' registration has an invalid app or object ID; no deletion was attempted for it."
                    }
                    Write-Host "`nTenant: $($tenant.Name) ($tenantId) | Environments: $($tenant.Environments -join ', ')"
                    Write-Host "Application: $($candidate.DisplayName) | App ID: $appId | Object ID: $objectId"
                    if ($boundIds.ContainsKey($appId.ToString()))
                    {
                        Write-Warning 'This app is bound in the current KDBX. Skipping it; use remove-apps for bound registrations.'
                        continue
                    }
                    if ($WhatIfPreference)
                    {
                        $null = $PSCmdlet.ShouldProcess("$($candidate.DisplayName) ($appId)", 'Delete unbound app registration')
                        continue
                    }
                    $phrase = "DELETE $appId"
                    try
                    {
                        $answer = Read-M365DscValidatedInput -Prompt 'Delete app' `
                            -Rules "Type $phrase to delete this registration; Enter skips it." -AllowEmpty -Validate {
                                param($Value)
                                if ($Value -and $Value -cne $phrase) { "Type $phrase exactly, or press Enter to skip." }
                            }
                    }
                    catch
                    {
                        if (Test-M365DscInputCancellation -ErrorRecord $_)
                        {
                            Write-Warning 'Review cancelled. Earlier deletions, if any, were not rolled back.'
                            return
                        }
                        throw
                    }
                    if (-not $answer) { Write-Host 'Skipped.'; continue }
                    if (-not $PSCmdlet.ShouldProcess("$($candidate.DisplayName) ($appId)", 'Delete unbound app registration')) { continue }
                    $current = Get-MgApplication -ApplicationId $objectId.ToString() -Property Id,AppId,DisplayName -ErrorAction Stop
                    if (-not $current -or $current.Id -ne $objectId.ToString() -or
                        $current.AppId -ne $appId.ToString() -or $current.DisplayName -cne $candidate.DisplayName)
                    {
                        throw "Registration '$appId' changed during review; it was not deleted."
                    }
                    Remove-MgApplication -ApplicationId $objectId.ToString() -Confirm:$false -ErrorAction Stop
                    Write-Host "Deleted app registration '$($candidate.DisplayName)' ($appId)."
                }
            }
            if (-not $candidateCount) { Write-Host "No matching app registrations found in tenant '$($tenant.Name)' ($tenantId)." }
        }
        finally { Disconnect-MgGraph | Out-Null }
    }
}
finally { Close-M365DscSecretStore }
