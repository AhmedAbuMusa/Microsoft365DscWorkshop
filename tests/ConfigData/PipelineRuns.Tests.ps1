BeforeAll {
    $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
    $fixtureRoot = Join-Path $TestDrive 'development'
    $fixtureAzure = Join-Path $fixtureRoot 'lab\Azure'
    $null = New-Item -ItemType Directory -Path $fixtureAzure, "$fixtureRoot\output\RequiredModules" -Force
    Copy-Item "$repositoryRoot\lab\InteractiveInput.ps1" "$fixtureRoot\lab"
    foreach ($name in '41 Run Pipelines In Parallel.ps1', '41 Run Pipelines Sequentially.ps1', 'PipelineRuns.ps1')
    {
        Copy-Item (Join-Path "$repositoryRoot\lab\Azure" $name) $fixtureAzure
    }
    function New-DatumStructure { param($DefinitionFile) }
    function Get-M365DscProjectSecrets { param($Datum, $CredentialType) }
    function Set-VSTeamAccount { param($Account, $PersonalAccessToken) }
    function Get-VSTeamGitRepository { param($Name, $ProjectName) }
    function Invoke-VSTeamRequest { param($Url, $Method, $ContentType, $Body) }
}

Describe '<Runner> pipeline branch selection' -ForEach @(
    @{ Runner = '41 Run Pipelines In Parallel.ps1' }
    @{ Runner = '41 Run Pipelines Sequentially.ps1' }
) {
    BeforeEach {
        $scriptPath = Join-Path $fixtureAzure $Runner
        $queuedBodies = [Collections.Generic.List[object]]::new()
        $settings = @{
            OrganizationName = 'synthetic-org'
            ProjectName = 'synthetic-project'
            RepositoryName = 'configured-workload'
            LocalPath = (Join-Path $TestDrive 'separate workload checkout')
            PersonalAccessToken = 'synthetic-pat'
        }
        $definitionRepositories = @{
            1 = @{ id = 'configured-repository-id'; type = 'TfsGit' }
            2 = @{ id = 'configured-repository-id'; type = 'TfsGit' }
        }
        Mock Import-Module {}
        Mock New-DatumStructure {
            @{ Global = @{
                ProjectSettings = $settings
                Azure = @{ Environments = @{ Dev = @{ AzTenantName = 'dev.example.test' }; Test = @{}; Prod = @{} } }
            } }
        }
        Mock Get-M365DscProjectSecrets { $Datum }
        Mock Set-VSTeamAccount {}
        Mock Get-VSTeamGitRepository {
            @{ id = 'configured-repository-id'; name = 'configured-workload' }
        }
        Mock Write-Host {}
        Mock Write-Warning {}
        Mock Start-Sleep {}
        Mock Read-Host { throw "Unexpected prompt: $Prompt" }
        Mock Invoke-VSTeamRequest {
            if ($Method -eq 'Post')
            {
                $queuedBodies.Add(($Body | ConvertFrom-Json))
                return @{ id = 100 + $queuedBodies.Count; state = 'completed'; result = 'succeeded' }
            }
            if ($Url -match '/_apis/pipelines\?api-version=')
            {
                return @{ value = @(
                    @{ id = 1; name = 'M365DSC export' }
                    @{ id = 2; name = 'M365DSC deltaReport' }
                ) }
            }
            if ($Url -match '/_apis/build/definitions/(\d+)\?api-version=')
            {
                $id = [int]$Matches[1]
                $name = if ($id -eq 1) { 'M365DSC export' } else { 'M365DSC deltaReport' }
                return @{ id = $id; name = $name; process = @{ type = 2 }; repository = $definitionRepositories[$id] }
            }
            if ($Url -match '/_apis/git/repositories/configured-repository-id/stats/branches\?api-version=')
            {
                return @{ value = @(
                    @{ name = 'main' }
                    @{ name = 'feature/workload' }
                    @{ name = 'ahmed/deltareport-2x' }
                ) }
            }
            return @{ state = 'completed'; result = 'succeeded' }
        }
    }

    It 'Uses an explicit branch for every request, including the deferred delta report' {
        & $scriptPath -PipelineNames export,deltaReport -PipelineBranch 'feature/workload' -SourceTenant 'dev.example.test' -Confirm:$false

        $queuedBodies.Count | Should -Be 2
        foreach ($body in $queuedBodies)
        {
            $body.resources.repositories.self.refName | Should -Be 'refs/heads/feature/workload'
        }
        $queuedBodies[0].templateParameters | Should -BeNullOrEmpty
        $queuedBodies[1].templateParameters.sourceTenant | Should -Be 'dev.example.test'
        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Get-VSTeamGitRepository -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'configured-workload' -and $ProjectName -eq 'synthetic-project'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq 'Pipeline repository: synthetic-org/synthetic-project/configured-workload (configured-repository-id).'
        }
    }

    It 'Queues only the approved available pipelines when a selected definition is missing' {
        Mock Invoke-VSTeamRequest {
            @{ value = @(@{ id = 1; name = 'M365DSC export' }) }
        } -ParameterFilter { $Url -match '/_apis/pipelines\?api-version=' }
        Mock Read-Host { 'RUN' } -ParameterFilter { $Prompt -like 'Type RUN to continue without*' }

        & $scriptPath -PipelineNames export,deltaReport -PipelineBranch 'feature/workload' -Confirm:$false

        $queuedBodies.Count | Should -Be 1
        $queuedBodies[0].resources.repositories.self.refName | Should -Be 'refs/heads/feature/workload'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*deltaReport*' }
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Type RUN to continue without*' }
    }

    It 'Runs the five available default pipelines after approval when deltaReport is missing' {
        $available = @('build', 'export', 'push', 'reapply', 'test')
        Mock Invoke-VSTeamRequest {
            @{ value = @(for ($i = 0; $i -lt $available.Count; $i++) {
                @{ id = $i + 1; name = "M365DSC $($available[$i])" }
            }) }
        } -ParameterFilter { $Url -match '/_apis/pipelines\?api-version=' }
        Mock Invoke-VSTeamRequest {
            $id = [int]([regex]::Match($Url, '/definitions/(\d+)').Groups[1].Value)
            @{ id = $id; name = "M365DSC $($available[$id - 1])"; process = @{ type = 2 }
                repository = @{ id = 'configured-repository-id'; type = 'TfsGit' } }
        } -ParameterFilter { $Url -match '/_apis/build/definitions/\d+\?api-version=' }
        Mock Read-Host { 'RUN' } -ParameterFilter { $Prompt -like 'Type RUN to continue without*' }

        & $scriptPath -PipelineBranch 'feature/workload' -PollIntervalSeconds 1 -Confirm:$false

        $queuedBodies.Count | Should -Be 5
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq 'Available selected pipelines: build, export, push, reapply, test.'
        }
    }

    It 'Does not queue available pipelines when the reduced selection is declined' {
        Mock Invoke-VSTeamRequest {
            @{ value = @(@{ id = 1; name = 'M365DSC export' }) }
        } -ParameterFilter { $Url -match '/_apis/pipelines\?api-version=' }
        Mock Read-Host { '' } -ParameterFilter { $Prompt -like 'Type RUN to continue without*' }

        { & $scriptPath -PipelineNames export,deltaReport -PipelineBranch 'feature/workload' -Confirm:$false } |
            Should -Throw '*Input cancelled*'
        $queuedBodies.Count | Should -Be 0
    }

    It 'Does not offer to run a pipeline when its selected prerequisite is missing' {
        Mock Invoke-VSTeamRequest {
            @{ value = @(@{ id = 2; name = 'M365DSC deltaReport' }) }
        } -ParameterFilter { $Url -match '/_apis/pipelines\?api-version=' }

        { & $scriptPath -PipelineNames export,deltaReport -PipelineBranch 'feature/workload' -Confirm:$false } |
            Should -Throw "*selected prerequisite pipeline definition(s) are missing: export*"
        $queuedBodies.Count | Should -Be 0
        Should -Invoke Read-Host -Times 0
    }

    It 'Fails without a confirmation when every selected definition is missing' {
        Mock Invoke-VSTeamRequest { @{ value = @() } } -ParameterFilter { $Url -match '/_apis/pipelines\?api-version=' }

        { & $scriptPath -PipelineNames export -PipelineBranch 'feature/workload' -Confirm:$false } |
            Should -Throw '*None of the selected pipeline definitions exist*'
        $queuedBodies.Count | Should -Be 0
        Should -Invoke Read-Host -Times 0
    }

    It 'Rejects a pipeline pointing at the development or another repository before queueing any runs' -ForEach @(
        @{ MismatchedPipeline = 1 }
        @{ MismatchedPipeline = 2 }
    ) {
        $definitionRepositories[$MismatchedPipeline].id = 'development-repository-id'

        { & $scriptPath -PipelineNames export,deltaReport -PipelineBranch feature/workload -Confirm:$false } |
            Should -Throw "*not a YAML pipeline bound to configured Azure DevOps repository 'configured-workload'*"

        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Rejects a missing configured repository rather than falling back to the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) repository' {
        Mock Get-VSTeamGitRepository { @() }

        { & $scriptPath -PipelineNames export -PipelineBranch feature/workload -Confirm:$false } |
            Should -Throw "*Expected exactly one Azure DevOps repository named 'configured-workload'*"

        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly
    }

    It 'Requires RepositoryName in project settings without inferring the current checkout' {
        $settings.Remove('RepositoryName')

        { & $scriptPath -PipelineNames export -PipelineBranch feature/workload -Confirm:$false } |
            Should -Throw '*Configure RepositoryName in development ProjectSettings.yml*'

        Should -Invoke Get-VSTeamGitRepository -Times 0 -Exactly
        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly
    }

    It 'Lists hosted branches and queues the selection <Selection> as <ExpectedBranch>' -ForEach @(
        @{ Selection = '1'; ExpectedBranch = 'ahmed/deltareport-2x' }
        @{ Selection = '2'; ExpectedBranch = 'feature/workload' }
        @{ Selection = 'main'; ExpectedBranch = 'main' }
    ) {
        Mock Read-Host { $Selection } -ParameterFilter { $Prompt -like 'Select pipeline branch*' }

        & $scriptPath -PipelineNames export -Confirm:$false

        $queuedBodies.Count | Should -Be 1
        $queuedBodies[0].resources.repositories.self.refName | Should -Be "refs/heads/$ExpectedBranch"
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Select pipeline branch*' }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq '[1] ahmed/deltareport-2x' }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq '[2] feature/workload' }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq '[3] main' }
        Should -Invoke Invoke-VSTeamRequest -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Get' -and $Url -eq 'https://dev.azure.com/synthetic-org/synthetic-project/_apis/git/repositories/configured-repository-id/stats/branches?api-version=7.1'
        }
    }

    It 'Retries invalid numbers, wrong-case names, and empty input without choosing a default' {
        $answers = [Collections.Generic.Queue[string]]::new()
        foreach ($answer in '99', 'Main', '', '2') { $answers.Enqueue($answer) }
        Mock Read-Host { $answers.Dequeue() } -ParameterFilter { $Prompt -like 'Select pipeline branch*' }
        Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        Mock Write-Warning {}

        & $scriptPath -PipelineNames export -Confirm:$false

        $queuedBodies.Count | Should -Be 1
        $queuedBodies[0].resources.repositories.self.refName | Should -Be 'refs/heads/feature/workload'
        Should -Invoke Read-Host -Times 3 -Exactly -ParameterFilter { $Prompt -like 'Input retry:*' }
    }

    It 'Cancels before queueing when branch selection is cancelled' {
        Mock Read-Host { 'q' } -ParameterFilter { $Prompt -like 'Select pipeline branch*' }

        { & $scriptPath -PipelineNames export -Confirm:$false } | Should -Throw '*Input cancelled*'

        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Rejects an explicit branch that is not available in the configured hosted repository' {
        { & $scriptPath -PipelineNames export -PipelineBranch 'development-only-branch' -Confirm:$false } |
            Should -Throw "*Requested Azure DevOps branch 'development-only-branch' is not available*"

        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Stops without queueing when the hosted repository has no branches' {
        Mock Invoke-VSTeamRequest { @{ value = @() } } -ParameterFilter { $Url -like '*/stats/branches?*' }

        { & $scriptPath -PipelineNames export -Confirm:$false } | Should -Throw '*does not advertise any branches*'

        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Surfaces branch discovery errors without queueing or guessing a branch' {
        Mock Invoke-VSTeamRequest { throw 'Synthetic branch discovery failure' } -ParameterFilter { $Url -like '*/stats/branches?*' }

        { & $scriptPath -PipelineNames export -Confirm:$false } | Should -Throw '*Synthetic branch discovery failure*'

        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Does not authenticate or queue runs during WhatIf with branch <Branch>' -ForEach @(
        @{ Branch = 'feature/workload' }
        @{ Branch = '' }
    ) {
        & $scriptPath -PipelineNames export -PipelineBranch $Branch -WhatIf

        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Set-VSTeamAccount -Times 0 -Exactly
        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly
    }

    It 'Shows changing stages and tasks without repeating unchanged progress' {
        $runPolls = @{ Count = 0 }
        Mock Invoke-VSTeamRequest { @{ id = 101; state = 'inProgress' } } -ParameterFilter {
            $Method -eq 'Post'
        }
        Mock Invoke-VSTeamRequest {
            $runPolls.Count++
            if ($runPolls.Count -ge 4) { return @{ state = 'completed'; result = 'succeeded' } }
            @{ state = 'inProgress' }
        } -ParameterFilter { $Method -eq 'Get' -and $Url -match '/pipelines/1/runs/101\?' }
        Mock Invoke-VSTeamRequest {
            $taskName = if ($runPolls.Count -le 2) { 'Initialize modules' } else { 'Compile configuration' }
            @{ records = @(
                @{ id = 'previous'; type = 'Stage'; name = 'Previous stage'; state = 'completed' }
                @{ id = 'stage'; type = 'Stage'; name = 'Build Test'; state = 'inProgress' }
                @{ id = 'phase'; parentId = 'stage'; type = 'Phase'; name = 'Phase'; state = 'inProgress' }
                @{ id = 'job'; parentId = 'phase'; type = 'Job'; name = 'Test job'; state = 'inProgress'; workerName = 'Test-agent' }
                @{ id = 'task'; parentId = 'job'; type = 'Task'; name = $taskName; state = 'inProgress' }
            ) }
        } -ParameterFilter { $Url -match '/build/builds/101/timeline\?' }

        & $scriptPath -PipelineNames export -PipelineBranch feature/workload -PollIntervalSeconds 1 -Confirm:$false

        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -like '*Build Test > Test job > Initialize modules [agent: Test-agent]*'.Replace('[','`[').Replace(']','`]')
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -like '*Build Test > Test job > Compile configuration*'
        }
        Should -Invoke Write-Host -Times 2 -Exactly -ParameterFilter {
            [string]$Object -like '*stages finished: 1/2*'
        }
        Should -Invoke Invoke-VSTeamRequest -Times 3 -Exactly -ParameterFilter {
            $Method -eq 'Get' -and $Url -eq 'https://dev.azure.com/synthetic-org/synthetic-project/_apis/build/builds/101/timeline?api-version=7.1'
        }
        Should -Invoke Invoke-VSTeamRequest -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Warns once for repeated timeline errors while still confirming run success' {
        $runPolls = @{ Count = 0 }
        Mock Invoke-VSTeamRequest { @{ id = 101; state = 'inProgress' } } -ParameterFilter {
            $Method -eq 'Post'
        }
        Mock Invoke-VSTeamRequest {
            $runPolls.Count++
            if ($runPolls.Count -ge 3) { return @{ state = 'completed'; result = 'succeeded' } }
            @{ state = 'inProgress' }
        } -ParameterFilter { $Method -eq 'Get' -and $Url -match '/pipelines/1/runs/101\?' }
        Mock Invoke-VSTeamRequest { throw 'HTTP 403: synthetic timeline access denied.' } -ParameterFilter {
            $Url -match '/build/builds/101/timeline\?'
        }

        & $scriptPath -PipelineNames export -PipelineBranch feature/workload -PollIntervalSeconds 1 -Confirm:$false

        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter {
            $Message -like '*Could not retrieve stage/task details for run 101*'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -like '*timeline unavailable (run status still monitored)*'
        }
        Should -Invoke Invoke-VSTeamRequest -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' }
    }
}

