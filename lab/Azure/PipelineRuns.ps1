function Get-M365DscPipelineRunProgress
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ApiRoot,
        [Parameter(Mandatory)][int]$RunId,
        [string]$PreviousError
    )

    try
    {
        $timeline = Invoke-VSTeamRequest -Url "$ApiRoot/build/builds/$RunId/timeline?api-version=7.1" `
            -Method Get -ErrorAction Stop
    }
    catch
    {
        $message = $_.Exception.Message
        if ($message -ne $PreviousError)
        {
            Write-Warning "Could not retrieve stage/task details for run ${RunId}; run status is still being monitored: $message"
        }
        return [pscustomobject]@{
            Summary = 'timeline unavailable (run status still monitored)'
            Error = $message
        }
    }

    $records = @($timeline.records)
    $byId = @{}
    foreach ($record in $records)
    {
        if ($record.id) { $byId[[string]$record.id] = $record }
    }
    $stages = @($records | Where-Object type -EQ 'Stage')
    $finishedStages = @($stages | Where-Object state -EQ 'completed').Count
    $active = @($records | Where-Object {
        $_.state -eq 'inProgress' -and $_.type -in 'Stage', 'Phase', 'Job', 'Task'
    })
    $paths = foreach ($record in $active)
    {
        if (@($active | Where-Object parentId -EQ $record.id).Count -gt 0) { continue }

        $names = [Collections.Generic.List[string]]::new()
        $visited = @{}
        $current = $record
        $workerName = $null
        while ($current -and -not $visited.ContainsKey([string]$current.id))
        {
            $visited[[string]$current.id] = $true
            if ($current.type -in 'Stage', 'Job', 'Task') { $names.Insert(0, [string]$current.name) }
            if (-not $workerName -and $current.workerName) { $workerName = $current.workerName }
            $current = $byId[[string]$current.parentId]
        }
        $path = $names -join ' > '
        if ($workerName) { $path += " [agent: $workerName]" }
        $path
    }
    $paths = @($paths | Sort-Object -Unique)
    $summary = if ($paths.Count)
    {
        $paths -join "`n    "
    }
    else
    {
        'waiting for stage/job/agent details'
    }
    if ($stages.Count)
    {
        $summary = "stages finished: $finishedStages/$($stages.Count)`n    $summary"
    }
    [pscustomobject]@{ Summary = $summary; Error = $null }
}

