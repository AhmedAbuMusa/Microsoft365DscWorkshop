[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param (
    [Parameter()]
    [ValidateCount(1, 6)]
    [ValidateSet('build', 'export', 'deltaReport', 'push', 'reapply', 'test')]
    [string[]]$PipelineNames = @('build', 'export', 'deltaReport', 'push', 'reapply', 'test'),

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int]$TimeoutMinutes = 360,

    [Parameter()]
    [ValidateRange(1, 3600)]
    [int]$PollIntervalSeconds = 15,

    [Parameter()]
    [string]$PipelineBranch,

    [Parameter()]
    [string]$SourceTenant
)

. "$PSScriptRoot\..\InteractiveInput.ps1"
$pipelineNamesForConfirmation = $PipelineNames -join ', '
$queueAction = 'Queue independent pipelines in parallel, respecting dependencies, and wait for completion'
if ($WhatIfPreference)
{
    $previewBranch = if ($PipelineBranch) { "refs/heads/$PipelineBranch" } else { 'selection from configured Azure DevOps repository required' }
    $null = $PSCmdlet.ShouldProcess("M365DSC pipelines on '$previewBranch': $pipelineNamesForConfirmation", $queueAction)
    return
}

$requiredModulesPath = (Resolve-Path -Path $PSScriptRoot\..\..\output\RequiredModules -ErrorAction Stop).Path
if ($env:PSModulePath -notlike "*$requiredModulesPath*")
{
    $env:PSModulePath = $env:PSModulePath + [System.IO.Path]::PathSeparator + $requiredModulesPath
}

Import-Module -Name VSTeam -RequiredVersion '7.15.2' -ErrorAction Stop
Import-Module -Name $PSScriptRoot\AzHelpers.psm1 -Force -ErrorAction Stop
$datum = New-DatumStructure -DefinitionFile $PSScriptRoot\..\..\source\Datum.yml
$datum = Get-M365DscProjectSecrets -Datum $datum -CredentialType personal-access-token
$organizationName = $datum.Global.ProjectSettings.OrganizationName
$projectName = $datum.Global.ProjectSettings.ProjectName
$personalAccessToken = $datum.Global.ProjectSettings.PersonalAccessToken

if (-not $organizationName -or $organizationName -eq '<OrganizationName>' -or
    -not $projectName -or $projectName -eq '<ProjectName>' -or
    -not $personalAccessToken -or $personalAccessToken -eq '<PersonalAccessToken>')
{
    throw 'Configure the Azure DevOps organization and project in ProjectSettings.yml, then store a valid PAT in the operator KDBX database.'
}

Set-VSTeamAccount -Account "https://dev.azure.com/$organizationName/" -PersonalAccessToken $personalAccessToken -ErrorAction Stop

