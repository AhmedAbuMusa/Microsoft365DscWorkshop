[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$requiredModulesPath = (Resolve-Path "$root\output\RequiredModules").Path
$env:PSModulePath = "$requiredModulesPath$([IO.Path]::PathSeparator)$env:PSModulePath"
$requiredModuleVersions = Import-PowerShellDataFile -Path (Join-Path $root 'RequiredModules.psd1')

foreach ($moduleName in 'Az.Accounts', 'Az.Compute', 'Az.Resources',
    'Microsoft.Graph.Authentication', 'Microsoft.Graph.Applications',
    'Microsoft.Graph.Identity.DirectoryManagement')
{
    Import-Module -Name $moduleName -RequiredVersion $requiredModuleVersions[$moduleName] -ErrorAction Stop
}
Import-Module (Join-Path $root 'lab\Azure\AzHelpers.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path $root 'lab\Secrets\Kdbx\Store.psm1') -ErrorAction Stop
. (Join-Path $root 'lab\InteractiveInput.ps1')

$datum = New-DatumStructure -DefinitionFile (Join-Path $root 'source\Datum.yml')
Open-M365DscSecretStore -ExistingOnly
$projectSettingsSecret = Get-M365DscSecret -Name 'ProjectSettings'
try
{
    $storedProjectSettings = [Net.NetworkCredential]::new('', $projectSettingsSecret).Password |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
}
finally { $projectSettingsSecret.Dispose() }
$datum.Global.ProjectSettings.PersonalAccessToken = $storedProjectSettings.PersonalAccessToken
$configuredEnvironments = @($datum.Global.Azure.Environments.Keys | ForEach-Object { [string]$_ })
if (-not $configuredEnvironments.Count)
{
    throw 'Configure at least one environment in Azure.yml before auditing pipeline resources.'
}
if ($EnvironmentName -and @($EnvironmentName | Where-Object { $_ -notin $configuredEnvironments }).Count)
{
    throw 'An unknown environment was requested.'
}
$selectedEnvironments = @($configuredEnvironments | Where-Object { -not $EnvironmentName -or $_ -in $EnvironmentName })
$environmentMetadata = @{}
foreach ($envName in $selectedEnvironments)
{
    $metadataSecret = Get-M365DscSecret -Name "Environment/$envName"
    try
    {
        $metadata = [Net.NetworkCredential]::new('', $metadataSecret).Password |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    finally { $metadataSecret.Dispose() }
    $environment = $datum.Global.Azure.Environments[$envName]
    if ($metadata.AzTenantName -ne $environment.AzTenantName -or
        -not [guid]::TryParse([string]$metadata.AzTenantId, [ref]([guid]::Empty)) -or
        -not [guid]::TryParse([string]$metadata.AzSubscriptionId, [ref]([guid]::Empty)))
    {
        throw "KDBX tenant/subscription metadata is missing or does not match '$envName'. No local or cloud resources were changed."
    }
    $environmentMetadata[$envName] = $metadata
}
$settings = $datum.Global.ProjectSettings
if ([string]::IsNullOrWhiteSpace([string]$settings.PersonalAccessToken))
{
    throw 'The KDBX project settings do not contain the Azure DevOps PAT required for a read-only inventory.'
}

$results = [Collections.Generic.List[object]]::new()
function Add-InventoryResult
{
    param(
        [Parameter(Mandatory)][string]$Area,
        [string]$Environment = 'Shared',
        [Parameter(Mandatory)][string]$Resource,
        [Parameter(Mandatory)][string]$Status,
        [Parameter(Mandatory)][string]$Details
    )
    $results.Add([pscustomobject]@{
        Area = $Area
        Environment = $Environment
        Resource = $Resource
        Status = $Status
        Details = $Details
    })
}

$organization = [Uri]::EscapeDataString([string]$settings.OrganizationName)
$project = [Uri]::EscapeDataString([string]$settings.ProjectName)
$headers = @{
    Authorization = 'Basic ' + [Convert]::ToBase64String(
        [Text.Encoding]::ASCII.GetBytes(":$($settings.PersonalAccessToken)"))
}

function Invoke-AdoInventoryGet
{
    param([Parameter(Mandatory)][string]$Uri)
    try
    {
        return Invoke-RestMethod -Uri $Uri -Headers $headers -Method Get -ErrorAction Stop
    }
    catch
    {
        $statusCode = 0
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode)
        {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
        if ($statusCode -eq 404) { return $null }
        throw "Azure DevOps read failed for '$Uri': $($_.Exception.Message)"
    }
}

function Get-AdoInventoryItems
{
    param([Parameter(Mandatory)][string]$Uri)
    $response = Invoke-AdoInventoryGet -Uri $Uri
    if ($null -eq $response) { return @() }
    return @($response.value)
}

$projectUri = "https://dev.azure.com/$organization/_apis/projects/$project?api-version=7.1"
$projectResult = Invoke-AdoInventoryGet -Uri $projectUri
if ($projectResult)
{
    Add-InventoryResult -Area 'Azure DevOps' -Resource "Project: $($settings.ProjectName)" `
        -Status Present -Details "Project is accessible in organization '$($settings.OrganizationName)'."
}
else
{
    Add-InventoryResult -Area 'Azure DevOps' -Resource "Project: $($settings.ProjectName)" `
        -Status Missing -Details "Project was not found in organization '$($settings.OrganizationName)'."
}

$repositoryResult = $null
$pipelineResults = @()
$queueResult = $null
$agentPoolId = $null
$environmentsResult = @()
$variableGroups = @()
$secureFiles = @()
if ($projectResult)
{
    $repositories = Get-AdoInventoryItems -Uri "https://dev.azure.com/$organization/$project/_apis/git/repositories?api-version=7.1"
    $repositoryResult = @($repositories | Where-Object name -EQ $settings.RepositoryName)
    Add-InventoryResult -Area 'Azure DevOps' -Resource "Git repository: $($settings.RepositoryName)" `
        -Status $(if ($repositoryResult.Count -eq 1) { 'Present' } else { 'Missing' }) `
        -Details $(if ($repositoryResult.Count -eq 1) { 'Configured repository is available.' } else { 'Configured repository was not found or is ambiguous.' })

    $pipelines = Get-AdoInventoryItems -Uri "https://dev.azure.com/$organization/$project/_apis/pipelines?api-version=7.1"
    foreach ($pipelineName in 'build', 'export', 'deltaReport', 'push', 'reapply', 'test')
    {
        $displayName = "M365DSC $pipelineName"
        $matches = @($pipelines | Where-Object name -EQ $displayName)
        $pipelineStatus = if ($matches.Count -eq 1) { 'Present' } else { 'Missing' }
        $pipelineDetails = if ($matches.Count -eq 1) { "Pipeline definition is available (ID $($matches[0].id))." }
            else { "Expected exactly one definition named '$displayName'; found $($matches.Count)." }
        Add-InventoryResult -Area 'Azure DevOps' -Resource "Pipeline: $displayName" `
            -Status $pipelineStatus -Details $pipelineDetails
    }

    $queues = Get-AdoInventoryItems -Uri "https://dev.azure.com/$organization/$project/_apis/distributedtask/queues?api-version=7.1"
    $queueMatches = @($queues | Where-Object name -EQ $settings.AgentPoolName)
    if ($queueMatches.Count -eq 1)
    {
        $queueResult = $queueMatches[0]
        $agentPoolId = $queueResult.pool.id
        Add-InventoryResult -Area 'Azure DevOps' -Resource "Project agent queue: $($settings.AgentPoolName)" `
            -Status Present -Details 'Pipeline queue is available.'
    }
    else
    {
        Add-InventoryResult -Area 'Azure DevOps' -Resource "Project agent queue: $($settings.AgentPoolName)" `
            -Status Missing -Details "Expected exactly one project queue; found $($queueMatches.Count)."
    }

    $adoEnvironmentsUri = "https://dev.azure.com/$organization/$project/_apis/distributedtask/environments?api-version=7.1-preview.1"
    $environmentsResult = Get-AdoInventoryItems -Uri $adoEnvironmentsUri
    $variableGroups = Get-AdoInventoryItems -Uri "https://dev.azure.com/$organization/$project/_apis/distributedtask/variablegroups?api-version=7.1-preview.2"
    $secureFiles = Get-AdoInventoryItems -Uri "https://dev.azure.com/$organization/$project/_apis/distributedtask/securefiles?api-version=7.1-preview.1"
}
else
{
    Add-InventoryResult -Area 'Azure DevOps' -Resource "Git repository: $($settings.RepositoryName)" `
        -Status Unknown -Details 'Not checked because the configured project is missing.'
    foreach ($pipelineName in 'build', 'export', 'deltaReport', 'push', 'reapply', 'test')
    {
        Add-InventoryResult -Area 'Azure DevOps' -Resource "Pipeline: M365DSC $pipelineName" `
            -Status Unknown -Details 'Not checked because the configured project is missing.'
    }
    Add-InventoryResult -Area 'Azure DevOps' -Resource "Project agent queue: $($settings.AgentPoolName)" `
        -Status Unknown -Details 'Not checked because the configured project is missing.'
}

if ($agentPoolId)
{
    $agentsResponse = Invoke-AdoInventoryGet -Uri `
        "https://dev.azure.com/$organization/_apis/distributedtask/pools/$agentPoolId/agents?includeCapabilities=true&api-version=7.1"
    $agents = if ($agentsResponse) { @($agentsResponse.value) } else { @() }
}
else { $agents = @() }

foreach ($environment in $selectedEnvironments)
{
    if ($projectResult)
    {
        $adoEnvironment = @($environmentsResult | Where-Object name -EQ $environment)
        Add-InventoryResult -Area 'Azure DevOps' -Environment $environment -Resource 'Pipeline environment' `
            -Status $(if ($adoEnvironment.Count -eq 1) { 'Present' } else { 'Missing' }) `
            -Details $(if ($adoEnvironment.Count -eq 1) { 'Environment is available.' } else { 'Expected exactly one environment.' })

        $groupName = "M365DSC-$environment-Secrets"
        $groups = @($variableGroups | Where-Object name -EQ $groupName)
        if ($groups.Count -eq 1)
        {
            $groupVariables = $groups[0].variables
            $environmentPrefix = "M365DSC_$($environment.ToUpperInvariant())"
            $requiredVariables = @(
                @{ Name = "${environmentPrefix}_TENANT_ID"; Pattern = '^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$' }
                @{ Name = "${environmentPrefix}_LCM_APPLICATION_ID"; Pattern = '^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$' }
                @{ Name = "${environmentPrefix}_LCM_CERTIFICATE_THUMBPRINT"; Pattern = '^[0-9a-fA-F]{40}$' }
                @{ Name = "${environmentPrefix}_EXPORT_APPLICATION_ID"; Pattern = '^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$' }
                @{ Name = "${environmentPrefix}_EXPORT_CERTIFICATE_THUMBPRINT"; Pattern = '^[0-9a-fA-F]{40}$' }
                @{ Name = 'M365DSC_EXPORT_PFX_PASSWORD'; Secret = $true }
            )
            $missingVariables = @(
                foreach ($requiredVariable in $requiredVariables)
                {
                    $variableProperty = $groupVariables.PSObject.Properties[$requiredVariable.Name]
                    if (-not $variableProperty -or
                        ($requiredVariable.Secret -and -not $variableProperty.Value.isSecret) -or
                        ($requiredVariable.Pattern -and [string]$variableProperty.Value.value -notmatch $requiredVariable.Pattern))
                    {
                        $requiredVariable.Name
                    }
                }
            )
            Add-InventoryResult -Area 'Azure DevOps' -Environment $environment -Resource "Variable group: $groupName" `
                -Status $(if ($missingVariables.Count) { 'Missing' } else { 'Present' }) `
                -Details $(if ($missingVariables.Count) { "Missing required variable names or secret flag: $($missingVariables -join ', ')." }
                    else { 'Required variable names exist; secret values were not read or displayed.' })
        }
        else
        {
            Add-InventoryResult -Area 'Azure DevOps' -Environment $environment -Resource "Variable group: $groupName" `
                -Status Missing -Details "Expected exactly one variable group; found $($groups.Count)."
        }

        $secureFileName = "M365DSC-$environment-Secrets.Export.pfx"
        $secureFileMatches = @($secureFiles | Where-Object name -EQ $secureFileName)
        Add-InventoryResult -Area 'Azure DevOps' -Environment $environment -Resource "Export secure file: $secureFileName" `
            -Status $(if ($secureFileMatches.Count -eq 1) { 'Present' } else { 'Missing' }) `
            -Details $(if ($secureFileMatches.Count -eq 1) { 'Secure file exists; contents were not downloaded.' }
                else { "Expected exactly one secure file; found $($secureFileMatches.Count)." })
    }
    else
    {
        foreach ($resource in 'Pipeline environment', "Variable group: M365DSC-$environment-Secrets",
            "Export secure file: M365DSC-$environment-Secrets.Export.pfx")
        {
            Add-InventoryResult -Area 'Azure DevOps' -Environment $environment -Resource $resource `
                -Status Unknown -Details 'Not checked because the configured project is missing.'
        }
    }

    $vmName = Get-M365DscAgentVmName -ProjectName $settings.ProjectName -EnvironmentName $environment
    $computerName = $vmName.Substring(0, [Math]::Min($vmName.Length, 15))
    $agentPattern = '^{0}-\d+$' -f [regex]::Escape($computerName)
    $matchingAgents = @($agents | Where-Object { $_.name -match $agentPattern })
    $onlineAgents = @($matchingAgents | Where-Object {
        $_.status -eq 'online' -and $_.userCapabilities.buildEnvironment -eq $environment
    })
    $agentStatus = if ($onlineAgents.Count) { 'Present' } elseif ($matchingAgents.Count) { 'Review' } else { 'Missing' }
    $agentDetails = if ($onlineAgents.Count) { "$($onlineAgents.Count) online agent(s) advertise the required buildEnvironment capability." }
        elseif ($matchingAgents.Count) { 'Matching agent records exist, but none is online with the required environment capability.' }
        else { 'No matching worker agent record was found in the configured pool.' }
    Add-InventoryResult -Area 'Azure DevOps' -Environment $environment -Resource "Worker agent: $computerName" `
        -Status $agentStatus -Details $agentDetails
}

$deploymentId = Get-M365DscDeploymentId
$roles = 'M365DscSetupApplication', 'M365DscLcmApplication', 'M365DscExportApplication'
$graphScopes = @('Application.Read.All', 'Directory.Read.All')
function Invoke-InventorySignIn
{
    param(
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][scriptblock]$SignIn,
        [Parameter(Mandatory)][scriptblock]$Reset
    )
    while ($true)
    {
        try
        {
            & $SignIn
            return
        }
        catch
        {
            if (Test-M365DscInputCancellation -ErrorRecord $_) { throw }
            Confirm-M365DscInputRetry -Message "$Service sign-in failed for '$envName' ($($environment.AzTenantName)): $($_.Exception.Message) Retry to sign in using another account with access to the configured tenant/subscription, or Cancel to stop inventory."
        }
        & $Reset
    }
}

foreach ($envName in $selectedEnvironments)
{
    $environment = $datum.Global.Azure.Environments[$envName]
    $metadata = $environmentMetadata[$envName]
    if (-not $metadata.AzTenantId -or -not $metadata.AzSubscriptionId)
    {
        throw "KDBX tenant/subscription metadata is missing for '$envName'; Azure resources cannot be audited."
    }

    Write-Host "Connecting read-only inventory to '$envName' ($($environment.AzTenantName)). Follow the Azure and Microsoft Graph device-code instructions if prompted."
    Invoke-InventorySignIn -Service Azure -SignIn {
        Connect-AzAccount -Tenant $metadata.AzTenantId -Subscription $metadata.AzSubscriptionId `
            -UseDeviceAuthentication -Scope Process -Force -ErrorAction Stop | Out-Null
        $context = Get-AzContext -ErrorAction Stop
        if (-not $context -or $context.Tenant.Id -ne $metadata.AzTenantId -or $context.Subscription.Id -ne $metadata.AzSubscriptionId)
        {
            throw "Azure connected to an unexpected tenant or subscription for '$envName'."
        }
    } -Reset {
        Disconnect-AzAccount -Scope Process -ErrorAction Stop | Out-Null
    }
    Invoke-InventorySignIn -Service 'Microsoft Graph' -SignIn {
        Connect-MgGraph -TenantId $metadata.AzTenantId -Scopes $graphScopes -UseDeviceCode `
            -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Host
        $graphContext = Get-MgContext -ErrorAction Stop
        if (-not $graphContext -or $graphContext.TenantId -ne $metadata.AzTenantId)
        {
            throw "Microsoft Graph connected to an unexpected tenant for '$envName'."
        }
    } -Reset {
        if (Get-MgContext -ErrorAction Stop) { Disconnect-MgGraph -ErrorAction Stop | Out-Null }
    }
    try
    {
        $vm = Get-M365DscAgentVm -ProjectName $settings.ProjectName -EnvironmentName $envName -ErrorAction Stop
        if ($vm)
        {
            $powerState = @($vm.Statuses | Where-Object Code -Like 'PowerState/*' | Select-Object -ExpandProperty DisplayStatus -First 1)
            $vmStatus = if ($powerState -contains 'VM running') { 'Present' } else { 'Review' }
            Add-InventoryResult -Area Azure -Environment $envName -Resource "Worker VM: $($vm.Name)" `
                -Status $vmStatus -Details $(if ($powerState.Count) { "VM exists; $($powerState -join ', ')." } else { 'VM exists; power state was not returned.' })
        }
        else
        {
            Add-InventoryResult -Area Azure -Environment $envName -Resource "Worker VM: $(Get-M365DscAgentVmName -ProjectName $settings.ProjectName -EnvironmentName $envName)" `
                -Status Missing -Details 'No matching worker VM was found in the selected subscription.'
        }

        $workerIdentityName = Get-M365DscAgentIdentityName -ProjectName $settings.ProjectName -EnvironmentName $envName
        $managedIdentities = @(Get-AzResource -ResourceType 'Microsoft.ManagedIdentity/userAssignedIdentities' -ErrorAction Stop |
            Where-Object Name -EQ $workerIdentityName)
        $workerPrincipals = @(Get-MgServicePrincipal -Filter "displayName eq '$workerIdentityName'" -All -ErrorAction Stop)
        $identityAttached = $false
        if ($vm -and $managedIdentities.Count -eq 1)
        {
            $identityAttached = @($vm.Identity.UserAssignedIdentities.Keys | Where-Object {
                [string]::Equals([string]$_, [string]$managedIdentities[0].ResourceId, [StringComparison]::OrdinalIgnoreCase)
            }).Count -gt 0
        }
        $identityStatus = if ($managedIdentities.Count -eq 1 -and $workerPrincipals.Count -eq 1 -and $identityAttached) { 'Present' } else { 'Missing' }
        Add-InventoryResult -Area Azure -Environment $envName -Resource "Worker managed identity: $workerIdentityName" `
            -Status $identityStatus -Details $(if ($identityStatus -eq 'Present') { 'User-assigned identity, service principal, and VM assignment are present.' }
                else { 'Expected one managed identity and service principal attached to the worker VM.' })
        if ($workerPrincipals.Count -eq 1)
        {
            $ownerAssignments = @(Get-AzRoleAssignment -ObjectId $workerPrincipals[0].Id -ErrorAction Stop |
                Where-Object RoleDefinitionName -EQ 'Owner')
            Add-InventoryResult -Area Security -Environment $envName -Resource "Azure Owner assignment: $workerIdentityName" `
                -Status $(if ($ownerAssignments.Count) { 'Review' } else { 'Clear' }) `
                -Details $(if ($ownerAssignments.Count) { "Found $($ownerAssignments.Count) Owner assignment(s). Confirm business necessity and least-privilege scope; this audit does not remove them." }
                    else { 'No Azure Owner assignment was found for this managed identity.' })
        }
        else
        {
            Add-InventoryResult -Area Security -Environment $envName -Resource "Azure Owner assignment: $workerIdentityName" `
                -Status Unknown -Details 'Could not uniquely resolve the worker service principal.'
        }

        foreach ($role in $roles)
        {
            $bindingName = "Application/$envName/$role"
            if (-not (Test-M365DscSecret $bindingName))
            {
                $nameFilter = "startsWith(displayName,'$role')"
                $candidates = @(Get-MgApplication -Filter $nameFilter -Property Id,AppId,DisplayName -All -ErrorAction Stop |
                    Where-Object { $_.DisplayName -ieq $role -or ([string]$_.DisplayName).StartsWith("$role-", [StringComparison]::OrdinalIgnoreCase) })
                $principalCandidates = @(Get-MgServicePrincipal -Filter $nameFilter -All -ErrorAction Stop |
                    Where-Object { $_.DisplayName -ieq $role -or ([string]$_.DisplayName).StartsWith("$role-", [StringComparison]::OrdinalIgnoreCase) })

                Add-InventoryResult -Area KDBX -Environment $envName -Resource "Application binding: $role" `
                    -Status Missing -Details 'No KDBX binding exists; name matches are candidates only and are not linked to this deployment.'
                Add-InventoryResult -Area Entra -Environment $envName -Resource "Application registration: $role" `
                    -Status $(if ($candidates.Count) { 'Review' } else { 'Missing' }) `
                    -Details $(if ($candidates.Count) { "Found $($candidates.Count) name-matching registration(s); ownership and pipeline use are unverified." }
                        else { "No registration named '$role' or starting with '$role-' was found in this tenant." })
                Add-InventoryResult -Area Entra -Environment $envName -Resource "Service principal: $role" `
                    -Status $(if ($principalCandidates.Count) { 'Review' } else { 'Missing' }) `
                    -Details $(if ($principalCandidates.Count) { "Found $($principalCandidates.Count) name-matching service principal(s); ownership and pipeline use are unverified." }
                        else { "No service principal named '$role' or starting with '$role-' was found in this tenant." })
                foreach ($candidate in $candidates)
                {
                    Add-InventoryResult -Area Entra -Environment $envName -Resource "Candidate app: $role" `
                        -Status Review -Details "Name: $($candidate.DisplayName); app ID: $($candidate.AppId); object ID: $($candidate.Id). Unbound; verify ownership."
                }
                foreach ($candidate in $principalCandidates)
                {
                    Add-InventoryResult -Area Entra -Environment $envName -Resource "Candidate service principal: $role" `
                        -Status Review -Details "Name: $($candidate.DisplayName); app ID: $($candidate.AppId); object ID: $($candidate.Id). Unbound; verify ownership."
                }
                continue
            }
            $binding = Get-M365DscSecret $bindingName
            try { $applicationId = [Net.NetworkCredential]::new('', $binding).Password }
            finally { $binding.Dispose() }

            $expectedName = "$role-$deploymentId"
            $applications = @(Get-MgApplication -Filter "appId eq '$applicationId'" -Property Id,DisplayName,KeyCredentials -All -ErrorAction Stop)
            $principals = @(Get-MgServicePrincipal -Filter "appId eq '$applicationId'" -All -ErrorAction Stop)
            $applicationExists = $applications.Count -eq 1 -and $applications[0].DisplayName -ceq $expectedName
            $principalExists = $principals.Count -eq 1 -and $principals[0].DisplayName -ceq $expectedName
            $appStatus = if ($applicationExists -and $principalExists) { 'Present' } else { 'Missing' }
            Add-InventoryResult -Area Entra -Environment $envName -Resource "Application registration: $role" `
                -Status $appStatus -Details $(if ($appStatus -eq 'Present') { 'KDBX-bound application and service principal match the current deployment.' }
                    else { 'Application or service principal is missing, ambiguous, or does not match the deployment name.' })

            if ($appStatus -eq 'Present')
            {
                $validKeys = @($applications[0].KeyCredentials | Where-Object {
                    $_.Type -eq 'AsymmetricX509Cert' -and $_.Usage -eq 'Verify' -and
                    $_.StartDateTime -le [DateTime]::UtcNow -and $_.EndDateTime -gt [DateTime]::UtcNow
                })
                $expiry = if ($validKeys.Count) { ($validKeys | Sort-Object EndDateTime -Descending | Select-Object -First 1).EndDateTime }
                    else { $null }
                $appCertStatus = if (-not $expiry) { 'Missing' }
                    elseif ($expiry -le [DateTime]::UtcNow.AddDays(30)) { 'Review' }
                    else { 'Present' }
                Add-InventoryResult -Area Entra -Environment $envName -Resource "Active application certificate: $role" `
                    -Status $appCertStatus -Details $(if ($expiry) { "At least one registered certificate is currently valid; latest expiration $($expiry.ToString('u'))." }
                        else { 'No currently valid certificate credential was found.' })

                $ownerAssignments = @(Get-AzRoleAssignment -ObjectId $principals[0].Id -ErrorAction Stop |
                    Where-Object RoleDefinitionName -EQ 'Owner')
                Add-InventoryResult -Area Security -Environment $envName -Resource "Azure Owner assignment: $role" `
                    -Status $(if ($ownerAssignments.Count) { 'Review' } else { 'Clear' }) `
                    -Details $(if ($ownerAssignments.Count) { "Found $($ownerAssignments.Count) Owner assignment(s); confirm business necessity and least-privilege scope." }
                        else { 'No Azure Owner assignment was found for this application.' })
            }

            $certificateName = "Certificate/$envName/$role"
            if (-not (Test-M365DscSecret $certificateName))
            {
                Add-InventoryResult -Area KDBX -Environment $envName -Resource "Stored certificate: $role" `
                    -Status Missing -Details 'No active certificate record exists in KDBX.'
            }
            else
            {
                $storedCertificate = Get-M365DscStoredCertificate -EnvironmentName $envName -IdentityName $role -AllowExpired
                try
                {
                    $storedCertStatus = if ($storedCertificate.NotAfter -le [DateTime]::Now) { 'Missing' }
                        elseif ($storedCertificate.NotAfter -le [DateTime]::Now.AddDays(30)) { 'Review' }
                        else { 'Present' }
                    Add-InventoryResult -Area KDBX -Environment $envName -Resource "Stored certificate: $role" `
                        -Status $storedCertStatus -Details "Stored certificate expires $($storedCertificate.NotAfter.ToString('u'))."
                    if ($applications.Count -eq 1)
                    {
                        $thumbprintBytes = @(
                            for ($index = 0; $index -lt $storedCertificate.Thumbprint.Length; $index += 2)
                            {
                                [Convert]::ToByte($storedCertificate.Thumbprint.Substring($index, 2), 16)
                            }
                        )
                        $expectedKeyIdentifier = [Convert]::ToBase64String([byte[]]$thumbprintBytes)
                        $matchingKey = @($applications[0].KeyCredentials | Where-Object {
                            $_.CustomKeyIdentifier -and
                            [Convert]::ToBase64String([byte[]]$_.CustomKeyIdentifier) -eq $expectedKeyIdentifier -and
                            $_.EndDateTime -gt [DateTime]::UtcNow
                        })
                        Add-InventoryResult -Area KDBX -Environment $envName -Resource "Stored certificate registered in Entra: $role" `
                            -Status $(if ($matchingKey.Count) { 'Present' } else { 'Missing' }) `
                            -Details $(if ($matchingKey.Count) { 'The active KDBX certificate thumbprint matches a registered Entra credential.' }
                                else { 'The active KDBX certificate was not found among registered Entra credentials.' })
                    }
                }
                finally
                {
                    $storedCertificate.Password.Dispose()
                    [Array]::Clear($storedCertificate.Pfx, 0, $storedCertificate.Pfx.Length)
                }
            }
        }
    }
    finally
    {
        Disconnect-MgGraph | Out-Null
    }
}

Close-M365DscSecretStore
Write-Host "`nPipeline resource inventory (read-only)" -ForegroundColor Cyan
$results | Sort-Object Area, Environment, Resource | Format-Table Area, Environment, Resource, Status, Details -AutoSize -Wrap
$missingCount = @($results | Where-Object Status -EQ 'Missing').Count
$reviewCount = @($results | Where-Object Status -EQ 'Review').Count
$unknownCount = @($results | Where-Object Status -EQ 'Unknown').Count
Write-Host "Summary: $missingCount missing; $reviewCount review; $unknownCount unknown. Present means existence was checked, not workload or S360 compliance."
Write-Host 'No Azure DevOps, Azure, Entra, or KDBX resources were changed.'