Describe 'Pipeline timeline progress' {
    BeforeAll {
        . (Join-Path $fixtureAzure 'PipelineRuns.ps1')
    }

    It 'Shows all concurrent environment tasks without duplicating their parent stages' {
        Mock Invoke-VSTeamRequest {
            @{ records = @(
                @{ id = 'done'; type = 'Stage'; name = 'Done'; state = 'completed' }
                foreach ($environment in 'Dev', 'Test')
                {
                    @{ id = "$environment-stage"; type = 'Stage'; name = "Initialize $environment"; state = 'inProgress' }
                    @{ id = "$environment-phase"; parentId = "$environment-stage"; type = 'Phase'; state = 'inProgress' }
                    @{ id = "$environment-job"; parentId = "$environment-phase"; type = 'Job'; name = "$environment job"; state = 'inProgress'; workerName = "$environment-agent" }
                    @{ id = "$environment-task"; parentId = "$environment-job"; type = 'Task'; name = 'Copy modules'; state = 'inProgress' }
                }
            ) }
        }

        $progress = Get-M365DscPipelineRunProgress -ApiRoot 'https://dev.azure.com/org/project/_apis' -RunId 464

        $progress.Error | Should -BeNullOrEmpty
        ($progress.Summary -split "`n").Count | Should -Be 3
        $progress.Summary | Should -Match 'stages finished: 1/3'
        $progress.Summary | Should -Match 'Initialize Dev > Dev job > Copy modules \[agent: Dev-agent\]'
        $progress.Summary | Should -Match 'Initialize Test > Test job > Copy modules \[agent: Test-agent\]'
    }

    It 'Explicitly reports waiting when no timeline records are available yet' {
        Mock Invoke-VSTeamRequest { @{ records = @() } }

        $progress = Get-M365DscPipelineRunProgress -ApiRoot 'https://dev.azure.com/org/project/_apis' -RunId 464

        $progress.Summary | Should -Be 'waiting for stage/job/agent details'
        $progress.Error | Should -BeNullOrEmpty
    }
}

