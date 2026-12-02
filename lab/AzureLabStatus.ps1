function Get-M365DscBootstrapStageMap
{
    [ordered]@{
        'bootstrap-project-settings' = @('credentials', 'kdbx-credentials')
        'import-repository' = @('import')
        'verify-import' = @()
        'prepare-machine' = @('prep')
        'restore-target-dependencies' = @()
        'initialize-target-build' = @()
        'register-applications' = @('apps')
        'test-connections' = @('connections')
        'configure-devops' = @('devops', 'yaml')
        'create-vms' = @('create')
        'configure-agents' = @('agents')
    }
}

function Read-M365DscBootstrapStatusCheckpoint
{
    param([Parameter(Mandatory)][string]$Path)

    $checkpoint = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($checkpoint -isnot [System.Collections.IDictionary] -or
        [string]$checkpoint.SchemaVersion -notin '1', '2', '3', '4' -or
        [string]::IsNullOrWhiteSpace([string]$checkpoint.Fingerprint) -or
        -not $checkpoint.Contains('CompletedStages') -or
        $checkpoint.CompletedStages -isnot [array])
    {
        throw "Unsupported or invalid bootstrap checkpoint: '$Path'."
    }
    $stages = Get-M365DscBootstrapStageMap
    if (@($checkpoint.CompletedStages | Where-Object { $_ -notin $stages.Keys }).Count -or
        ($checkpoint['CurrentStage'] -and $checkpoint['CurrentStage'] -notin $stages.Keys))
    {
        throw "The bootstrap checkpoint contains an unknown stage: '$Path'."
    }
    if ($checkpoint['StageStates'])
    {
        if ($checkpoint.StageStates -isnot [System.Collections.IDictionary])
        {
            throw "Invalid stage outcomes in bootstrap checkpoint: '$Path'."
        }
        foreach ($name in $checkpoint.StageStates.Keys)
        {
            if ($name -notin $stages.Keys -or
                $checkpoint.StageStates[$name].Status -notin 'Running', 'Completed', 'Failed', 'Cancelled')
            {
                throw "Invalid stage outcome in bootstrap checkpoint: '$Path'."
            }
        }
    }
    if ($checkpoint['StatusContext'] -and
        ($checkpoint.StatusContext -isnot [System.Collections.IDictionary] -or
            -not $checkpoint.StatusContext.RepositoryRoot -or
            -not $checkpoint.StatusContext.ProjectSettingsHash -or
            -not $checkpoint.StatusContext.AzureHash -or
            ($checkpoint.StatusContext['SecretBackend'] -and
                $checkpoint.StatusContext.SecretBackend -notin 'KeyVault', 'Kdbx')))
    {
        throw "Invalid status context in bootstrap checkpoint: '$Path'."
    }
    if ($checkpoint.SchemaVersion -ne 4)
    {
        # Mirror bootstrap's migration without modifying the saved checkpoint.
        $checkpoint.CompletedStages = @($checkpoint.CompletedStages | Where-Object {
                $_ -notin 'prepare-machine', 'verify-import', 'restore-target-dependencies',
                    'initialize-target-build', 'configure-devops'
            })
    }
    $checkpoint
}

function Get-M365DscBootstrapRecordedStageStatus
{
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Checkpoint,
        [Parameter(Mandatory)][string]$Name
    )

    if ($Name -in $Checkpoint.CompletedStages) { return 'Complete' }
    $outcome = if ($Checkpoint['StageStates']) { $Checkpoint.StageStates[$Name] }
    if ($outcome -and $outcome.Status -in 'Failed', 'Cancelled') { return $outcome.Status }
    if ($outcome -and $outcome.Status -eq 'Running')
    {
        $processId = 0
        $started = [datetime]::MinValue
        if (-not [int]::TryParse([string]$outcome.ProcessId, [ref]$processId) -or $processId -le 0)
        {
            return 'Unknown'
        }
        if ($outcome.ProcessStartTimeUtc -is [datetime])
        {
            $started = $outcome.ProcessStartTimeUtc
        }
        elseif (-not [datetime]::TryParse([string]$outcome.ProcessStartTimeUtc,
                [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$started))
        {
            return 'Unknown'
        }
        $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
        if (-not $process) { return 'Interrupted' }
        try
        {
            if ($process.StartTime.ToUniversalTime().Ticks -eq $started.ToUniversalTime().Ticks) { return 'Running' }
        }
        catch [System.ComponentModel.Win32Exception], [System.InvalidOperationException]
        {
            Write-Warning "Cannot verify the process for bootstrap stage '$Name': $($_.Exception.Message)"
            return 'Unknown'
        }
        return 'Interrupted'
    }
    if ($Name -eq $Checkpoint['CurrentStage']) { return 'Unknown' }
    return 'Pending'
}