function Write-M365DscPipelineRunProgress
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Run,
        [string[]]$EnvironmentNames
    )

    $name = $Run.Name -replace '^M365DSC ', ''
    $workflow = switch ($name)
    {
        build { @{ Color = 'Blue'; Impact = 'NO TENANT APPLY; may overwrite build output'; ImpactColor = 'Yellow' } }
        export { @{ Color = 'Cyan'; Impact = 'TENANT READ-ONLY; may overwrite export output'; ImpactColor = 'Yellow' } }
        deltaReport { @{ Color = 'Magenta'; Impact = 'OFFLINE COMPARISON; may overwrite reports'; ImpactColor = 'Yellow' } }
        push { @{ Color = 'DarkCyan'; Impact = 'TENANT WRITE; may overwrite configured values'; ImpactColor = 'Red' } }
        reapply { @{ Color = 'DarkMagenta'; Impact = 'TENANT WRITE; reapplies existing desired values'; ImpactColor = 'Red' } }
        test { @{ Color = 'White'; Impact = 'TENANT READ-ONLY; checks existing desired state'; ImpactColor = 'DarkGray' } }
        default { @{ Color = 'White'; Impact = 'UNKNOWN IMPACT; review workflow before running'; ImpactColor = 'Yellow' } }
    }
    $status = switch ($Run.State)
    {
        completed {
            switch ($Run.Result)
            {
                succeeded { @{ Text = 'succeeded'; Color = 'Green' } }
                failed { @{ Text = 'failed'; Color = 'Red' } }
                canceled { @{ Text = 'canceled'; Color = 'DarkGray' } }
                default { @{ Text = "completed (unconfirmed result: $($Run.Result))"; Color = 'Yellow' } }
            }
        }
        'not-queued' { @{ Text = 'pending'; Color = 'DarkYellow' } }
        inProgress { @{ Text = 'running'; Color = 'Yellow' } }
        notStarted { @{ Text = 'queued'; Color = 'DarkYellow' } }
        skipped { @{ Text = 'skipped'; Color = 'DarkGray' } }
        'queue-unconfirmed' { @{ Text = 'queue unconfirmed'; Color = 'Yellow' } }
        'monitoring-unavailable' { @{ Text = "monitoring unavailable (last known: $($Run.LastKnownState))"; Color = 'Yellow' } }
        'monitoring-timed-out' { @{ Text = "monitoring timed out (last known: $($Run.LastKnownState))"; Color = 'Yellow' } }
        default { @{ Text = "unknown state ($($Run.State))"; Color = 'Yellow' } }
    }
    if ($Run.MonitorFailures -gt 0)
    {
        $status.Text += " (poll retry $($Run.MonitorFailures); status may be stale)"
        $status.Color = 'Yellow'
    }
    Write-Host "  $name " -ForegroundColor $workflow.Color -NoNewline
    Write-Host "[$($status.Text)]" -ForegroundColor $status.Color -NoNewline
    if ($Run.RunId) { Write-Host " [run: $($Run.RunId)]" -ForegroundColor DarkGray -NoNewline }
    Write-Host " [$($workflow.Impact)]" -ForegroundColor $workflow.ImpactColor
    if ($Run.State -eq 'not-queued' -and $Run.DependsOn.Count)
    {
        Write-Host "    waiting for success: $(($Run.DependsOn -replace '^M365DSC ', '') -join ', ')" -ForegroundColor DarkYellow
    }
    if ($Run.State -in 'completed', 'queue-unconfirmed', 'skipped', 'monitoring-unavailable', 'monitoring-timed-out') { return }

    $environments = @($EnvironmentNames | Sort-Object -Unique)
    $environmentColors = @('Cyan', 'Magenta', 'Blue', 'DarkCyan', 'DarkMagenta', 'White')
    foreach ($line in @($Run.Progress -split '\r?\n'))
    {
        $text = $line.Trim()
        if (-not $text) { continue }
        if ($text -like 'stages finished:*')
        {
            Write-Host "    $text" -ForegroundColor Cyan
            continue
        }
        if ($text -like 'timeline unavailable*')
        {
            Write-Host "    $text" -ForegroundColor Yellow
            continue
        }
        if ($text -like 'waiting for*')
        {
            Write-Host "    $text" -ForegroundColor DarkGray
            continue
        }
        $stageName = ($text -split ' > ', 2)[0] -replace ' \[agent: .*\]$', ''
        $matchedEnvironment = $null
        $color = 'White'
        for ($index = 0; $index -lt $environments.Count; $index++)
        {
            if ($stageName -match ('(?:^|\s)' + [regex]::Escape($environments[$index]) + '$') -and
                ($null -eq $matchedEnvironment -or $environments[$index].Length -gt $matchedEnvironment.Length))
            {
                $matchedEnvironment = $environments[$index]
                $color = $environmentColors[$index % $environmentColors.Count]
            }
        }
        $label = if ($matchedEnvironment) { "[env: $matchedEnvironment]" } else { '[env: unspecified]' }
        Write-Host "    $label $text" -ForegroundColor $color
    }
}

