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
            @{ Global = @{ ProjectSettings = $settings } }
        }
        Mock Get-M365DscProjectSecrets { $Datum }
        Mock Set-VSTeamAccount {}
        Mock Get-VSTeamGitRepository {
            @{ id = 'configured-repository-id'; name = 'configured-workload' }
        }
        Mock Write-Host {}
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
        & $scriptPath -PipelineNames export,deltaReport -PipelineBranch 'feature/workload' -Confirm:$false

        $queuedBodies.Count | Should -Be 2
        foreach ($body in $queuedBodies)
        {
            $body.resources.repositories.self.refName | Should -Be 'refs/heads/feature/workload'
        }
        Should -Invoke Read-Host -Times 0 -Exactly
        Should -Invoke Get-VSTeamGitRepository -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'configured-workload' -and $ProjectName -eq 'synthetic-project'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq 'Pipeline repository: synthetic-org/synthetic-project/configured-workload (configured-repository-id).'
        }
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
            @{ Global = @{ ProjectSettings = @{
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
        & $scriptPath -PipelineNames test,reapply,push,deltaReport,export,build -PipelineBranch feature/workload -PollIntervalSeconds 1 -Confirm:$false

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
        & $scriptPath -PipelineNames $Pipeline -PipelineBranch feature/workload -PollIntervalSeconds 1 -Confirm:$false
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
