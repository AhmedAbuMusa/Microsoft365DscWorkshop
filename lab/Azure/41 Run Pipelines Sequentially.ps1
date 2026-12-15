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
$pipelineNamesForConfirmation = $PipelineNames -join ' -> '
$queueAction = 'Queue each pipeline in order and wait for success'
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
$pipelineNamesForConfirmation = $PipelineNames -join ' -> '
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
Write-Host 'Status colors: Yellow=running/uncertain, DarkYellow=pending/queued, Green=succeeded, Red=failed, Gray=canceled/skipped.' -ForegroundColor DarkGray
Write-Host 'Impact: TENANT WRITE can overwrite tenant values. Other workflows still modify worker files/modules and generate output.' -ForegroundColor Yellow

foreach ($pipelineName in $PipelineNames)
{
    $displayName = "M365DSC $pipelineName"
    $pipeline = $pipelines | Where-Object name -EQ $displayName

    Write-Host "Queueing '$displayName' and waiting for it to complete."
    $pipelineId = $pipeline.id
    $runsUri = "https://dev.azure.com/$organizationName/$projectPath/_apis/pipelines/$pipelineId/runs?api-version=7.1"
    $runRequest = @{
        resources = @{
            repositories = @{
                self = @{
                    refName = $branchRef
                }
            }
        }
    }
    if ($pipelineName -eq 'deltaReport' -and $SourceTenant)
    {
        $runRequest.templateParameters = @{ sourceTenant = $SourceTenant }
    }
    $runRequest = $runRequest | ConvertTo-Json -Depth 10 -Compress
    $run = Invoke-VSTeamRequest -Url $runsUri -Method Post -ContentType 'application/json' -Body $runRequest -ErrorAction Stop
    if (-not $run.id)
    {
        throw "Azure DevOps did not return a run ID for '$displayName'."
    }

    Write-Host "Queued '$displayName' as run $($run.id) (state: $($run.state))."
    $runId = $run.id
    $runUri = "$apiRoot/pipelines/$pipelineId/runs/${runId}?api-version=7.1"
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $lastProgressSnapshot = $null
    $progressError = $null

    do
    {
        if ((Get-Date) -ge $deadline)
        {
            throw "Timed out after $TimeoutMinutes minutes waiting for '$displayName' run $runId. The run may still be active in Azure DevOps."
        }

        Start-Sleep -Seconds $PollIntervalSeconds
        $run = Invoke-VSTeamRequest -Url $runUri -Method Get -ErrorAction Stop
        $progress = $null
        $progressSnapshot = "'$displayName' run ${runId}: $($run.state) $($run.result)"
        if ($run.state -ne 'completed')
        {
            $progress = Get-M365DscPipelineRunProgress -ApiRoot $apiRoot -RunId $runId -PreviousError $progressError
            $progressError = $progress.Error
            $progressSnapshot += "`n  $($progress.Summary)"
        }
        if ($progressSnapshot -ne $lastProgressSnapshot)
        {
            Write-M365DscPipelineRunProgress -Run @{
                Name = $displayName; State = $run.state; Result = $run.result
                RunId = $runId; Progress = $progress.Summary
            } -EnvironmentNames @($datum.Global.Azure.Environments.Keys)
            $lastProgressSnapshot = $progressSnapshot
        }
    }
    until ($run.state -eq 'completed')

    if ($run.result -ne 'succeeded')
    {
        throw "'$displayName' run $runId completed with result '$($run.result)'. Stopping the sequence."
    }

    Write-Host "'$displayName' succeeded." -ForegroundColor Green
}

Write-Host 'All requested pipelines completed successfully.' -ForegroundColor Green