. "$PSScriptRoot\PipelineRuns.ps1"
$pipelines = @(Get-M365DscPipelineRunDefinition -Settings $datum.Global.ProjectSettings -PipelineNames $PipelineNames -ConfirmMissing)
$PipelineNames = @($PipelineNames | Where-Object { "M365DSC $_" -in $pipelines.name })
$pipelineNamesForConfirmation = $PipelineNames -join ', '
$PipelineBranch = Select-M365DscPipelineRunBranch -Settings $datum.Global.ProjectSettings `
    -RepositoryId $pipelines[0].repository.id -RequestedBranch $PipelineBranch
if ('deltaReport' -in $PipelineNames)
{
    $SourceTenant = Select-M365DscDeltaReportSourceTenant -Environments $datum.Global.Azure.Environments -RequestedTenant $SourceTenant
}
$branchRef = "refs/heads/$PipelineBranch"
if (-not $PSCmdlet.ShouldProcess("$organizationName/$projectName/$($datum.Global.ProjectSettings.RepositoryName) on '$branchRef': $pipelineNamesForConfirmation", $queueAction))
{
    return
}
Write-Host "Using selected pipeline branch '$branchRef'. Azure DevOps runs the branch's pushed version; uncommitted local changes are not included."
$projectPath = [System.Uri]::EscapeDataString($projectName)
$apiRoot = "https://dev.azure.com/$organizationName/$projectPath/_apis"
$pipelineRuns = [System.Collections.Generic.List[object]]::new()
$dependencies = @{
    deltaReport = @('export')
    reapply = @('push')
    test = @('push', 'reapply')
}

foreach ($pipelineName in $PipelineNames)
{
    $displayName = "M365DSC $pipelineName"
    $pipeline = $pipelines | Where-Object name -EQ $displayName

    $pipelineRuns.Add([ordered]@{
        Name       = $displayName
        PipelineId = $pipeline.id
        State      = 'not-queued'
        Result     = $null
        RunId      = $null
        RunUri     = $null
        Error      = $null
        MonitorFailures = 0
        MonitorError    = $null
        LastKnownState  = $null
        Progress        = $null
        ProgressError   = $null
        DependsOn  = @($dependencies[$pipelineName] | Where-Object { $_ -in $PipelineNames } |
            ForEach-Object { "M365DSC $_" })
    })
}

$runRequest = @{
    resources = @{
        repositories = @{
            self = @{
                refName = $branchRef
            }
        }
    }
} | ConvertTo-Json -Depth 10 -Compress

$deltaReportRunRequest = if ($SourceTenant)
{
    @{
        templateParameters = @{ sourceTenant = $SourceTenant }
        resources = @{ repositories = @{ self = @{ refName = $branchRef } } }
    } | ConvertTo-Json -Depth 10 -Compress
}

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
$terminalStates = 'completed', 'queue-unconfirmed', 'skipped', 'monitoring-unavailable', 'monitoring-timed-out'
foreach ($pipelineRun in $pipelineRuns | Where-Object { $_.DependsOn.Count -gt 0 })
{
    Write-Host "$($pipelineRun.Name) is pending; it requires success from: $($pipelineRun.DependsOn -join ', ')." -ForegroundColor Yellow
}

$totalRuns = $pipelineRuns.Count
$lastProgressSnapshot = $null
Write-Host 'Status colors: Yellow=running/uncertain, DarkYellow=pending/queued, Green=succeeded, Red=failed, Gray=canceled/skipped.' -ForegroundColor DarkGray
Write-Host 'Impact: TENANT WRITE can overwrite tenant values. Other workflows still modify worker files/modules and generate output.' -ForegroundColor Yellow
while (@($pipelineRuns | Where-Object { $_.State -notin $terminalStates }).Count -gt 0)
{
    foreach ($pipelineRun in $pipelineRuns | Where-Object { $_.State -ne 'not-queued' -and $_.State -notin $terminalStates })
    {
        if ((Get-Date) -ge $deadline)
        {
            $pipelineRun.LastKnownState = $pipelineRun.State
            $pipelineRun.State = 'monitoring-timed-out'
            $pipelineRun.Error = "Stopped polling after $TimeoutMinutes minutes. The last known Azure DevOps state was '$($pipelineRun.LastKnownState)'; the run may still be active."
            continue
        }

        try
        {
            $run = Invoke-VSTeamRequest -Url $pipelineRun.RunUri -Method Get -ErrorAction Stop
            $pipelineRun.State = $run.state
            $pipelineRun.Result = $run.result
            $pipelineRun.MonitorFailures = 0
            $pipelineRun.MonitorError = $null
            if ($run.state -ne 'completed')
            {
                $progress = Get-M365DscPipelineRunProgress -ApiRoot $apiRoot -RunId $pipelineRun.RunId `
                    -PreviousError $pipelineRun.ProgressError
                $pipelineRun.Progress = $progress.Summary
                $pipelineRun.ProgressError = $progress.Error
            }
        }
        catch
        {
            $pipelineRun.MonitorFailures++
            $pipelineRun.MonitorError = $_.Exception.Message
            $isTransientMonitorError = $_.Exception.ToString() -match '(?i)(?:\b408\b|\b429\b|\b5\d{2}\b|timed?\s*out|timeout|service unavailable|temporarily unavailable|too many requests|unable to connect|connection.*(?:reset|closed|refused|aborted)|(?:host|name) could not be resolved|no such host|name resolution|network is unreachable)'

            if ($isTransientMonitorError)
            {
                Write-Warning "Could not refresh $($pipelineRun.Name) status (poll retry $($pipelineRun.MonitorFailures)); keeping its last known state '$($pipelineRun.State)' and retrying after $PollIntervalSeconds second(s): $($pipelineRun.MonitorError)"
            }
            else
            {
                $pipelineRun.LastKnownState = $pipelineRun.State
                $pipelineRun.State = 'monitoring-unavailable'
                $pipelineRun.Error = "Could not retrieve the current Azure DevOps status. Last known state: '$($pipelineRun.LastKnownState)'. This does not mean the pipeline failed. $($pipelineRun.MonitorError)"
            }
        }
    }

    foreach ($pipelineRun in @($pipelineRuns | Where-Object { $_.State -eq 'not-queued' }))
    {
        $prerequisites = @($pipelineRuns | Where-Object { $_.Name -in $pipelineRun.DependsOn })
        $blockedBy = @($prerequisites | Where-Object {
            $_.State -in $terminalStates -and ($_.State -ne 'completed' -or $_.Result -ne 'succeeded')
        })
        if ($blockedBy.Count -gt 0)
        {
            $pipelineRun.State = 'skipped'
            $reasons = @($blockedBy | ForEach-Object { "$($_.Name) (state: $($_.State), result: $($_.Result))" })
            $pipelineRun.Error = "Not queued because prerequisites were not confirmed successful: $($reasons -join '; ')."
            continue
        }
        if (@($prerequisites | Where-Object { $_.State -ne 'completed' }).Count -gt 0)
        {
            continue
        }
        if ((Get-Date) -ge $deadline)
        {
            $pipelineRun.State = 'skipped'
            $pipelineRun.Error = 'Not queued because the orchestration deadline expired before prerequisites were confirmed successful.'
            continue
        }
        $runsUri = "https://dev.azure.com/$organizationName/$projectPath/_apis/pipelines/$($pipelineRun.PipelineId)/runs?api-version=7.1"
        try
        {
            $body = if ($pipelineRun.Name -eq 'M365DSC deltaReport' -and $deltaReportRunRequest) { $deltaReportRunRequest } else { $runRequest }
            $run = Invoke-VSTeamRequest -Url $runsUri -Method Post -ContentType 'application/json' -Body $body -ErrorAction Stop
            if (-not $run.id)
            {
                throw 'Azure DevOps did not return a run ID.'
            }
            $pipelineRun.RunId = $run.id
            $pipelineRun.State = $run.state
            $pipelineRun.Result = $run.result
            $pipelineRun.RunUri = "https://dev.azure.com/$organizationName/$projectPath/_apis/pipelines/$($pipelineRun.PipelineId)/runs/$($run.id)?api-version=7.1"
            Write-Host "Queued $($pipelineRun.Name) as run $($run.id)." -ForegroundColor Cyan
        }
        catch
        {
            $pipelineRun.State = 'queue-unconfirmed'
            $pipelineRun.Error = "Azure DevOps did not confirm whether a run was queued. Verify the pipeline run list before retrying. $($_.Exception.Message)"
        }
    }

    $completedRuns = @($pipelineRuns | Where-Object { $_.State -eq 'completed' }).Count
    $activeRuns = @($pipelineRuns | Where-Object { $_.State -notin $terminalStates })
    if ($activeRuns.Count -gt 0)
    {
        $progressLines = foreach ($pipelineRun in $pipelineRuns)
        {
            "$($pipelineRun.Name):$($pipelineRun.State):$($pipelineRun.Result):$($pipelineRun.LastKnownState):$($pipelineRun.MonitorFailures)`n$($pipelineRun.Progress)"
        }
        $progressSnapshot = "$completedRuns/$totalRuns`n" + ($progressLines -join "`n")

        if ($progressSnapshot -ne $lastProgressSnapshot)
        {
            Write-Host "`nPipelines [$completedRuns/$totalRuns completed]" -ForegroundColor Cyan
            foreach ($pipelineRun in $pipelineRuns)
            {
                Write-M365DscPipelineRunProgress -Run $pipelineRun -EnvironmentNames @($datum.Global.Azure.Environments.Keys)
            }
            $lastProgressSnapshot = $progressSnapshot
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }
}