Describe 'Pipeline progress display' {
    BeforeAll {
        . (Join-Path $fixtureAzure 'PipelineRuns.ps1')
    }
    BeforeEach {
        Mock Write-Host {}
    }

    It 'Separates workflow identity from tenant-write and output-overwrite impact' {
        foreach ($name in 'build', 'export', 'deltaReport', 'push', 'reapply', 'test')
        {
            Write-M365DscPipelineRunProgress -Run @{ Name = "M365DSC $name"; State = 'inProgress' }
        }
        Should -Invoke Write-Host -Times 2 -Exactly -ParameterFilter {
            [string]$Object -like '*TENANT WRITE*' -and $ForegroundColor -eq 'Red'
        }
        Should -Invoke Write-Host -Times 3 -Exactly -ParameterFilter {
            [string]$Object -like '*may overwrite*output*' -or [string]$Object -like '*may overwrite reports*'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -eq '  build ' -and $ForegroundColor -eq 'Blue' -and $NoNewline
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -eq '  export ' -and $ForegroundColor -eq 'Cyan' -and $NoNewline
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -like '*TENANT READ-ONLY; checks existing desired state*' -and $ForegroundColor -ne 'Red'
        }
    }

    It 'Distinguishes <Status> without claiming monitoring uncertainty is pipeline failure' -ForEach @(
        @{ State = 'inProgress'; Result = $null; Status = 'running'; Color = 'Yellow' }
        @{ State = 'notStarted'; Result = $null; Status = 'queued'; Color = 'DarkYellow' }
        @{ State = 'completed'; Result = 'succeeded'; Status = 'succeeded'; Color = 'Green' }
        @{ State = 'completed'; Result = 'failed'; Status = 'failed'; Color = 'Red' }
        @{ State = 'completed'; Result = 'canceled'; Status = 'canceled'; Color = 'DarkGray' }
        @{ State = 'completed'; Result = $null; Status = 'completed (unconfirmed result: )'; Color = 'Yellow' }
        @{ State = 'monitoring-unavailable'; Result = $null; Status = 'monitoring unavailable (last known: inProgress)'; Color = 'Yellow' }
    ) {
        Write-M365DscPipelineRunProgress -Run @{
            Name = 'M365DSC export'; State = $State; Result = $Result; LastKnownState = 'inProgress'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -eq "[$Status]" -and $ForegroundColor -eq $Color
        }
    }

    It 'Keeps environment colors stable across workflows and input ordering, including custom names' {
        $progress = "stages finished: 0/3`nBuild of environment Prod East > Copy modules`nBuild of environment Dev+ > Copy modules`nBuild of environment Unknown > Copy modules"
        Write-M365DscPipelineRunProgress -Run @{
            Name = 'M365DSC build'; State = 'inProgress'; Progress = $progress
        } -EnvironmentNames 'Prod East','Dev+','East'
        Write-M365DscPipelineRunProgress -Run @{
            Name = 'M365DSC export'; State = 'inProgress'; Progress = $progress
        } -EnvironmentNames 'East','Dev+','Prod East'
        Should -Invoke Write-Host -Times 2 -Exactly -ParameterFilter {
            [string]$Object -eq '    [env: Dev+] Build of environment Dev+ > Copy modules' -and $ForegroundColor -eq 'Cyan'
        }
        Should -Invoke Write-Host -Times 2 -Exactly -ParameterFilter {
            [string]$Object -eq '    [env: Prod East] Build of environment Prod East > Copy modules' -and $ForegroundColor -eq 'Blue'
        }
        Should -Invoke Write-Host -Times 2 -Exactly -ParameterFilter {
            [string]$Object -like '*[[]env: unspecified[]]*Unknown*' -and $ForegroundColor -eq 'White'
        }
    }

    It 'Shows prerequisite waits and explicitly warns that retrying status may be stale' {
        Write-M365DscPipelineRunProgress -Run @{
            Name = 'M365DSC test'; State = 'not-queued'; DependsOn = @('M365DSC push','M365DSC reapply')
        }
        Write-M365DscPipelineRunProgress -Run @{
            Name = 'M365DSC export'; State = 'inProgress'; RunId = 101; MonitorFailures = 2
            Progress = 'timeline unavailable (run status still monitored)'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -eq '    waiting for success: push, reapply' -and $ForegroundColor -eq 'DarkYellow'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -eq '[running (poll retry 2; status may be stale)]' -and $ForegroundColor -eq 'Yellow'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -like '*timeline unavailable*' -and $ForegroundColor -eq 'Yellow'
        }
    }
}