function Get-M365DscPipelineRunDefinition
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Settings,
        [Parameter(Mandatory)][string[]]$PipelineNames,

        [Parameter()]
        [switch]$ConfirmMissing
    )

    $repositoryName = [string]$Settings.RepositoryName
    if ([string]::IsNullOrWhiteSpace($repositoryName) -or $repositoryName -match '^<.+>$')
    {
        throw 'Configure RepositoryName in development ProjectSettings.yml before queueing pipelines.'
    }

    $repositories = @(Get-VSTeamGitRepository -Name $repositoryName -ProjectName $Settings.ProjectName -ErrorAction Stop)
    if ($repositories.Count -ne 1 -or -not $repositories[0].id -or $repositories[0].name -ne $repositoryName)
    {
        throw "Expected exactly one Azure DevOps repository named '$repositoryName' in project '$($Settings.ProjectName)'. No pipelines were queued."
    }
    $repositoryId = $repositories[0].id
    $projectPath = [Uri]::EscapeDataString($Settings.ProjectName)
    $apiRoot = "https://dev.azure.com/$($Settings.OrganizationName)/$projectPath/_apis"
    $pipelines = (Invoke-VSTeamRequest -Url "$apiRoot/pipelines?api-version=7.1" -Method Get -ErrorAction Stop).value
    $missingNames = [Collections.Generic.List[string]]::new()
    $definitions = foreach ($pipelineName in $PipelineNames)
    {
        $displayName = "M365DSC $pipelineName"
        $matches = @($pipelines | Where-Object name -EQ $displayName)
        if ($matches.Count -eq 0 -and $ConfirmMissing)
        {
            $missingNames.Add($pipelineName)
            continue
        }
        if ($matches.Count -ne 1)
        {
            throw "Expected exactly one Azure DevOps pipeline named '$displayName'; found $($matches.Count). Run the DevOps setup or select a workload branch containing its pipeline YAML. No pipelines were queued."
        }

        $definition = Invoke-VSTeamRequest -Url "$apiRoot/build/definitions/$($matches[0].id)?api-version=7.1" `
            -Method Get -ErrorAction Stop
        if ($definition.id -ne $matches[0].id -or $definition.name -ne $displayName -or $definition.process.type -ne 2 -or
            $definition.repository.type -ne 'TfsGit' -or $definition.repository.id -ne $repositoryId)
        {
            throw "Pipeline '$displayName' is not a YAML pipeline bound to configured Azure DevOps repository '$repositoryName' ($repositoryId). Review DevOps project configuration before retrying. No pipelines were queued."
        }
        $definition
    }

    if ($missingNames.Count)
    {
        $availableNames = @($PipelineNames | Where-Object { $_ -notin $missingNames })
        if (-not $availableNames.Count)
        {
            throw "None of the selected pipeline definitions exist in Azure DevOps: $($missingNames -join ', '). Run the DevOps setup or select a workload branch containing their pipeline YAML. No pipelines were queued."
        }
        $dependencies = @{
            deltaReport = @('export')
            reapply = @('push')
            test = @('push', 'reapply')
        }
        foreach ($name in $availableNames)
        {
            $missingPrerequisites = @($dependencies[$name] | Where-Object { $_ -in $missingNames })
            if ($missingPrerequisites.Count)
            {
                throw "Cannot run '$name': selected prerequisite pipeline definition(s) are missing: $($missingPrerequisites -join ', '). Run the DevOps setup or revise the selection. No pipelines were queued."
            }
        }
        Write-Warning "Missing Azure DevOps pipeline definitions: $($missingNames -join ', '). DevOps setup does not create definitions for absent upstream YAML in configuration-only mode. No pipelines have been queued."
        Write-Host "Available selected pipelines: $($availableNames -join ', ')." -ForegroundColor Yellow
        $choice = Read-M365DscValidatedInput -Prompt 'Type RUN to continue without the missing pipelines, or press Enter to cancel' `
            -Rules 'RUN approves the reduced selection; Enter or CANCEL stops without queueing.' -AllowEmpty -Validate {
                param (
                    [Parameter()]
                    [string]$Value
                )
                if ($Value -and $Value -notin 'RUN', 'CANCEL') { 'Choose RUN or CANCEL, or press Enter to cancel.' }
            }
        if ($choice -ne 'RUN')
        {
            throw [OperationCanceledException]::new('Input cancelled by the operator. No pipelines were queued.')
        }
    }

    Write-Host "Pipeline repository: $($Settings.OrganizationName)/$($Settings.ProjectName)/$repositoryName ($repositoryId)." -ForegroundColor Cyan
    return $definitions
}

