$ErrorActionPreference = 'Stop'

function Invoke-WorkerSecurityRequest
{
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('GET','POST','PATCH')][string]$Method = 'GET',
        [hashtable]$Body
    )
    $arguments = @{ Path = $Path; Method = $Method; ErrorAction = 'Stop' }
    if ($Body) { $arguments.Payload = ConvertTo-Json $Body -Depth 30 -Compress }
    $response = Invoke-AzRestMethod @arguments
    if ($response.StatusCode -notin 200,201,202,204)
    {
        throw "Worker security request failed (HTTP $($response.StatusCode)): $Method $Path. $($response.Content)"
    }
    if ($response.Content) { return $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
}

function Assert-M365DscHostEncryptionSupport
{
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VmSize, [Parameter(Mandatory)][string]$Location)

    $region = $Location.Replace(' ', '').ToLowerInvariant()
    $skus = @(Get-AzComputeResourceSku -Location $region -ErrorAction Stop |
        Where-Object { $_.ResourceType -eq 'virtualMachines' -and $_.Name -eq $VmSize })
    if ($skus.Count -ne 1 -or -not @($skus[0].Capabilities |
            Where-Object { $_.Name -eq 'EncryptionAtHostSupported' -and $_.Value -eq 'True' }).Count)
    {
        throw "VM size '$VmSize' in '$Location' does not advertise EncryptionAtHostSupported=True. Select a supported size before provisioning or maintenance."
    }
}

