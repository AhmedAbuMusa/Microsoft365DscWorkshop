[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param (
    [string[]]$EnvironmentName
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$requiredModulesPath = (Resolve-Path "$root\output\RequiredModules").Path
$env:PSModulePath = "$requiredModulesPath$([IO.Path]::PathSeparator)$env:PSModulePath"
Import-Module "$PSScriptRoot\AzHelpers.psm1" -Force -ErrorAction Stop
Import-Module "$root\lab\Secrets\Kdbx\Store.psm1" -ErrorAction Stop
. "$root\lab\BootstrapCheckpointStore.ps1"

function Get-CleanupBinding
{
    param([string]$Environment, [string]$Role)
    $name = "Application/$Environment/$Role"
    if (-not (Test-M365DscSecret $name)) { return }
    $value = Get-M365DscSecret $name
    try { return [Net.NetworkCredential]::new('', $value).Password }
    finally { $value.Dispose() }
}

function Get-CleanupJson
{
    param([string]$Name)
    $value = Get-M365DscSecret $Name
    try { return [Net.NetworkCredential]::new('', $value).Password | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    finally { $value.Dispose() }
}

function Assert-CleanupAgentsRemoved
{
    param([string]$Organization, [string]$Pool, [string]$Token, [string[]]$ComputerNames)
    $headers = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$Token")) }
    $base = "https://dev.azure.com/$([Uri]::EscapeDataString($Organization))/_apis/distributedtask"
    try
    {
        $pools = @((Invoke-RestMethod -Uri "$base/pools?poolName=$([Uri]::EscapeDataString($Pool))&api-version=7.1" `
                -Headers $headers -Method Get -ErrorAction Stop).value | Where-Object name -EQ $Pool)
        if ($pools.Count -gt 1) { throw "More than one Azure DevOps agent pool is named '$Pool'." }
        if ($pools.Count -eq 0) { return }
        $agents = @((Invoke-RestMethod -Uri "$base/pools/$($pools[0].id)/agents?api-version=7.1" `
                -Headers $headers -Method Get -ErrorAction Stop).value)
    }
    catch
    {
        $statusCode = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode }
            elseif ($_.Exception.StatusCode) { [int]$_.Exception.StatusCode } else { 0 }
        if ($statusCode -eq 404)
        {
            throw "Azure DevOps agent lookup returned HTTP 404 for organization '$Organization'. Verify the organization name and PAT access; no app registrations were deleted."
        }
        throw
    }
    foreach ($computerName in $ComputerNames)
    {
        $pattern = '^{0}-\d+$' -f [regex]::Escape($computerName)
        $remaining = @($agents | Where-Object { $_.name -match $pattern })
        if ($remaining.Count)
        {
            throw "Azure DevOps agent records remain for '$computerName'. Remove workers and agents before cleaning up app registrations."
        }
    }
}

function Open-CleanupCheckpointLease
{
    param([string]$RepositoryRoot)
    $directory = Join-Path $env:LOCALAPPDATA 'Microsoft365DscWorkshop\AzureLabBootstrap'
    $binding = Get-M365DscBootstrapCheckpointBinding -RepositoryRoot $RepositoryRoot -CheckpointDirectory $directory
    if (-not $binding) { return }
    if ($binding.Kind -ne 'Active')
    {
        throw 'The bootstrap checkpoint uses a legacy binding. Run bootstrap to migrate it before cleaning up app registrations.'
    }
    $checkpointDirectory = Split-Path -Parent $binding.CheckpointPath
    $lease = [IO.File]::Open((Join-Path $checkpointDirectory 'bootstrap.lock'),
        [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try
    {
        if (Test-Path -LiteralPath $binding.CheckpointPath -PathType Leaf)
        {
            $checkpoint = Read-M365DscBootstrapStoreJson $binding.CheckpointPath
            Assert-M365DscBootstrapStoreCheckpoint $checkpoint
            if ($checkpoint.DeploymentId -cne $binding.Data.DeploymentId)
            {
                throw 'The bootstrap checkpoint does not match the active deployment binding.'
            }
            $invalid = @('register-applications', 'test-connections', 'configure-devops', 'create-vms', 'configure-agents')
            $checkpoint.CompletedStages = @($checkpoint.CompletedStages | Where-Object { $_ -notin $invalid })
            if ($checkpoint.StageStates -is [Collections.IDictionary])
            {
                foreach ($stage in $invalid) { if ($checkpoint.StageStates.Contains($stage)) { $checkpoint.StageStates.Remove($stage) } }
            }
            if ($checkpoint.CurrentStage -in $invalid) { $checkpoint.CurrentStage = $null }
            Write-M365DscBootstrapStoreJson -Path $binding.CheckpointPath -Data $checkpoint
        }
        return $lease
    }
    catch
    {
        $lease.Dispose()
        throw
    }
}

Open-M365DscSecretStore -ExistingOnly
$datum = New-DatumStructure -DefinitionFile "$root\source\Datum.yml"
$allNames = @($datum.Global.Azure.Environments.Keys)
if ($EnvironmentName -and @($EnvironmentName | Where-Object { $_ -notin $allNames }).Count)
{
    throw 'An unknown environment was requested.'
}
$names = @($allNames | Where-Object { -not $EnvironmentName -or $_ -in $EnvironmentName })
$roles = @('M365DscSetupApplication', 'M365DscLcmApplication', 'M365DscExportApplication')
$deploymentId = Get-M365DscDeploymentId
if ($deploymentId -cnotmatch '^[a-f0-9]{32}$') { throw 'The KDBX deployment ID is missing or invalid.' }
$bindings = @{}
foreach ($name in $allNames)
{
    foreach ($role in $roles)
    {
        $id = Get-CleanupBinding -Environment $name -Role $role
        if ($id)
        {
            $parsedId = [guid]::Empty
            if (-not [guid]::TryParse($id, [ref]$parsedId)) { throw "Invalid KDBX application binding for '$name' / '$role'." }
            $bindings["$name/$role"] = $parsedId.ToString()
        }
    }
}
foreach ($name in $names)
{
    foreach ($role in $roles)
    {
        $id = $bindings["$name/$role"]
        if (-not $id)
        {
            Write-Warning "No KDBX binding exists for '$name' / '$role'; it cannot be identified safely and will not be deleted."
            continue
        }
        foreach ($other in @($allNames | Where-Object { $_ -notin $names }))
        {
            foreach ($otherRole in $roles)
            {
                if ($bindings["$other/$otherRole"] -eq $id)
                {
                    throw "Application '$role' in '$name' is also bound to unselected environment '$other'. Select every environment that shares it."
                }
            }
        }
    }
}

$namesWithBindings = @($names | Where-Object {
        $name = $_
        @($roles | Where-Object { $bindings["$name/$_"] }).Count -gt 0
    })
if (-not $namesWithBindings.Count)
{
    Write-Warning 'No KDBX-bound app registrations were found in the selected environments; no app registrations were deleted. Use remove-unbound-apps to review name-matching candidates.'
    return
}
$projectSecrets = Get-CleanupJson -Name 'ProjectSettings'
if ([string]::IsNullOrWhiteSpace([string]$projectSecrets.PersonalAccessToken))
{
    throw 'The KDBX project settings do not contain the Azure DevOps PAT needed to verify agent removal.'
}

foreach ($name in $names)
{
    $environment = $datum.Global.Azure.Environments[$name]
    $metadata = Get-CleanupJson -Name "Environment/$name"
    if ($metadata.AzTenantName -ne $environment.AzTenantName -or
        [string]::IsNullOrWhiteSpace([string]$metadata.AzTenantId) -or
        [string]::IsNullOrWhiteSpace([string]$metadata.AzSubscriptionId))
    {
        throw "KDBX tenant metadata for '$name' is missing or does not match the configured tenant."
    }
    $environment.AzTenantId = $metadata.AzTenantId
    $environment.AzSubscriptionId = $metadata.AzSubscriptionId
}
$computerNames = @($names | ForEach-Object {
        $vmName = Get-M365DscAgentVmName -ProjectName $datum.Global.ProjectSettings.ProjectName -EnvironmentName $_
        $vmName.Substring(0, [Math]::Min($vmName.Length, 15))
    })
Assert-CleanupAgentsRemoved -Organization $datum.Global.ProjectSettings.OrganizationName `
    -Pool $datum.Global.ProjectSettings.AgentPoolName -Token $projectSecrets.PersonalAccessToken `
    -ComputerNames $computerNames

foreach ($name in $names)
{
    $environment = $datum.Global.Azure.Environments[$name]
    Connect-M365Dsc -TenantId $environment.AzTenantId -TenantName $environment.AzTenantName `
        -SubscriptionId $environment.AzSubscriptionId -SkipExchangeOnline:($environment.HasExchangeOnline -eq $false) -ErrorAction Stop
    try
    {
        if (-not (Test-M365DscConnection -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId `
                    -SkipExchangeOnline:($environment.HasExchangeOnline -eq $false))) { throw "Connection mismatch for '$name'." }
        if (Get-M365DscAgentVm -ProjectName $datum.Global.ProjectSettings.ProjectName -EnvironmentName $name)
        {
            throw "Worker VM for '$name' still exists. Remove workers before cleaning up app registrations."
        }
    }
    finally { Disconnect-M365Dsc -KeepAzureContext }
}

if (-not $PSCmdlet.ShouldProcess(($names -join ', '), 'Remove KDBX-bound app registrations and permissions')) { return }
$lease = Open-CleanupCheckpointLease -RepositoryRoot $root
try
{
    foreach ($name in $names)
    {
        $environment = $datum.Global.Azure.Environments[$name]
        Connect-M365Dsc -TenantId $environment.AzTenantId -TenantName $environment.AzTenantName `
            -SubscriptionId $environment.AzSubscriptionId -SkipExchangeOnline:($environment.HasExchangeOnline -eq $false) -ErrorAction Stop
        try
        {
            if (-not (Test-M365DscConnection -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId `
                        -SkipExchangeOnline:($environment.HasExchangeOnline -eq $false))) { throw "Connection mismatch for '$name'." }
            foreach ($role in $roles)
            {
                $id = $bindings["$name/$role"]
                if (-not $id) { continue }
                $expectedName = "$role-$deploymentId"
                $apps = @(Get-MgApplication -Filter "appId eq '$id'" -All -ErrorAction Stop | Where-Object { $null -ne $_ })
                $principals = @(Get-MgServicePrincipal -Filter "appId eq '$id'" -All -ErrorAction Stop | Where-Object { $null -ne $_ })
                if ($apps.Count -gt 1 -or $principals.Count -gt 1 -or
                    ($apps.Count -and $apps[0].DisplayName -cne $expectedName) -or
                    ($principals.Count -and $principals[0].DisplayName -cne $expectedName))
                {
                    throw "Application '$role' in '$name' does not uniquely match its KDBX deployment binding; nothing was removed for it."
                }
                if ($principals.Count)
                {
                    $principalId = [string]$principals[0].Id
                    if (-not $principalId) { throw "Missing service principal ID for '$expectedName'." }
                    $identity = Get-M365DscIdentity -Name $expectedName
                    if (-not $identity -or $identity.AppId -ne $id -or $identity.AppPrincipalId -ne $principalId)
                    {
                        throw "Cannot verify the service principal for '$expectedName'."
                    }
                    Remove-M365DscIdentityPermission -Identity $identity -SkipGraphApiPermissions -ErrorAction Stop
                    foreach ($assignment in @(Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $principalId -All -ErrorAction Stop |
                            Where-Object { $null -ne $_ }))
                    {
                        Remove-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $principalId -AppRoleAssignmentId $assignment.Id -ErrorAction Stop
                    }
                    foreach ($assignment in @(Get-MgRoleManagementDirectoryRoleAssignment -Filter "principalId eq '$principalId'" -All -ErrorAction Stop |
                            Where-Object { $null -ne $_ }))
                    {
                        Remove-MgRoleManagementDirectoryRoleAssignment -UnifiedRoleAssignmentId $assignment.Id -ErrorAction Stop
                    }
                    $scope = "/subscriptions/$($environment.AzSubscriptionId)"
                    foreach ($assignment in @(Get-AzRoleAssignment -ObjectId $principalId -RoleDefinitionName Reader -Scope $scope -ErrorAction Stop |
                            Where-Object { $_.Scope -ieq $scope }))
                    {
                        if (-not (Remove-AzRoleAssignment -InputObject $assignment -PassThru -ErrorAction Stop))
                        {
                            throw "Failed to remove Azure Reader role assignment for '$expectedName'."
                        }
                    }
                    if ($identity.ExchangePrincipalId)
                    {
                        Remove-ServicePrincipal -Identity $identity.ExchangePrincipalId -Confirm:$false -ErrorAction Stop
                    }
                    Remove-MgServicePrincipal -ServicePrincipalId $principalId -ErrorAction Stop
                }
                if ($apps.Count)
                {
                    if (-not $apps[0].Id) { throw "Missing application object ID for '$expectedName'." }
                    Remove-MgApplication -ApplicationId $apps[0].Id -ErrorAction Stop
                }
                Remove-M365DscApplicationBinding -EnvironmentName $name -IdentityName $role -ApplicationId $id
                Write-Host "Removed app registration '$expectedName' and its KDBX application binding for '$name'."
            }
        }
        finally { Disconnect-M365Dsc -KeepAzureContext }
    }
}
finally { if ($lease) { $lease.Dispose() } }

Write-Warning 'KDBX certificates and environment metadata are retained. Rerun app setup and republish pipeline credentials before reusing the lab.'