function Select-M365DscDeltaReportSourceTenant
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Environments,
        [string]$RequestedTenant
    )

    $tenants = @($Environments.Keys | ForEach-Object { [string]$Environments[$_].AzTenantName } |
        Where-Object { $_ } | Sort-Object -Unique)
    if ($tenants.Count -eq 0)
    {
        throw 'Configure AzTenantName for at least one environment in Azure.yml before running deltaReport.'
    }
    if ($RequestedTenant)
    {
        if ($tenants -notcontains $RequestedTenant)
        {
            throw "Source tenant '$RequestedTenant' is not configured in Azure.yml. Available tenants: $($tenants -join ', '). No pipelines were queued."
        }
        return $RequestedTenant
    }

    Write-Host "`nConfigured tenants for the delta report source:" -ForegroundColor Cyan
    for ($index = 0; $index -lt $tenants.Count; $index++)
    {
        Write-Host "[$($index + 1)] $($tenants[$index])" -ForegroundColor Cyan
    }
    $answer = Read-M365DscValidatedInput -Prompt 'Select delta report source tenant by number or exact name' `
        -Rules "Choose 1-$($tenants.Count) or an exact tenant name from the list." -Validate {
            param($Value)
            if ($tenants -contains $Value) { return }
            $number = 0
            if (-not [int]::TryParse($Value, [ref]$number) -or $number -lt 1 -or $number -gt $tenants.Count)
            {
                "Choose a number from 1 to $($tenants.Count) or an exact tenant name from the list."
            }
        }
    $selected = if ($tenants -contains $answer) { $answer } else { $tenants[[int]$answer - 1] }
    Write-Host "Selected delta report source tenant: $selected" -ForegroundColor Cyan
    return $selected
}

function Select-M365DscPipelineRunBranch
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Settings,
        [Parameter(Mandatory)][string]$RepositoryId,
        [string]$RequestedBranch
    )

    $projectPath = [Uri]::EscapeDataString($Settings.ProjectName)
    $uri = "https://dev.azure.com/$($Settings.OrganizationName)/$projectPath/_apis/git/repositories/$RepositoryId/stats/branches?api-version=7.1"
    $response = Invoke-VSTeamRequest -Url $uri -Method Get -ErrorAction Stop
    $branches = @($response.value | Select-Object -ExpandProperty name -ErrorAction Stop | Sort-Object -CaseSensitive -Unique)
    if ($branches.Count -eq 0)
    {
        throw "Configured Azure DevOps repository '$($Settings.RepositoryName)' does not advertise any branches. No pipelines were queued."
    }

    if ($RequestedBranch)
    {
        if ($branches -cnotcontains $RequestedBranch)
        {
            throw "Requested Azure DevOps branch '$RequestedBranch' is not available in configured repository '$($Settings.RepositoryName)'. No pipelines were queued."
        }
        Write-Host "Selected pipeline branch: $RequestedBranch" -ForegroundColor Cyan
        return $RequestedBranch
    }

    Write-Host "`nAvailable Azure DevOps branches: $($Settings.OrganizationName)/$($Settings.ProjectName)/$($Settings.RepositoryName)" -ForegroundColor Cyan
    for ($index = 0; $index -lt $branches.Count; $index++)
    {
        Write-Host "[$($index + 1)] $($branches[$index])" -ForegroundColor Cyan
    }
    $answer = Read-M365DscValidatedInput -Prompt 'Select pipeline branch by number or exact name' `
        -Rules "Choose 1-$($branches.Count) or an exact case-sensitive name from the list. Use its number for a branch named q/quit/exit." -Validate {
            param($Value)
            if ($branches -ccontains $Value) { return }
            $number = 0
            if (-not [int]::TryParse($Value, [ref]$number) -or $number -lt 1 -or $number -gt $branches.Count)
            {
                "Choose a number from 1 to $($branches.Count) or an exact branch name from the list."
            }
        }
    $selectedBranch = if ($branches -ccontains $answer) { $answer } else { $branches[[int]$answer - 1] }
    Write-Host "Selected pipeline branch: $selectedBranch" -ForegroundColor Cyan
    return $selectedBranch
}
