BeforeAll {
    $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
    $originalLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $TestDrive 'local-app-data'
    $menuRowPattern = '^\s{2}\[\s*\d+\]\s+\S+\s+\['
    $fixtureRoot = Join-Path $TestDrive "operator's menu"
    $fixtureLab = Join-Path $fixtureRoot 'lab'
    $null = New-Item -ItemType Directory -Path "$fixtureLab\Azure", "$fixtureLab\Secrets\Kdbx", "$fixtureRoot\output\RequiredModules" -Force
    Copy-Item "$repositoryRoot\lab\AzureLabManagement.psm1", "$repositoryRoot\lab\InteractiveInput.ps1", "$repositoryRoot\lab\AzureLabStatus.ps1", "$repositoryRoot\lab\BootstrapCheckpointStore.ps1" -Destination $fixtureLab
    . "$repositoryRoot\lab\BootstrapCheckpointStore.ps1"
    @'
[CmdletBinding()]
param([string]$ScriptPath, [hashtable]$Arguments, [string]$WorkingDirectory, [string]$RequiredModulesPath)
if (Test-Path -LiteralPath "$PSScriptRoot\fail")
{
    throw 'Synthetic child failure'
}
$PSBoundParameters | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$PSScriptRoot\invocation.json"
'@ | Set-Content -LiteralPath "$fixtureLab\Invoke Isolated Script.ps1"
    Import-Module "$fixtureLab\AzureLabManagement.psm1" -Force
    foreach ($operation in Get-M365DscAzureLabOperation)
    {
        Set-Content -LiteralPath (Join-Path $fixtureRoot $operation.Script) -Value '# Inert operation fixture'
    }
    $bootstrapStages = @(
        'bootstrap-project-settings', 'import-repository', 'verify-import', 'prepare-machine',
        'restore-target-dependencies', 'initialize-target-build', 'register-applications',
        'test-connections', 'configure-devops', 'create-vms', 'configure-agents'
    )
    function New-StatusCheckpoint
    {
        param(
            [string[]]$CompletedStages = @(),
            [hashtable]$StageStates = @{},
            [string]$CurrentStage,
            [string]$Backend = 'Kdbx',
            [int]$SchemaVersion = 4,
            [switch]$Legacy,
            [switch]$Unbound,
            [string]$FileName = (('a' * 64) + '.json')
        )
        $checkpoint = @{
            SchemaVersion = $SchemaVersion
            Fingerprint = [IO.Path]::GetFileNameWithoutExtension($FileName)
            CompletedStages = @($CompletedStages)
            CurrentStage = $CurrentStage
            StageStates = $StageStates
        }
        if (-not $Legacy)
        {
            $checkpoint.StatusContext = @{
                RepositoryRoot = $fixtureRoot
                ProjectSettingsHash = (Get-FileHash -LiteralPath "$fixtureRoot\source\Global\ProjectSettings.yml").Hash
                AzureHash = (Get-FileHash -LiteralPath "$fixtureRoot\source\Global\Azure.yml").Hash
                SecretBackend = $Backend
            }
        }
        $path = Join-Path $checkpointDirectory $FileName
        if (-not $Legacy -and -not $Unbound)
        {
            $checkpoint.DeploymentId = [IO.Path]::GetFileNameWithoutExtension($FileName)
            $path = Join-Path $checkpointDirectory "deployments\$($checkpoint.DeploymentId)\current.json"
            $null = New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force
        }
        $checkpoint | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
        if (-not $Legacy -and -not $Unbound)
        {
            Set-M365DscBootstrapCheckpointBinding -RepositoryRoot $fixtureRoot -CheckpointDirectory $checkpointDirectory `
                -DeploymentId $checkpoint.DeploymentId -Context $checkpoint.StatusContext
        }
        $path
    }
}

AfterAll {
    Remove-Module AzureLabManagement -ErrorAction SilentlyContinue
    $env:LOCALAPPDATA = $originalLocalAppData
}

Describe 'Azure lab operation catalog' {
    It 'Covers every numbered Azure operation, KDBX initialization, and the full bootstrap, excluding helper libraries' {
        $operations = @(Get-M365DscAzureLabOperation)
        $expected = @(
            'lab\Start Azure Lab.ps1'
            'lab\Get Azure Lab Status.ps1'
            'lab\Secrets\Kdbx\Show Operator Secrets.ps1'
            Get-ChildItem "$repositoryRoot\lab\Azure" -Filter '*.ps1' |
                Where-Object { $_.Name -Match '^\d+ ' -and $_.Name -notin '46 Create Delta Report Reference Scenario.ps1', '47 Rename Delta Report Reference Group.ps1' } |
                ForEach-Object { "lab\Azure\$($_.Name)" }
        )
        @($operations.Script | Sort-Object) | Should -Be @($expected | Sort-Object)
        @($operations.Id | Select-Object -Unique).Count | Should -Be $operations.Count
        foreach ($operation in $operations)
        {
            $operation.Description | Should -Not -BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $repositoryRoot $operation.Script) | Should -BeTrue
        }
    }

    It 'Rejects an unlisted operation rather than executing an arbitrary path' {
        { Invoke-M365DscAzureLabOperation -Id '..\other.ps1' } | Should -Throw '*Unknown Azure lab operation*'
    }

    It 'Rejects the removed worker-security operation' {
        { Invoke-M365DscAzureLabOperation -Id worker-security } | Should -Throw '*Unknown Azure lab operation*'
    }

    It 'Keeps private development management independent of worker creation and environment selection' {
        $operation = Get-M365DscAzureLabOperation | Where-Object Id -EQ 'development-vm'
        $operation.Script | Should -Be 'lab\Azure\32 Manage Development VM.ps1'
        $operation.DependsOn | Should -Not -Contain apps
        $operation.DependsOn | Should -Not -Contain create
        Mock Read-Host { throw 'The worker environment prompt must not be used.' } -ModuleName AzureLabManagement
        InModuleScope AzureLabManagement {
            $operation = Get-M365DscAzureLabOperation | Where-Object Id -EQ 'development-vm'
            (Read-M365DscAzureLabArgument -Operation $operation).Count | Should -Be 0
        }
    }

    It 'Places local disclosure beside KDBX setup without requiring provisioning checkpoints' {
        $operations = @(Get-M365DscAzureLabOperation)
        $index = [array]::IndexOf($operations.Id, 'show-secrets')
        $operations[$index - 1].Id | Should -Be 'kdbx-credentials'
        $operations[$index].MenuGroup | Should -Be 'Provisioning and validation'
        $operations[$index].DependsOn | Should -BeNullOrEmpty
        $operations[$index].Impact | Should -Match 'plaintext secrets'
    }

    It 'Lists every direct prerequisite before its consumer, including backend alternatives' {
        $seen = @()
        foreach ($operation in Get-M365DscAzureLabOperation)
        {
            foreach ($dependency in @($operation.DependsOn) + @($operation.DependsOnAny))
            {
                $seen | Should -Contain $dependency -Because "$($operation.Id) needs $dependency listed first"
            }
            $seen += $operation.Id
        }
    }

    It 'Requires KDBX credentials and places previews before changes and shutdown last' {
        $operations = @(Get-M365DscAzureLabOperation)
        ($operations | Where-Object Id -EQ import).DependsOnAny | Should -BeNullOrEmpty
        ($operations | Where-Object Id -EQ import).DependsOn | Should -Contain 'kdbx-credentials'
        ($operations | Where-Object Id -EQ import).DependsOn | Should -Not -Contain credentials
        ($operations | Where-Object Id -EQ inventory).Impact | Should -Be ''
        ($operations | Where-Object Id -EQ inventory).Description | Should -Match 'no changes are made'
        ($operations | Where-Object Id -EQ rotate-credentials).DependsOn | Should -Contain apps
        ($operations | Where-Object Id -EQ rotate-credentials).Impact | Should -Match 'not updated automatically'
        [array]::IndexOf($operations.Id, 'preview-drift') | Should -BeLessThan ([array]::IndexOf($operations.Id, 'drift'))
        [array]::IndexOf($operations.Id, 'preview-drift') | Should -BeLessThan ([array]::IndexOf($operations.Id, 'drift-remaining'))
        $operations[-4].Id | Should -Be stop
        $operations[-3].Id | Should -Be remove
        $operations[-2].Id | Should -Be remove-apps
        $operations[-1].Id | Should -Be remove-unbound-apps
    }

    It 'Forwards the selected environments to app setup with credential rotation enabled' {
        $rotationRoot = Join-Path $TestDrive 'rotation-wrapper'
        $null = New-Item -ItemType Directory -Path $rotationRoot -Force
        Copy-Item (Join-Path $repositoryRoot 'lab\Azure\12 Rotate App Credentials.ps1') -Destination $rotationRoot
        @'
[CmdletBinding()]
param([string[]]$EnvironmentName, [switch]$RotateCredentials)
$PSBoundParameters | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'captured-arguments.json')
'@ | Set-Content -LiteralPath (Join-Path $rotationRoot '10 Setup App Registrations.ps1')
        $environments = @('Test', 'Dev')
        & (Join-Path $rotationRoot '12 Rotate App Credentials.ps1') -EnvironmentName $environments
        $captured = Get-Content -LiteralPath (Join-Path $rotationRoot 'captured-arguments.json') -Raw | ConvertFrom-Json
        $captured.RotateCredentials | Should -BeTrue
        $captured.EnvironmentName | Should -Be @('Test', 'Dev')
    }

}

Describe 'Azure lab menu and dispatch' {
    BeforeEach {
        $answers = [Collections.Generic.Queue[string]]::new()
        Mock Read-Host -ModuleName AzureLabManagement {
            if ($answers.Count -eq 0) { throw "Unexpected prompt: $Prompt" }
            $answers.Dequeue()
        }

        Mock Write-Host -ModuleName AzureLabManagement {}
        Mock Write-Warning -ModuleName AzureLabManagement {}
        Mock Write-Error -ModuleName AzureLabManagement {}
        Remove-Item -LiteralPath "$fixtureLab\invocation.json", "$fixtureLab\fail" -ErrorAction SilentlyContinue
    }

    It 'Dispatches local secret viewing to the isolated terminal without forwarding secrets or selecting records in the menu' {
        $answers.Enqueue('RUN')
        Invoke-M365DscAzureLabOperation -Id show-secrets
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json -AsHashtable
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Secrets\Kdbx\Show Operator Secrets.ps1')
        $invocation.Arguments.Count | Should -Be 0
        $invocation.WorkingDirectory | Should -Be $fixtureRoot
        $invocation.RequiredModulesPath | Should -Be (Join-Path $fixtureRoot 'output\RequiredModules')
        $answers.Count | Should -Be 0
    }

    It 'Dispatches the live resource inventory to its read-only script with selected environments' {
        foreach ($answer in 'Test,Dev') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id inventory
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\99 Audit Pipeline Resources.ps1')
        $invocation.Arguments.EnvironmentName | Should -Be @('Test', 'Dev')
        $answers.Count | Should -Be 0
    }

    It 'Requires the explicit rotation confirmation before dispatching selected environments' {
        foreach ($answer in 'Test', '') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id rotate-credentials
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse

        foreach ($answer in 'Test,Dev', 'ROTATE APP CREDENTIALS') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id rotate-credentials
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\12 Rotate App Credentials.ps1')
        $invocation.Arguments.EnvironmentName | Should -Be @('Test', 'Dev')
        $answers.Count | Should -Be 0
    }

    It 'Keeps the overview within 50 lines and 80 columns while showing every operation and status' {
        $messages = [Collections.Generic.List[string]]::new()
        Mock Write-Host -ModuleName AzureLabManagement { $messages.Add([string]$Object) }
        $answers.Enqueue('0')
        Start-M365DscAzureLabMenu

        $lines = @($messages | Where-Object { $_ -match $menuRowPattern })
        $operations = @(Get-M365DscAzureLabOperation)
        $lines.Count | Should -Be $operations.Count
        for ($index = 0; $index -lt $operations.Count; $index++)
        {
            $operation = $operations[$index]
            $lines[$index] | Should -Match "^\s+\[\s*$($index + 1)\]\s+$([regex]::Escape($operation.Id))\s+\["
            $lines[$index] | Should -Match '\[(Complete|Ready|Blocked|Failed|Unknown|Running|Interrupted|Cancelled|Not applicable)\]'
            $lines[$index].EndsWith($operation.MenuLabel) | Should -BeTrue
        }
        $physicalLines = @($messages | ForEach-Object { $_ -split "`r?`n" })
        $physicalLines.Count | Should -BeLessOrEqual 50
        ($physicalLines | Measure-Object -Property Length -Maximum).Maximum | Should -BeLessOrEqual 80
        ($messages -join "`n") | Should -Not -Match 'Depends on:|Follow-up:|\.ps1'
        foreach ($group in ($operations.MenuGroup | Select-Object -Unique))
        {
            $headingIndex = $messages.IndexOf("  $group")
            $headingIndex | Should -BeGreaterThan 0
            $messages[$headingIndex - 1] | Should -Be ''
        }
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    Describe 'Checkpoint-based Azure lab status' {
            BeforeEach {
                $env:LOCALAPPDATA = Join-Path $TestDrive ([guid]::NewGuid().ToString())
                $checkpointDirectory = Join-Path $env:LOCALAPPDATA 'Microsoft365DscWorkshop\AzureLabBootstrap'
                $null = New-Item -ItemType Directory -Path $checkpointDirectory, "$fixtureRoot\source\Global" -Force
                Set-Content -LiteralPath "$fixtureRoot\source\Global\ProjectSettings.yml" -Value 'ProjectName: Example'
                Set-Content -LiteralPath "$fixtureRoot\source\Global\Azure.yml" -Value 'Environments: {}'
                $answers = [Collections.Generic.Queue[string]]::new()
                Mock Read-Host -ModuleName AzureLabManagement {
                    if ($answers.Count -eq 0) { throw "Unexpected prompt: $Prompt" }
                    $answers.Dequeue()
                }
                Mock Write-Host -ModuleName AzureLabManagement {}
                Mock Write-Warning -ModuleName AzureLabManagement {}
                Remove-Item -LiteralPath "$fixtureLab\invocation.json", "$fixtureLab\fail" -ErrorAction SilentlyContinue
            }

            It 'Shows initial entry points as ready and names missing prerequisites without a checkpoint' {
                $statuses = @(Get-M365DscAzureLabStatus)
                ($statuses | Where-Object Id -EQ bootstrap).Status | Should -Be Ready
                ($statuses | Where-Object Id -EQ prep).Status | Should -Be Ready
                ($statuses | Where-Object Id -EQ kdbx-credentials).Status | Should -Be Blocked
                ($statuses | Where-Object Id -EQ apps).MissingDependencies | Should -Contain prep
                ($statuses | Where-Object Id -EQ apps).MissingDependencies | Should -Contain 'kdbx-credentials'
                ($statuses | Where-Object Id -EQ status).Status | Should -Be Ready
                @($statuses | Where-Object Status -EQ Complete).Count | Should -Be 0
                Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 0
            }

            It 'Uses recorded completions and the selected backend when calculating readiness' {
                $path = New-StatusCheckpoint -CompletedStages $bootstrapStages[0..5]
                $statuses = @(Get-M365DscAzureLabStatus)
                ($statuses | Where-Object Id -EQ prep).Status | Should -Be Complete -Because $statuses[0].Reason
                $statuses.Id | Should -Not -Contain 'credentials'
                ($statuses | Where-Object Id -EQ kdbx-credentials).Status | Should -Be Complete
                ($statuses | Where-Object Id -EQ apps).Status | Should -Be Ready
                ($statuses | Where-Object Id -EQ connections).Status | Should -Be Blocked
                ($statuses | Where-Object Id -EQ connections).MissingDependencies | Should -Be @('apps')
                ($statuses | Where-Object Id -EQ bootstrap).Status | Should -Be Ready
                $statuses[0].CheckpointPath | Should -Be $path
            }

            It 'Recognizes KDBX completion without offering a vault credential operation' {
                $null = New-StatusCheckpoint -CompletedStages $bootstrapStages
                $statuses = @(Get-M365DscAzureLabStatus)
                $statuses.Id | Should -Not -Contain 'credentials'
                ($statuses | Where-Object Id -EQ kdbx-credentials).Status | Should -Be Complete
                ($statuses | Where-Object Id -EQ bootstrap).Status | Should -Be Complete
                ($statuses | Where-Object Id -EQ parallel).Status | Should -Be Ready
                ($statuses | Where-Object Id -EQ stop).Status | Should -Be Ready
                ($statuses | Where-Object Id -EQ parallel).Reason | Should -Match 'completion is not tracked'
            }

            It 'Does not report bootstrap complete when internal setup phases are missing' {
                $null = New-StatusCheckpoint -CompletedStages @($bootstrapStages | Where-Object {
                        $_ -notin 'verify-import', 'restore-target-dependencies', 'initialize-target-build'
                    })
                $bootstrap = Get-M365DscAzureLabStatus | Where-Object Id -EQ bootstrap
                $bootstrap.Status | Should -Be Ready
                $bootstrap.Reason | Should -Match 'Remaining: verify-import, restore-target-dependencies, initialize-target-build'
            }

            It 'Reports explicit <Outcome> without confusing cancellation with failure' -ForEach @(
                @{ Outcome = 'Failed' }, @{ Outcome = 'Cancelled' }
            ) {
                $null = New-StatusCheckpoint -CompletedStages $bootstrapStages[0..5] -CurrentStage register-applications -StageStates @{
                    'register-applications' = @{ Status = $Outcome }
                }
                $statuses = @(Get-M365DscAzureLabStatus)
                ($statuses | Where-Object Id -EQ apps).Status | Should -Be $Outcome
                ($statuses | Where-Object Id -EQ bootstrap).Status | Should -Be $Outcome
                ($statuses | Where-Object Id -EQ connections).Status | Should -Be Blocked
            }

            It 'Does not invent a failure or a running process from an older current-stage marker' {
                $null = New-StatusCheckpoint -CompletedStages $bootstrapStages[0..5] -CurrentStage register-applications
                $statuses = @(Get-M365DscAzureLabStatus)
                ($statuses | Where-Object Id -EQ apps).Status | Should -Be Unknown
                ($statuses | Where-Object Id -EQ bootstrap).Status | Should -Be Unknown
                @($statuses | Where-Object Status -EQ Failed).Count | Should -Be 0
            }

            It 'Verifies process start time as well as PID for a <ProcessState> stage' -ForEach @(
                @{ ProcessState = 'Running' }
                @{ ProcessState = 'ReusedPid' }
                @{ ProcessState = 'Exited' }
            ) {
                $started = (Get-Process -Id $PID).StartTime.ToUniversalTime()
                $processId = $PID
                if ($ProcessState -eq 'ReusedPid') { $started = $started.AddMinutes(-1) }
                if ($ProcessState -eq 'Exited') { $processId = [int]::MaxValue }
                $null = New-StatusCheckpoint -CurrentStage register-applications -StageStates @{
                    'register-applications' = @{
                        Status = 'Running'; ProcessId = $processId; ProcessStartTimeUtc = $started.ToString('o')
                    }
                }
                $expected = if ($ProcessState -eq 'Running') { 'Running' } else { 'Interrupted' }
                (Get-M365DscAzureLabStatus | Where-Object Id -EQ apps).Status | Should -Be $expected
            }

            It 'Treats DevOps and YAML as the same composite checkpoint, not independent successes' {
                $null = New-StatusCheckpoint -CompletedStages $bootstrapStages[0..7] -CurrentStage configure-devops -StageStates @{
                    'configure-devops' = @{ Status = 'Failed' }
                }
                $statuses = @(Get-M365DscAzureLabStatus)
                foreach ($id in 'devops', 'yaml')
                {
                    ($statuses | Where-Object Id -EQ $id).Status | Should -Be Failed
                    ($statuses | Where-Object Id -EQ $id).Reason | Should -Match 'Composite phase'
                }
            }

            It 'Does not resurrect a completed outcome after its completion marker was invalidated' {
                $null = New-StatusCheckpoint -CompletedStages $bootstrapStages[0..5] -StageStates @{
                    'register-applications' = @{ Status = 'Completed' }
                }
                (Get-M365DscAzureLabStatus | Where-Object Id -EQ apps).Status | Should -Be Ready
            }

            It 'Adopts legacy progress once, persists the choice across sessions and detects changed configuration' {
                $path = New-StatusCheckpoint -Legacy -CompletedStages $bootstrapStages[0..5]
                (Get-M365DscAzureLabStatus | Where-Object Id -EQ prep).Status | Should -Be Unknown
                $answers.Enqueue('1')
                $selected = @(Get-M365DscAzureLabStatus -SelectCheckpoint)
                ($selected | Where-Object Id -EQ prep).Status | Should -Be Complete
                ($selected | Where-Object Id -EQ apps).Status | Should -Be Blocked
                ($selected | Where-Object Id -EQ kdbx-credentials).Status | Should -Be Unknown
                $selected[0].Evidence | Should -Match 'deployment/backend identity cannot be verified'
                $modulePath = "$fixtureLab\AzureLabManagement.psm1".Replace("'", "''")
                $command = "Import-Module '$modulePath'; (Get-M365DscAzureLabStatus | Where-Object Id -EQ prep).Status"
                $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
                $persisted = & (Get-Command pwsh).Source -NoLogo -NoProfile -NonInteractive -EncodedCommand $encoded
                $LASTEXITCODE | Should -Be 0
                $persisted | Should -Be Complete
                (Get-M365DscAzureLabStatus)[0].CheckpointPath | Should -Be $path
                $remembered = @(Get-M365DscAzureLabStatus -SelectCheckpoint)
                $remembered[0].CheckpointPath | Should -Be $path
                Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 1
                Add-Content -LiteralPath "$fixtureRoot\source\Global\ProjectSettings.yml" -Value '# changed'
                (Get-M365DscAzureLabStatus | Where-Object Id -EQ prep).Status | Should -Be Unknown
            }

            It 'Uses the active deployment rather than newer checkpoints or historical files' {
                $path = New-StatusCheckpoint -CompletedStages $bootstrapStages
                $otherPath = New-StatusCheckpoint -FileName (('b' * 64) + '.json')
                (Get-Item -LiteralPath $otherPath).LastWriteTime = [datetime]::Now.AddMinutes(1)
                Set-M365DscBootstrapCheckpointBinding -RepositoryRoot $fixtureRoot -CheckpointDirectory $checkpointDirectory -DeploymentId ('a' * 64)
                $null = New-StatusCheckpoint -Unbound -FileName (('c' * 64) + '.json')
                (Get-M365DscAzureLabStatus -SelectCheckpoint | Where-Object Id -EQ bootstrap).Status | Should -Be Complete
                (Get-M365DscAzureLabStatus)[0].CheckpointPath | Should -Be $path
                (Get-M365DscAzureLabStatus -CheckpointPath $path | Where-Object Id -EQ bootstrap).Status | Should -Be Complete
                (Get-M365DscAzureLabStatus -CheckpointPath $otherPath | Where-Object Id -EQ bootstrap).Status | Should -Be Ready
                Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 0
            }

            It 'Rejects stale context when <ChangedFile> configuration changes' -ForEach @(
                @{ ChangedFile = 'ProjectSettings.yml' }, @{ ChangedFile = 'Azure.yml' }
            ) {
                $path = New-StatusCheckpoint -CompletedStages $bootstrapStages
                Add-Content -LiteralPath "$fixtureRoot\source\Global\$ChangedFile" -Value '# changed'
                @((Get-M365DscAzureLabStatus) | Where-Object Status -EQ Complete).Count | Should -Be 0
                $explicit = @(Get-M365DscAzureLabStatus -CheckpointPath $path)
                ($explicit | Where-Object Id -EQ bootstrap).Status | Should -Be Unknown
                $explicit[0].Reason | Should -Match 'does not match'
            }

            It 'Rejects a checkpoint from a different checkout even with the same configuration hashes' {
                $path = New-StatusCheckpoint -CompletedStages $bootstrapStages
                $checkpoint = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
                $checkpoint.StatusContext.RepositoryRoot = Join-Path $TestDrive 'other checkout'
                $checkpoint | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
                (Get-M365DscAzureLabStatus -CheckpointPath $path | Where-Object Id -EQ bootstrap).Status | Should -Be Unknown
            }

            It 'Does not fall back to older progress when the current checkpoint is missing' {
                $path = New-StatusCheckpoint -CompletedStages $bootstrapStages
                $null = New-StatusCheckpoint -Legacy -CompletedStages $bootstrapStages
                Remove-Item -LiteralPath $path
                (Get-M365DscAzureLabStatus -SelectCheckpoint | Where-Object Id -EQ bootstrap).Status | Should -Be Unknown
                Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 0
                Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
                    $Message -like 'Cannot read bootstrap status checkpoint*'
                }
            }

            It 'Rejects a current checkpoint whose deployment identity differs from its binding' {
                $path = New-StatusCheckpoint -CompletedStages $bootstrapStages
                $checkpoint = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
                $checkpoint.DeploymentId = 'b' * 64
                $checkpoint | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
                (Get-M365DscAzureLabStatus | Where-Object Id -EQ bootstrap).Status | Should -Be Unknown
            }

            It 'Surfaces an invalid <InvalidKind> checkpoint without claiming success' -ForEach @(
                @{ InvalidKind = 'JSON' }, @{ InvalidKind = 'schema' }, @{ InvalidKind = 'stage' }
            ) {
                $path = New-StatusCheckpoint
                switch ($InvalidKind)
                {
                    JSON { Set-Content -LiteralPath $path -Value '{invalid' }
                    schema {
                        $checkpoint = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
                        $checkpoint.SchemaVersion = 99
                        $checkpoint | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
                    }
                    stage {
                        $checkpoint = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
                        $checkpoint.CompletedStages = @('not-a-bootstrap-stage')
                        $checkpoint | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
                    }
                }
                (Get-M365DscAzureLabStatus | Where-Object Id -EQ bootstrap).Status | Should -Be Unknown
                Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
                    $Message -like 'Cannot read bootstrap status checkpoint*'
                }
                { Get-M365DscAzureLabStatus -CheckpointPath $path } | Should -Throw
            }

            It 'Applies old schema invalidations in memory without modifying saved checkpoints' {
                $path = New-StatusCheckpoint -CompletedStages $bootstrapStages -SchemaVersion 3 -Legacy
                $hashBefore = (Get-FileHash -LiteralPath $path).Hash
                $statuses = @(Get-M365DscAzureLabStatus -CheckpointPath $path)
                ($statuses | Where-Object Id -EQ prep).Status | Should -Be Ready
                ($statuses | Where-Object Id -EQ yaml).Status | Should -Be Blocked
                ($statuses | Where-Object Id -EQ bootstrap).Status | Should -Be Ready
                (Get-FileHash -LiteralPath $path).Hash | Should -Be $hashBefore
            }

            It 'Runs status locally without restored modules, authentication prompts, or a child process' {
                Set-Content -LiteralPath "$fixtureLab\fail" -Value 'Any child would fail'
                $modulesPath = "$fixtureRoot\output\RequiredModules"
                $disabledPath = "$fixtureRoot\output\RequiredModules.disabled"
                Move-Item -LiteralPath $modulesPath -Destination $disabledPath
                try { Invoke-M365DscAzureLabOperation -Id status }
                finally { Move-Item -LiteralPath $disabledPath -Destination $modulesPath }
                Test-Path -LiteralPath "$fixtureLab\invocation.json" | Should -BeFalse
                Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 0
                Should -Invoke Write-Host -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
                    $Object -like '*Bootstrap checkpoint status (not a live readiness check)*'
                }
            }

            It 'Refreshes status badges when returning from an operation without changing dependency guidance' {
                $path = New-StatusCheckpoint
                $rendered = [Collections.Generic.List[object]]::new()
                Mock Write-Host -ModuleName AzureLabManagement {
                    $rendered.Add(@{ Text = [string]$Object; Color = [string]$ForegroundColor })
                }
                Mock Invoke-M365DscAzureLabOperation -ModuleName AzureLabManagement {
                    $checkpoint = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
                    $checkpoint.CompletedStages = @('prepare-machine')
                    $checkpoint | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
                }
                $answers.Enqueue('prep')
                $answers.Enqueue('')
                $answers.Enqueue('0')
                Start-M365DscAzureLabMenu
                $prepLines = @($rendered | Where-Object { $_.Text -match '^\s+\[\s*\d+\]\s+prep\s+\[' })
                $prepLines.Count | Should -Be 2
                $prepLines[0].Text | Should -Match 'prep\s+\[Ready\]'
                $prepLines[0].Color | Should -Be Cyan
                $prepLines[1].Text | Should -Match 'prep\s+\[Complete\]'
                $prepLines[1].Color | Should -Be Green
            }
        }
    It 'Returns to the menu after validation, accepts a numeric selection, and exits without another operation' {
        $operations = @(Get-M365DscAzureLabOperation)
        $connectionNumber = [string]([array]::IndexOf($operations.Id, 'connections') + 1)
        foreach ($answer in 'not-an-operation', '1', $connectionNumber, '', '', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\11 Test Connection.ps1')
        $invocation.WorkingDirectory | Should -Be $fixtureRoot
        $invocation.RequiredModulesPath | Should -Be (Join-Path $fixtureRoot 'output\RequiredModules')
        Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
            $Message -eq 'Choose a displayed number/ID, details <number/ID>, help, or 0.'
        }
        $answers.Count | Should -Be 0
    }

    It 'Pauses after <Selection> <Outcome> before rendering the menu again' -ForEach @(
        @{ Selection = 'prep'; Outcome = 'succeeds'; Fail = $false }
        @{ Selection = 'prep'; Outcome = 'fails'; Fail = $true }
        @{ Selection = 'status'; Outcome = 'succeeds'; Fail = $false }
    ) {
        $events = [Collections.Generic.List[string]]::new()
        Mock Write-Host -ModuleName AzureLabManagement {
            if ($Object -like '*Azure lab management*') { $events.Add('menu') }
        }
        Mock Write-Warning -ModuleName AzureLabManagement {
            if ($Message -like '*no automatic retry*') { $events.Add('failure') }
        }
        Mock Invoke-M365DscAzureLabOperation -ModuleName AzureLabManagement {
            $events.Add('operation')
            if ($Fail) { throw 'Synthetic operation failure' }
        }
        Mock Read-Host -ModuleName AzureLabManagement {
            if ($Prompt -eq 'Back') { $events.Add('pause') }
            if ($answers.Count -eq 0) { throw "Unexpected prompt: $Prompt" }
            $answers.Dequeue()
        }
        foreach ($answer in $Selection, '', '0') { $answers.Enqueue($answer) }

        Start-M365DscAzureLabMenu

        $expected = if ($Fail) { @('menu', 'operation', 'failure', 'pause', 'menu') }
            else { @('menu', 'operation', 'pause', 'menu') }
        $events.ToArray() | Should -Be $expected
        $answers.Count | Should -Be 0
    }

    It 'Retries invalid pause input and lets cancellation return to the menu' {
        Mock Invoke-M365DscAzureLabOperation -ModuleName AzureLabManagement {}
        foreach ($answer in 'prep', 'invalid', '1', 'q', '0') { $answers.Enqueue($answer) }

        Start-M365DscAzureLabMenu

        Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -Exactly -ParameterFilter {
            $Message -eq 'Press Enter, or q to return to the menu.'
        }
        Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 2 -Exactly -ParameterFilter { $Prompt -eq 'Back' }
        $answers.Count | Should -Be 0
    }

    It 'Retains every operation prerequisite, follow-up, and script in read-only detail views' {
        $rendered = [Collections.Generic.List[object]]::new()
        Mock Write-Host -ModuleName AzureLabManagement {
            $rendered.Add(@{ Text = [string]$Object; Color = [string]$ForegroundColor })
        }
        $operations = @(Get-M365DscAzureLabOperation)
        foreach ($operation in $operations)
        {
            $answers.Enqueue("details $($operation.Id)")
            $answers.Enqueue('')
        }
        $answers.Enqueue('0')
        Start-M365DscAzureLabMenu

        @($rendered | Where-Object { $_.Text -match '^\s+Depends on\s*:' }).Count | Should -Be $operations.Count
        @($rendered | Where-Object { $_.Text -match '^\s+Follow-up\s*:' }).Count | Should -Be $operations.Count
        $text = ($rendered.Text -join ' ') -replace '\s+', ' '
        foreach ($operation in $operations)
        {
            $text | Should -Match ([regex]::Escape($operation.FollowUp))
            $text | Should -Match ([regex]::Escape($operation.Script))
            foreach ($dependency in @($operation.DependsOn) + @($operation.DependsOnAny))
            {
                $text | Should -Match "\b$([regex]::Escape($dependency))\b"
            }
        }
        @($rendered | Where-Object { $_.Text -match '^\s+Follow-up\s*:' -and $_.Color -ne 'Yellow' }).Count | Should -Be 0
        $text | Should -Match 'prep \+ kdbx-credentials'
        $text | Should -Match 'Deletes worker identities'
        $answers.Count | Should -Be 0
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    It 'Shows the color legend on demand and keeps destructive cleanup visibly red' {
        $rendered = [Collections.Generic.List[object]]::new()
        Mock Write-Host -ModuleName AzureLabManagement {
            $rendered.Add(@{ Text = [string]$Object; Color = [string]$ForegroundColor })
        }
        foreach ($answer in 'help', '', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu

        foreach ($color in 'Green', 'Cyan', 'Yellow', 'Red', 'Magenta', 'DarkGray')
        {
            ($rendered | Where-Object { $_.Text -like "    ${color}:*" }).Color | Should -Be $color
        }
        @($rendered | Where-Object { $_.Text -match '^\s+\[\s*\d+\]\s+remove(?:-apps|-unbound-apps)?\s+\[' -and $_.Color -ne 'Red' }).Count | Should -Be 0
        ($rendered.Text -join "`n") | Should -Match 'Complete is not live health'
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    It 'Accepts numeric detail selection and cancels its pause without executing anything' {
        foreach ($answer in 'details 999', '1', 'details 1', 'q', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu

        Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
            $Message -eq 'Choose a displayed number/ID, details <number/ID>, help, or 0.'
        }
        $answers.Count | Should -Be 0
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    It 'Shows selected operation details before collecting inputs and requesting confirmation' {
        $messages = [Collections.Generic.List[string]]::new()
        Mock Write-Host -ModuleName AzureLabManagement { $messages.Add([string]$Object) }
        foreach ($answer in '', '') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id create

        $dependencyIndex = $messages.FindIndex([Predicate[string]]{ param($text) $text -match '^\s+Depends on\s*:' })
        $followUpIndex = $messages.FindIndex([Predicate[string]]{ param($text) $text -match '^\s+Follow-up\s*:' })
        $inputIndex = $messages.FindIndex([Predicate[string]]{ param($text) $text -like 'Input rules:*Enter configured environment*' })
        $dependencyIndex | Should -BeGreaterOrEqual 0
        $followUpIndex | Should -BeGreaterThan $dependencyIndex
        $inputIndex | Should -BeGreaterThan $followUpIndex
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    It 'Repeats the selected follow-up after successful execution without running trailing operations' {
        $messages = [Collections.Generic.List[string]]::new()
        Mock Write-Host -ModuleName AzureLabManagement { $messages.Add([string]$Object) }
        foreach ($answer in '', 'RUN') { $answers.Enqueue($answer) }

        Invoke-M365DscAzureLabOperation -Id create

        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\30 Create Agent VMs.ps1')
        $messages[-2] | Should -Match "^Operation 'create' completed"
        $messages[-1] | Should -Match '^Follow-up: agents is required for new/recreated workers'
        Should -Invoke Write-Host -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
            $Object -like 'Follow-up:*' -and $ForegroundColor -eq 'Yellow'
        }
        $answers.Count | Should -Be 0
    }

    It 'Treats <Answer> as a clean menu exit without executing a script' -ForEach @(
        @{ Answer = 'q' }, @{ Answer = '0' }
    ) {
        $answers.Enqueue($Answer)
        Start-M365DscAzureLabMenu
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    It 'Requires explicit destructive confirmation and defaults to not removing workers' {
        foreach ($answer in 'Test', '') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id remove
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
        Should -Invoke Write-Host -ModuleName AzureLabManagement -Times 0 -ParameterFilter {
            $Object -like 'Follow-up:*'
        }

    }

    It 'Requires a separate confirmation before dispatching app cleanup for selected environments' {
        foreach ($answer in 'Test', '') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id remove-apps
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse

        foreach ($answer in 'Test,Dev', 'REMOVE APPS') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id remove-apps
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\98 Cleanup App Registrations.ps1')
        $invocation.Arguments.EnvironmentName | Should -Be @('Test', 'Dev')
        $invocation.Arguments.Confirm | Should -BeFalse
    }

    It 'Requires review confirmation before dispatching unbound app cleanup' {
        foreach ($answer in 'Test', '') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id remove-unbound-apps
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse

        foreach ($answer in 'Test,Dev', 'REVIEW APPS') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id remove-unbound-apps
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\97 Cleanup Unbound App Registrations.ps1')
        $invocation.Arguments.EnvironmentName | Should -Be @('Test', 'Dev')
        $answers.Count | Should -Be 0
    }

    It 'Dispatches KDBX initialization to its [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper)-owned script with credentials collected only in the child' {
        $answers.Enqueue('RUN')
        Invoke-M365DscAzureLabOperation -Id kdbx-credentials
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json -AsHashtable
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\04 Setup Project Settings KDBX.ps1')
        $invocation.Arguments.Count | Should -Be 0
        $invocation.WorkingDirectory | Should -Be $fixtureRoot
        $invocation.RequiredModulesPath | Should -Be (Join-Path $fixtureRoot 'output\RequiredModules')
    }

    It 'Does not initialize KDBX without explicit confirmation' {
        $answers.Enqueue('')
        Invoke-M365DscAzureLabOperation -Id kdbx-credentials
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    It 'Honors WhatIf without prompting for input or starting a child' {
        Invoke-M365DscAzureLabOperation -Id remove -WhatIf
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
        Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 0
    }

    It 'Rejects an incorrect destructive phrase before accepting cancellation' {
        foreach ($answer in 'Test', 'RUN', '1', 'CANCEL') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id remove
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
        Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
            $Message -eq 'Type REMOVE WORKERS or CANCEL.'
        }
    }

    It 'Passes environment arrays and launches only the allowlisted development script' {
        foreach ($answer in 'Test, Dev,Test', 'RUN') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id start
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.Arguments.EnvironmentName | Should -Be @('Test', 'Dev')
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\88 Start Workers.ps1')
    }

    It 'Preserves a singleton YAML environment array and defers branch selection to the isolated preview script' {
        $answers.Enqueue('Test')
        Invoke-M365DscAzureLabOperation -Id yaml
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        @($invocation.Arguments.EnvironmentName).Count | Should -Be 1
        $invocation.Arguments.EnvironmentName[0] | Should -Be Test
        $invocation.Arguments.PSObject.Properties.Name | Should -Not -Contain PipelineBranch
        $answers.Count | Should -Be 0
    }

    It 'Accepts Enter for all YAML environments without retrying or prompting for a branch name' {
        $answers.Enqueue('')
        Invoke-M365DscAzureLabOperation -Id yaml
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.Arguments.PSObject.Properties.Name | Should -Not -Contain EnvironmentName
        $invocation.Arguments.PSObject.Properties.Name | Should -Not -Contain PipelineBranch
        Should -Invoke Write-Host -ModuleName AzureLabManagement -Times 1 -Exactly -ParameterFilter {
            $Object -eq 'Environment scope: ALL configured environments'
        }
        Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Environments' }
        Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Input retry:*' }
        $answers.Count | Should -Be 0
    }

    It 'Validates pipeline names instead of silently defaulting an invalid selection' {
        foreach ($answer in 'build,invalid', '1', 'build,test', 'RUN') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id sequential
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.Arguments.PipelineNames | Should -Be @('build', 'test')
    }

    It 'Defers authenticated branch discovery to the isolated <Operation> runner' -ForEach @(
        @{ Operation = 'parallel' }, @{ Operation = 'sequential' }
    ) {
        foreach ($answer in 'export,deltaReport', 'RUN') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id $Operation
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.Arguments.PSObject.Properties.Name | Should -Not -Contain PipelineBranch
        $invocation.Arguments.PipelineNames | Should -Be @('export', 'deltaReport')
        Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 0 -Exactly -ParameterFilter {
            $Prompt -eq 'Pipeline branch'
        }
        $answers.Count | Should -Be 0
    }

    It 'Cancels parallel input without dispatching a runner' {
        foreach ($answer in 'parallel', 'q', '', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
        $answers.Count | Should -Be 0
    }

    It 'Defaults drift exercises to a non-mutating preview' {
        $answers.Enqueue('')
        Invoke-M365DscAzureLabOperation -Id drift
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.Arguments.WhatIf | Should -BeTrue
        Should -Invoke Read-Host -ModuleName AzureLabManagement -Times 0 -ParameterFilter { $Prompt -eq 'Confirm operation' }
    }

    It 'Requires confirmation to apply drift' {
        foreach ($answer in 'apply', '') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id drift-remaining
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    It 'Preserves a rollback path with spaces when restoring drift' {
        $rollbackPath = Join-Path $TestDrive 'rollback file.json'
        Set-Content -LiteralPath $rollbackPath -Value '{}'
        foreach ($answer in 'restore', $rollbackPath, 'RUN') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id drift
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.Arguments.RestoreFrom | Should -Be $rollbackPath
        $invocation.Arguments.PSObject.Properties.Name | Should -Not -Contain WhatIf
    }

    It 'Runs full bootstrap without requiring already-restored dependencies' {
        $answers.Enqueue('RUN')
        Invoke-M365DscAzureLabOperation -Id bootstrap
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.PSObject.Properties.Name | Should -Not -Contain RequiredModulesPath
    }

    It 'Reports a failure and returns to the menu without automatically retrying' {
        Set-Content "$fixtureLab\fail" -Value 'fail'
        foreach ($answer in 'connections', 'Test', '', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu
        Should -Invoke Write-Error -ModuleName AzureLabManagement -Times 1
        Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
            $Message -like '*no automatic retry*'
        }
        $answers.Count | Should -Be 0
    }

    It 'Cancels an operation input back to the menu without starting a child' {
        foreach ($answer in 'start', 'q', '', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
        Should -Invoke Write-Error -ModuleName AzureLabManagement -Times 0
    }
}
