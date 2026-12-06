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

function Get-M365DscPipelineRunDefinition
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Settings,
        [Parameter(Mandatory)][string[]]$PipelineNames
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
    $definitions = foreach ($pipelineName in $PipelineNames)
    {
        $displayName = "M365DSC $pipelineName"
        $matches = @($pipelines | Where-Object name -EQ $displayName)
        if ($matches.Count -ne 1)
        {
            throw "Expected exactly one Azure DevOps pipeline named '$displayName'; found $($matches.Count). No pipelines were queued."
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

    Write-Host "Pipeline repository: $($Settings.OrganizationName)/$($Settings.ProjectName)/$repositoryName ($repositoryId)." -ForegroundColor Cyan
    return $definitions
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