$failedRuns = @($pipelineRuns | Where-Object {
    $_.State -ne 'completed' -or $_.Result -ne 'succeeded'
})
$nameWidth = ($pipelineRuns | ForEach-Object { $_.Name.Length } | Measure-Object -Maximum).Maximum
$rowFormat = '{0,-' + $nameWidth + '}  {1,-16} {2,-10} {3}'
Write-Host ''
Write-Host ($rowFormat -f 'Pipeline', 'Status', 'Run ID', 'Details') -ForegroundColor White
Write-Host ('-' * ($nameWidth + 46)) -ForegroundColor DarkGray
foreach ($pipelineRun in $pipelineRuns)
{
    if ($pipelineRun.State -eq 'completed' -and $pipelineRun.Result -eq 'succeeded')
    {
        $status = 'Succeeded'
        $details = $pipelineRun.Result
        $color = 'Green'
    }
    elseif ($pipelineRun.State -eq 'completed')
    {
        $status = if ($pipelineRun.Result -eq 'canceled') { 'Canceled' } elseif ($pipelineRun.Result -eq 'failed') { 'Failed' } else { 'Unconfirmed' }
        $details = $pipelineRun.Result
        $color = if ($pipelineRun.Result -eq 'canceled') { 'DarkGray' } elseif ($pipelineRun.Result -eq 'failed') { 'Red' } else { 'Yellow' }
    }
    else
    {
        $status = switch ($pipelineRun.State)
        {
            'queue-unconfirmed' { 'Queue unconfirmed' }
            'skipped' { 'Skipped' }
            'monitoring-unavailable' { 'Monitoring unavailable' }
            'monitoring-timed-out' { 'Monitoring timed out' }
            default { $pipelineRun.State }
        }
        $details = $pipelineRun.Error
        $color = if ($pipelineRun.State -eq 'skipped') { 'DarkGray' } else { 'Yellow' }
    }

    Write-Host ($rowFormat -f $pipelineRun.Name, $status, $pipelineRun.RunId, $details) -ForegroundColor $color
}

if ($failedRuns.Count -gt 0)
{
    throw "Could not confirm success for $($failedRuns.Count) of $totalRuns requested pipeline(s). See the summary above."
}

Write-Host "`nAll $totalRuns pipeline runs succeeded." -ForegroundColor Green