function Get-M365DscAzureLabStatus
{
    [CmdletBinding()]
    param(
        [string]$CheckpointPath,
        [switch]$SelectCheckpoint,
        [string]$RepositoryRoot = (Split-Path $PSScriptRoot -Parent),
        [string]$CheckpointDirectory = (Join-Path $env:LOCALAPPDATA 'Microsoft365DscWorkshop\AzureLabBootstrap')
    )

    $root = [IO.Path]::GetFullPath($RepositoryRoot).TrimEnd('\')
    $context = Get-M365DscBootstrapCheckpointContext -RepositoryRoot $root
    $checkpoint = $null
    $binding = $null
    $selectedPath = $CheckpointPath
    $uncertain = $false
    $explicitPath = -not [string]::IsNullOrWhiteSpace($CheckpointPath)
    $evidence = 'No current deployment checkpoint. No completion is recorded for this checkout.'
    if (-not $explicitPath)
    {
        try
        {
            $binding = Get-M365DscBootstrapCheckpointBinding -RepositoryRoot $root -CheckpointDirectory $CheckpointDirectory
        }
        catch
        {
            Write-Warning "Cannot read the current deployment binding: $($_.Exception.Message)"
            $uncertain = $true
            $evidence = 'The current deployment binding is invalid. Review the warning; historical checkpoints will not be substituted.'
        }
        if ($binding)
        {
            $selectedPath = $binding.CheckpointPath
        }
        elseif (-not $uncertain -and (Test-Path -LiteralPath $CheckpointDirectory -PathType Container))
        {
            $legacyFiles = @(Get-ChildItem -LiteralPath $CheckpointDirectory -Filter '*.json' -File -ErrorAction Stop |
                    Where-Object BaseName -Match '^[a-fA-F0-9]{64}$' | Sort-Object LastWriteTime -Descending)
            if ($legacyFiles.Count)
            {
                $uncertain = $true
                $evidence = 'Legacy progress has not been adopted for this checkout. Bootstrap automatically migrates its exact matching checkpoint, or status can adopt a known checkpoint once.'
                if ($SelectCheckpoint)
                {
                    $candidates = @(
                        foreach ($file in $legacyFiles)
                        {
                            try
                            {
                                $saved = Read-M365DscBootstrapStatusCheckpoint -Path $file.FullName
                                $savedContext = $saved['StatusContext']
                                if (-not $savedContext -or ($context -and
                                        ([string]$savedContext.RepositoryRoot).TrimEnd('\') -ieq $root -and
                                        $savedContext.ProjectSettingsHash -eq $context.ProjectSettingsHash -and
                                        $savedContext.AzureHash -eq $context.AzureHash))
                                {
                                    [pscustomobject]@{
                                        File = $file
                                        CompletedCount = @($saved.CompletedStages).Count
                                        CurrentStage = $saved['CurrentStage']
                                    }
                                }
                            }
                            catch
                            {
                                Write-Warning "Cannot read bootstrap status checkpoint '$($file.FullName)': $($_.Exception.Message)"
                            }
                        }
                    )
                    if ($candidates.Count)
                    {
                        Write-Host 'One-time legacy adoption: choose only progress known to belong to this deployment. The choice is saved locally; bootstrap verifies its exact identity before resuming.' -ForegroundColor Yellow
                        for ($index = 0; $index -lt $candidates.Count; $index++)
                        {
                            $candidate = $candidates[$index]
                            $current = if ($candidate.CurrentStage) { $candidate.CurrentStage } else { 'none' }
                            Write-Host ('[{0}] Saved {1:u}; {2}/11 phases complete; last in-progress phase: {3}' -f
                                ($index + 1), $candidate.File.LastWriteTime, $candidate.CompletedCount, $current)
                        }
                        $answer = Read-M365DscValidatedInput -Prompt 'Adopt legacy progress' `
                            -Rules "Choose 1-$($candidates.Count) to remember this checkout's current progress, or 0 to leave it unchanged. No cloud changes or checkpoint deletion." -Validate {
                                param($Value)
                                $number = 0
                                if (-not [int]::TryParse($Value, [ref]$number) -or $number -lt 0 -or $number -gt $candidates.Count)
                                {
                                    'Choose a displayed checkpoint number or 0.'
                                }
                            }
                        if ([int]$answer -gt 0)
                        {
                            $chosen = $candidates[[int]$answer - 1].File
                            Set-M365DscBootstrapLegacyBinding -RepositoryRoot $root -CheckpointDirectory $CheckpointDirectory -LegacyFingerprint $chosen.BaseName
                            $binding = Get-M365DscBootstrapCheckpointBinding -RepositoryRoot $root -CheckpointDirectory $CheckpointDirectory
                            $selectedPath = $binding.CheckpointPath
                            $uncertain = $false
                        }
                    }
                }
            }
        }
    }
    if ($selectedPath)
    {
        try
        {
            $saved = Read-M365DscBootstrapStatusCheckpoint -Path $selectedPath
            if ($binding -and $binding.Kind -eq 'Active' -and $saved['DeploymentId'] -ne $binding.Data.DeploymentId)
            {
                throw 'The current checkpoint does not belong to the bound deployment.'
            }
            if ($binding -and -not $binding.ContextMatches)
            {
                $uncertain = $true
                $evidence = 'Public configuration changed. Run bootstrap to reconcile affected phases in the current deployment; no historical checkpoint selection is needed.'
            }
            elseif ($saved['StatusContext'] -and (-not $context -or
                    ([string]$saved.StatusContext.RepositoryRoot).TrimEnd('\') -ine $root -or
                    $saved.StatusContext.ProjectSettingsHash -ne $context.ProjectSettingsHash -or
                    $saved.StatusContext.AzureHash -ne $context.AzureHash))
            {
                $uncertain = $true
                $evidence = 'The checkpoint does not match this checkout and public configuration. Run bootstrap to reconcile the current deployment.'
            }
            else
            {
                $checkpoint = $saved
                $selectedPath = [IO.Path]::GetFullPath($selectedPath)
                $evidence = if ($binding -and $binding.Kind -eq 'Active') { 'Current deployment checkpoint selected automatically; historical checkpoints are not considered.' }
                    elseif ($binding) { 'Remembered legacy progress; deployment/backend identity cannot be verified until bootstrap confirms the exact identity.' }
                    elseif ($saved['StatusContext']) { 'Explicit configuration-matched checkpoint inspection.' }
                    else { 'Explicit legacy checkpoint inspection; deployment/backend identity cannot be verified.' }
            }
        }
        catch
        {
            if ($explicitPath) { throw }
            Write-Warning "Cannot read bootstrap status checkpoint '$selectedPath': $($_.Exception.Message)"
            $uncertain = $true
            $evidence = 'The current checkpoint is missing or invalid. Review the warning; no older checkpoint is substituted.'
        }
    }

    $stageMap = Get-M365DscBootstrapStageMap
    $stageStatuses = @{}
    foreach ($name in $stageMap.Keys)
    {
        $stageStatuses[$name] = if ($checkpoint) { Get-M365DscBootstrapRecordedStageStatus -Checkpoint $checkpoint -Name $name }
            else { 'Pending' }
    }
    $backend = if ($checkpoint -and $checkpoint['StatusContext']) { $checkpoint.StatusContext['SecretBackend'] }
    $statuses = @{}
    foreach ($operation in Get-M365DscAzureLabOperation)
    {
        $stage = @($stageMap.Keys | Where-Object { $operation.Id -in $stageMap[$_] }) | Select-Object -First 1
        $status = 'Ready'
        $reason = 'Recorded prerequisites are complete. Runtime conditions in the dependency notes still apply.'
        $missing = @($operation.DependsOn | Where-Object { $statuses[$_] -ne 'Complete' })
        if ($operation.DependsOnAny.Count -and
            -not @($operation.DependsOnAny | Where-Object { $statuses[$_] -eq 'Complete' }).Count -and
            -not ($stageStatuses['bootstrap-project-settings'] -eq 'Complete' -and
                'credentials' -in $operation.DependsOnAny -and 'kdbx-credentials' -in $operation.DependsOnAny))
        {
            $missing += '(' + ($operation.DependsOnAny -join ' OR ') + ')'
        }
        if ($operation.Id -eq 'status')
        {
            $reason = 'Read-only local checkpoint report; no authentication, module restore, or cloud changes.'
        }
        elseif ($uncertain)
        {
            $status = 'Unknown'
            $reason = $evidence
        }
        elseif (($operation.Id -eq 'credentials' -and $backend -eq 'Kdbx') -or
            ($operation.Id -eq 'kdbx-credentials' -and $backend -eq 'KeyVault'))
        {
            $status = 'Not applicable'
            $reason = "The checkpoint uses the $backend backend."
        }
        elseif ($operation.Id -eq 'bootstrap')
        {
            $pending = @($stageMap.Keys | Where-Object { $stageStatuses[$_] -ne 'Complete' })
            $status = if (-not $pending.Count) { 'Complete' }
                elseif ($stageStatuses.Values -contains 'Running') { 'Running' }
                elseif ($stageStatuses.Values -contains 'Failed') { 'Failed' }
                elseif ($stageStatuses.Values -contains 'Cancelled') { 'Cancelled' }
                elseif ($stageStatuses.Values -contains 'Interrupted') { 'Interrupted' }
                elseif ($stageStatuses.Values -contains 'Unknown') { 'Unknown' }
                else { 'Ready' }
            $reason = '{0}/{1} bootstrap phases recorded complete (including import verification, dependency/configuration synchronization and build initialization).' -f ($stageMap.Count - $pending.Count), $stageMap.Count
            if ($pending.Count)
            {
                $reason += " Remaining: $($pending -join ', '). Bootstrap orchestrates its own dependencies."
            }
        }
        elseif ($stage -and $stageStatuses[$stage] -notin 'Pending')
        {
            $status = $stageStatuses[$stage]
            $reason = "Recorded bootstrap phase: $stage."
            if ($stage -eq 'bootstrap-project-settings' -and -not $backend)
            {
                $status = 'Unknown'
                $reason += ' Checkpoint does not identify which credential backend was used.'
            }
            elseif ($stage -eq 'configure-devops')
            {
                $reason += ' Composite phase includes DevOps setup, pipeline credential delivery and YAML previews.'
            }
            if ($status -eq 'Unknown')
            {
                $reason += ' An in-progress marker alone does not prove a failure or a running process.'
            }
        }
        elseif ($missing.Count)
        {
            $status = 'Blocked'
            $reason = "Missing recorded prerequisites: $($missing -join ', ')."
        }
        elseif (-not $stage)
        {
            $reason += ' Repeatable operation; completion is not tracked by bootstrap.'
        }
        else
        {
            $reason += " No completion recorded for bootstrap phase: $stage."
        }
        $statuses[$operation.Id] = $status
        [pscustomobject]@{
            Id = $operation.Id
            Status = $status
            Reason = $reason
            MissingDependencies = $missing
            CheckpointPath = $selectedPath
            Evidence = $evidence
        }
    }
}

function Get-M365DscAzureLabStatusColor
{
    param([Parameter(Mandatory)][string]$Status)

    switch ($Status)
    {
        Complete { 'Green' }
        Ready { 'Cyan' }
        Blocked { 'Yellow' }
        Failed { 'Red' }
        Running { 'Magenta' }
        { $_ -in 'Cancelled', 'Interrupted' } { 'Yellow' }
        default { 'DarkGray' }
    }
}

function Show-M365DscAzureLabStatus
{
    [CmdletBinding()]
    param([switch]$SelectCheckpoint)

    $statuses = @(Get-M365DscAzureLabStatus -SelectCheckpoint:$SelectCheckpoint)
    Write-Host "`nBootstrap checkpoint status (not a live readiness check)" -ForegroundColor Cyan
    Write-Host $statuses[0].Evidence
    if ($statuses[0].CheckpointPath) { Write-Host "Checkpoint: $($statuses[0].CheckpointPath)" }
    foreach ($status in $statuses)
    {
        Write-Host ("[{0}] {1}: {2}" -f $status.Status, $status.Id, $status.Reason) -ForegroundColor (Get-M365DscAzureLabStatusColor -Status $status.Status)
    }
    Write-Host 'Complete means recorded completion, not current resource health. Ready means recorded dependencies only; authentication, elevation and runtime conditions are not checked.' -ForegroundColor Yellow
}