Describe 'Parallel pipeline dependency scheduling' {
    BeforeEach {
        $scriptPath = Join-Path $fixtureAzure '41 Run Pipelines In Parallel.ps1'
        $events = [Collections.Generic.List[string]]::new()
        $queued = [Collections.Generic.List[int]]::new()
        $polls = @{}
        $names = @('build', 'export', 'deltaReport', 'push', 'reapply', 'test')
        $failureMode = ''
        $failedId = 4
        Mock Import-Module {}
        Mock New-DatumStructure {
            @{ Global = @{ Azure = @{ Environments = @{ Dev = @{ AzTenantName = 'dev.example.test' } } }; ProjectSettings = @{
                OrganizationName = 'synthetic-org'; ProjectName = 'synthetic-project'
                RepositoryName = 'configured-workload'; PersonalAccessToken = 'synthetic-pat'
            } } }
        }
        Mock Get-M365DscProjectSecrets { $Datum }
        Mock Set-VSTeamAccount {}
        Mock Get-VSTeamGitRepository { @{ id = 'configured-repository-id'; name = 'configured-workload' } }
        Mock Write-Host {}
        Mock Write-Warning {}
        Mock Start-Sleep {}
        Mock Read-Host { throw "Unexpected prompt: $Prompt" }
        Mock Invoke-VSTeamRequest {
            if ($Url -match '/build/builds/\d+/timeline\?')
            {
                return @{ records = @() }
            }
            if ($Url -match '/_apis/pipelines\?api-version=')
            {
                return @{ value = @(for ($index = 0; $index -lt $names.Count; $index++) {
                    @{ id = $index + 1; name = "M365DSC $($names[$index])" }
                }) }
            }
            if ($Url -match '/_apis/build/definitions/(\d+)\?api-version=')
            {
                $id = [int]$Matches[1]
                return @{
                    id = $id; name = "M365DSC $($names[$id - 1])"; process = @{ type = 2 }
                    repository = @{ id = 'configured-repository-id'; type = 'TfsGit' }
                }
            }
            if ($Url -match '/stats/branches\?api-version=')
            {
                return @{ value = @(@{ name = 'feature/workload' }) }
            }
            if ($Url -match '/_apis/pipelines/(\d+)/runs')
            {
                $id = [int]$Matches[1]
                if ($Method -eq 'Post')
                {
                    $events.Add("queue:$id")
                    $queued.Add($id)
                    if ($id -eq $failedId -and $failureMode -eq 'queue-unconfirmed')
                    {
                        throw 'Synthetic queue response lost.'
                    }
                    return @{ id = 100 + $id; state = 'inProgress' }
                }
                $polls[$id] = 1 + [int]$polls[$id]
                if ($id -eq $failedId -and $failureMode -eq 'monitoring-unavailable')
                {
                    throw 'HTTP 401: synthetic monitoring authorization failure.'
                }
                if ($id -eq $failedId -and $failureMode -eq 'transient' -and $polls[$id] -eq 1)
                {
                    $events.Add("transient:$id")
                    throw 'HTTP 503: synthetic transient failure.'
                }
                if ($polls[$id] -eq 1) { return @{ state = 'inProgress' } }
                $result = if ($id -eq $failedId -and $failureMode -in 'failed', 'canceled') { $failureMode } else { 'succeeded' }
                $events.Add("${result}:$id")
                return @{ state = 'completed'; result = $result }
            }
            throw "Unexpected API request: $Method $Url"
        }
    }

    It 'Waits for writer success in reverse input order while retaining independent parallel queues' {
        & $scriptPath -PipelineNames test,reapply,push,deltaReport,export,build -PipelineBranch feature/workload -SourceTenant 'dev.example.test' -PollIntervalSeconds 1 -Confirm:$false

        $events.IndexOf('queue:5') | Should -BeGreaterThan $events.IndexOf('succeeded:4')
        $events.IndexOf('queue:6') | Should -BeGreaterThan $events.IndexOf('succeeded:5')
        $events.IndexOf('queue:3') | Should -BeGreaterThan $events.IndexOf('succeeded:2')
        $events.IndexOf('queue:1') | Should -BeLessThan $events.IndexOf('succeeded:4')
        $events.IndexOf('queue:2') | Should -BeLessThan $events.IndexOf('succeeded:4')
        @($queued | Sort-Object) | Should -Be @(1,2,3,4,5,6)
    }

    It 'Enforces selected pair <Selection> without requiring an unselected predecessor' -ForEach @(
        @{ Selection = @('test','push'); Before = 4; After = 6 }
        @{ Selection = @('test','reapply'); Before = 5; After = 6 }
        @{ Selection = @('reapply','push'); Before = 4; After = 5 }
    ) {
        & $scriptPath -PipelineNames $Selection -PipelineBranch feature/workload -PollIntervalSeconds 1 -Confirm:$false

        @($queued) | Should -Be @($Before,$After)
        $events.IndexOf("queue:$After") | Should -BeGreaterThan $events.IndexOf("succeeded:$Before")
    }

    It 'Leaves standalone <Pipeline> available for an already provisioned environment' -ForEach @(
        @{ Pipeline = 'reapply'; Id = 5 }
        @{ Pipeline = 'test'; Id = 6 }
        @{ Pipeline = 'deltaReport'; Id = 3 }
    ) {
        & $scriptPath -PipelineNames $Pipeline -PipelineBranch feature/workload -SourceTenant 'dev.example.test' -PollIntervalSeconds 1 -Confirm:$false
        @($queued) | Should -Be @($Id)
    }

    It 'Does not queue dependent writers or validation after push becomes <Mode>' -ForEach @(
        @{ Mode = 'failed' }
        @{ Mode = 'canceled' }
        @{ Mode = 'queue-unconfirmed' }
        @{ Mode = 'monitoring-unavailable' }
        @{ Mode = 'monitoring-timed-out' }
    ) {
        $failureMode = $Mode
        if ($Mode -eq 'monitoring-timed-out')
        {
            $clock = [datetime]'2026-12-02T18:00:00Z'
            Mock Get-Date { if ($queued.Count) { $clock.AddHours(1) } else { $clock } }
        }
        { & $scriptPath -PipelineNames test,reapply,push -PipelineBranch feature/workload -PollIntervalSeconds 1 -TimeoutMinutes 1 -Confirm:$false } |
            Should -Throw '*Could not confirm success*'

        @($queued) | Should -Be @(4)
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -match 'M365DSC test\s+Skipped'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            [string]$Object -match 'M365DSC reapply\s+Skipped'
        }
    }

    It 'Skips test when reapply fails after a successful push' {
        $failedId = 5
        $failureMode = 'failed'
        { & $scriptPath -PipelineNames test,reapply,push -PipelineBranch feature/workload -PollIntervalSeconds 1 -Confirm:$false } |
            Should -Throw '*Could not confirm success*'
        @($queued) | Should -Be @(4,5)
        $events | Should -Contain 'succeeded:4'
    }

    It 'Keeps dependents pending across transient monitoring failures without retrying the queue' {
        $failureMode = 'transient'
        & $scriptPath -PipelineNames test,reapply,push -PipelineBranch feature/workload -PollIntervalSeconds 1 -Confirm:$false

        @($queued) | Should -Be @(4,5,6)
        $events.IndexOf('queue:5') | Should -BeGreaterThan $events.IndexOf('succeeded:4')
        $events.IndexOf('succeeded:4') | Should -BeGreaterThan $events.IndexOf('transient:4')
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*keeping its last known state*' }
    }
}