function Set-M365DscWorkerSecurity
{
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$VmResourceId,
        [switch]$AllowDeallocate
    )

    $context = Get-AzContext -ErrorAction Stop
    if ($VmResourceId -notmatch '^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft.Compute/virtualMachines/([^/]+)$' -or
        $Matches[1] -ne $context.Subscription.Id)
    {
        throw 'The worker resource ID must identify a VM in the active Azure subscription.'
    }
    $group = $Matches[2]
    $name = $Matches[3]
    $path = "${VmResourceId}?api-version=2024-07-01"
    $vm = Invoke-WorkerSecurityRequest -Path $path
    if ($vm.properties.storageProfile.osDisk.osType -ne 'Windows') { throw 'Worker security provisioning supports Windows VMs only.' }
    Assert-M365DscHostEncryptionSupport -VmSize $vm.properties.hardwareProfile.vmSize -Location $vm.location
    $needsEncryption = $vm.properties.securityProfile.encryptionAtHost -ne $true
    $state = Invoke-WorkerSecurityRequest -Path "$VmResourceId/instanceView?api-version=2024-07-01"
    $powerState = @($state.statuses | Where-Object code -Like 'PowerState/*')
    if ($powerState.Count -ne 1) { throw "Cannot determine power state for '$name'; no maintenance was attempted." }
    if ($powerState[0].code -notin 'PowerState/running','PowerState/stopped','PowerState/deallocated')
    {
        throw "VM '$name' is in a transitional power state. Retry after it reaches running, stopped or deallocated."
    }
    if ($needsEncryption -and $powerState[0].code -ne 'PowerState/deallocated' -and -not $AllowDeallocate)
    {
        throw "VM '$name' needs host encryption and must be deallocated. Drain its agents and rerun 32 Configure Worker Security.ps1 with -AllowDeallocate in an approved maintenance window."
    }
    if (-not $PSCmdlet.ShouldProcess($VmResourceId, 'Configure host encryption, system identity, Guest Configuration policy, AMA and security logging')) { return }

    if ($needsEncryption)
    {
        Initialize-M365DscProviderFeature -SubscriptionId $context.Subscription.Id `
            -ProviderNamespace 'Microsoft.Compute' -FeatureName 'EncryptionAtHost' -ErrorAction Stop
    }

    if (-not (Get-Command bicep -ErrorAction SilentlyContinue))
    {
        $bicepDirectory = Join-Path $env:LOCALAPPDATA 'Programs\Bicep CLI'
        if (-not (Test-Path -LiteralPath (Join-Path $bicepDirectory 'bicep.exe') -PathType Leaf))
        {
            throw 'Bicep CLI is required for worker security provisioning. Run bootstrap preparation or install Bicep before retrying.'
        }
        $env:PATH += [IO.Path]::PathSeparator + $bicepDirectory
    }
    $parameters = @{
        Name = "worker-security-$name"
        ResourceGroupName = $group
        TemplateFile = "$PSScriptRoot\..\templates\workerSecurity.bicep"
        TemplateParameterObject = @{
            vmName = $name
            location = $vm.location
            tags = $vm.tags ?? @{}
            remediationSuffix = [Guid]::NewGuid().ToString('N')
        }
    }
    $validationParameters = $parameters.Clone()
    $validationParameters.Remove('Name')
    Test-AzResourceGroupDeployment @validationParameters -ErrorAction Stop | ForEach-Object {
        throw "Worker security template validation failed: $($_ | Out-String)"
    }
    $restart = $false
    try
    {
        if ($needsEncryption -and $powerState[0].code -ne 'PowerState/deallocated')
        {
            Stop-AzVM -ResourceGroupName $group -Name $name -Force -ErrorAction Stop | Out-Null
            $restart = $powerState[0].code -eq 'PowerState/running'
        }
        $identity = @{ type = 'SystemAssigned' }
        if ($vm.identity.userAssignedIdentities.Count)
        {
            $identity.type = 'SystemAssigned, UserAssigned'
            $identity.userAssignedIdentities = @{}
            foreach ($id in $vm.identity.userAssignedIdentities.Keys) { $identity.userAssignedIdentities[$id] = @{} }
        }
        $properties = @{}
        if ($needsEncryption)
        {
            $security = if ($vm.properties.securityProfile) { $vm.properties.securityProfile.Clone() } else { @{} }
            $security.encryptionAtHost = $true
            $properties.securityProfile = $security
        }
        Invoke-WorkerSecurityRequest -Path $path -Method PATCH -Body @{ identity = $identity; properties = $properties } | Out-Null
        $updated = $false
        for ($attempt = 0; $attempt -lt 60; $attempt++)
        {
            $current = Invoke-WorkerSecurityRequest -Path $path
            if ($current.properties.provisioningState -eq 'Failed') { throw "VM security update failed for '$name'." }
            if ($current.properties.provisioningState -eq 'Succeeded' -and
                $current.properties.securityProfile.encryptionAtHost -eq $true -and $current.identity.type -match 'SystemAssigned')
            {
                $updated = $true
                break
            }
            Start-Sleep -Seconds 10
        }
        if (-not $updated) { throw "VM '$name' did not confirm host encryption and system identity within 10 minutes." }
    }
    finally
    {
        if ($restart) { Start-AzVM -ResourceGroupName $group -Name $name -ErrorAction Stop | Out-Null }
    }
    if ($powerState[0].code -ne 'PowerState/running')
    {
        throw "Host encryption and identity are configured for '$name'. Start the VM and rerun security provisioning to install and validate the monitoring extensions."
    }
    $deployment = New-AzResourceGroupDeployment @parameters -ErrorAction Stop
    if ($deployment.ProvisioningState -ne 'Succeeded') { throw "Worker security deployment failed for '$name'." }
    Write-Host "Security resources deployed for '$name'. Run security validation after policy remediation and log ingestion complete; deployment alone is not compliance evidence." -ForegroundColor Yellow
}

function Test-M365DscWorkerSecurity
{
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VmResourceId)

    $context = Get-AzContext -ErrorAction Stop
    if ($VmResourceId -notmatch '^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft.Compute/virtualMachines/([^/]+)$' -or
        $Matches[1] -ne $context.Subscription.Id) { throw 'Select a VM in the active Azure subscription before validation.' }
    $vm = Invoke-WorkerSecurityRequest -Path "${VmResourceId}?api-version=2024-07-01"
    if ($vm.properties.securityProfile.encryptionAtHost -ne $true) { throw 'Encryption at host is not enabled.' }
    if ($vm.identity.type -notmatch 'SystemAssigned') { throw 'System-assigned managed identity is missing.' }
    $extensions = Invoke-WorkerSecurityRequest -Path "$VmResourceId/extensions?api-version=2024-07-01"
    foreach ($required in @(
        @{ Publisher = 'Microsoft.GuestConfiguration'; Type = 'ConfigurationforWindows' },
        @{ Publisher = 'Microsoft.Azure.Monitor'; Type = 'AzureMonitorWindowsAgent' }
    ))
    {
        if (-not @($extensions.value | Where-Object {
                $_.properties.publisher -eq $required.Publisher -and $_.properties.type -eq $required.Type -and
                $_.properties.provisioningState -eq 'Succeeded'
            }).Count) { throw "Required extension '$($required.Type)' has not reached Succeeded. Wait for policy remediation/agent provisioning and retry." }
    }
    $assignmentId = "$VmResourceId/providers/Microsoft.Authorization/policyAssignments/lab-guest-configuration"
    $policy = Invoke-WorkerSecurityRequest -Path "$VmResourceId/providers/Microsoft.PolicyInsights/policyStates/latest/queryResults?api-version=2019-10-01" -Method POST
    if (-not @($policy.value | Where-Object {
            $_.policyAssignmentId -eq $assignmentId -and $_.complianceState -eq 'Compliant'
        }).Count) { throw 'Guest Configuration policy compliance is not yet confirmed. Wait for policy evaluation and retry.' }
    $associations = Invoke-WorkerSecurityRequest -Path "$VmResourceId/providers/Microsoft.Insights/dataCollectionRuleAssociations?api-version=2023-03-11"
    $rules = @($associations.value | Where-Object { $_.name -eq 'lab-security-audit' })
    if ($rules.Count -ne 1) { throw 'The lab security DCR association is missing or ambiguous.' }
    $rule = Invoke-WorkerSecurityRequest -Path "$($rules[0].properties.dataCollectionRuleId)?api-version=2023-03-11"
    $auditQuery = 'Security!*[System[band(Keywords,13510798882111488)]]'
    if (-not @($rule.properties.dataSources.windowsEventLogs | Where-Object {
            $_.xPathQueries -contains $auditQuery -and $_.streams -contains 'Microsoft-Event'
        }).Count) { throw 'The DCR must collect both Audit Success and Audit Failure security events.' }
    $destination = @($rule.properties.destinations.logAnalytics | Where-Object name -EQ 'securityWorkspace')
    if ($destination.Count -ne 1 -or -not @($rule.properties.dataFlows | Where-Object {
            $_.streams -contains 'Microsoft-Event' -and $_.destinations -contains 'securityWorkspace'
        }).Count) { throw 'The security event stream is not routed to the lab Log Analytics workspace.' }
    $workspace = Invoke-WorkerSecurityRequest -Path "$($destination[0].workspaceResourceId)?api-version=2023-09-01"
    $token = Get-AzAccessToken -ResourceUrl 'https://api.loganalytics.io' -ErrorAction Stop
    if ($token.Token -isnot [securestring]) { throw 'Restore the pinned Az.Accounts module; log validation requires a SecureString access token.' }
    try
    {
        $safeResourceId = $VmResourceId.Replace("'", "''")
        $query = "Event | where TimeGenerated > ago(1h) | where _ResourceId =~ '$safeResourceId' | where EventLog == 'Security' | summarize Events=count()"
        $result = Invoke-RestMethod -Method Post -Uri "https://api.loganalytics.io/v1/workspaces/$($workspace.properties.customerId)/query" `
            -Authentication Bearer -Token $token.Token -ContentType 'application/json' -Body (@{ query = $query } | ConvertTo-Json) -ErrorAction Stop
        if ($result.error -or -not $result.tables -or [long]$result.tables[0].rows[0][0] -lt 1)
        {
            throw 'No recent security-event ingestion was confirmed. Check OS audit policy, AMA health, DCR routing, connectivity and ingestion delay, then retry.'
        }
    }
    finally
    {
        $token.Token.Dispose()
        $token = $null
    }
    [pscustomobject]@{
        VmResourceId = $VmResourceId
        ValidatedAtUtc = [DateTime]::UtcNow.ToString('o')
        EncryptionAtHost = $true
        SystemAssignedIdentity = $true
        GuestConfigurationPolicy = 'Compliant'
        MonitorAgent = 'Succeeded'
        SecurityEventsLastHour = [long]$result.tables[0].rows[0][0]
        WorkspaceResourceId = $destination[0].workspaceResourceId
    }
}

Export-ModuleMember -Function Assert-M365DscHostEncryptionSupport,Set-M365DscWorkerSecurity,Test-M365DscWorkerSecurity
