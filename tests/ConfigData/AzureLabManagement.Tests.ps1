BeforeAll {
    $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
    $fixtureRoot = Join-Path $TestDrive "development checkout's menu"
    $fixtureLab = Join-Path $fixtureRoot 'lab'
    $null = New-Item -ItemType Directory -Path "$fixtureLab\Azure", "$fixtureRoot\output\RequiredModules" -Force
    Copy-Item "$repositoryRoot\lab\AzureLabManagement.psm1", "$repositoryRoot\lab\InteractiveInput.ps1" -Destination $fixtureLab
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
}

AfterAll {
    Remove-Module AzureLabManagement -ErrorAction SilentlyContinue
}

Describe 'Azure lab operation catalog' {
    It 'Covers every numbered Azure operation, KDBX initialization, and the full bootstrap, excluding helper libraries' {
        $operations = @(Get-M365DscAzureLabOperation)
        $expected = @(
            'lab\Start Azure Lab.ps1'
            Get-ChildItem "$repositoryRoot\lab\Azure" -Filter '*.ps1' |
                Where-Object Name -Match '^\d+ ' |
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

    It 'Keeps backend choices alternative and places previews before changes and shutdown last' {
        $operations = @(Get-M365DscAzureLabOperation)
        ($operations | Where-Object Id -EQ import).DependsOnAny | Should -Be @('credentials', 'kdbx-credentials')
        ($operations | Where-Object Id -EQ import).DependsOn | Should -Not -Contain credentials
        [array]::IndexOf($operations.Id, 'preview-drift') | Should -BeLessThan ([array]::IndexOf($operations.Id, 'drift'))
        [array]::IndexOf($operations.Id, 'preview-drift') | Should -BeLessThan ([array]::IndexOf($operations.Id, 'drift-remaining'))
        $operations[-2].Id | Should -Be stop
        $operations[-1].Id | Should -Be remove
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

    It 'Displays the mapped script filename at the end of every operation line' {
        $messages = [Collections.Generic.List[string]]::new()
        Mock Write-Host -ModuleName AzureLabManagement { $messages.Add([string]$Object) }
        $answers.Enqueue('0')
        Start-M365DscAzureLabMenu

        $lines = @($messages | Where-Object { $_ -match '^\[\s*\d+\] \[' })
        $operations = @(Get-M365DscAzureLabOperation)
        $lines.Count | Should -Be $operations.Count
        for ($index = 0; $index -lt $operations.Count; $index++)
        {
            $operation = $operations[$index]
            $fileName = [IO.Path]::GetFileName($operation.Script)
            $lines[$index] | Should -BeLike "* $($operation.Id) - *"
            $lines[$index].EndsWith("[$fileName]") | Should -BeTrue
        }
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
    }

    It 'Returns to the menu after validation, accepts a numeric selection, and exits without another operation' {
        $operations = @(Get-M365DscAzureLabOperation)
        $connectionNumber = [string]([array]::IndexOf($operations.Id, 'connections') + 1)
        foreach ($answer in 'not-an-operation', '1', $connectionNumber, '', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.ScriptPath | Should -Be (Join-Path $fixtureRoot 'lab\Azure\11 Test Connection.ps1')
        $invocation.WorkingDirectory | Should -Be $fixtureRoot
        $invocation.RequiredModulesPath | Should -Be (Join-Path $fixtureRoot 'output\RequiredModules')
        Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
            $Message -eq 'Choose a displayed operation number or ID.'
        }
        $answers.Count | Should -Be 0
    }

    It 'Renders dependency and follow-up guidance for every operation and explains the colors' {
            $rendered = [Collections.Generic.List[object]]::new()
            Mock Write-Host -ModuleName AzureLabManagement {
                $rendered.Add(@{ Text = [string]$Object; Color = [string]$ForegroundColor })
            }
            $answers.Enqueue('0')
            Start-M365DscAzureLabMenu

            $operations = @(Get-M365DscAzureLabOperation)
            @($rendered | Where-Object { $_.Text -like '     Depends on:*' }).Count | Should -Be $operations.Count
            @($rendered | Where-Object { $_.Text -like '     Follow-up:*' }).Count | Should -Be $operations.Count
            foreach ($operation in $operations)
            {
                $line = $rendered | Where-Object { $_.Text -like "*] $($operation.Id) - *" }
                $line.Color | Should -Not -BeNullOrEmpty
                $legendLine = $rendered | Where-Object { $_.Text -like "  $($line.Color):*" }
                $legendLine.Color | Should -Be $line.Color
                $lineIndex = $rendered.IndexOf($line)
                $guidance = $rendered[$lineIndex + 1]
                $guidance.Color | Should -Be DarkGray
                foreach ($dependency in @($operation.DependsOn) + @($operation.DependsOnAny))
                {
                    $guidance.Text | Should -Match "\b$([regex]::Escape($dependency))\b"
                }
                $operation.FollowUp | Should -Not -BeNullOrEmpty
                $followUp = $rendered[$lineIndex + 2]
                $followUp.Text | Should -Be "     Follow-up: $($operation.FollowUp)"
                $followUp.Color | Should -Be Yellow
            }
            ($rendered | Where-Object { $_.Text -like '*] remove - *' }).Color | Should -Be Red
            ($rendered | Where-Object { $_.Text -like '*] preview-drift - *' }).Color | Should -Be Green
            ($rendered.Text -join "`n") | Should -Match 'OR kdbx-credentials; selected backend'
            ($rendered.Text -join "`n") | Should -Match 'not live readiness checks or automatic execution'
            ($rendered | Where-Object { $_.Text -like '  Yellow:*' }).Text | Should -Match 'Follow-up'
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

    It 'Dispatches KDBX initialization to its development-owned script with credentials collected only in the child' {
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

    It 'Prompts for mandatory YAML preview inputs and preserves a singleton environment array' {
        foreach ($answer in '', '1', 'Test', 'feature/lab') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id yaml
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        @($invocation.Arguments.EnvironmentName).Count | Should -Be 1
        $invocation.Arguments.EnvironmentName[0] | Should -Be Test
        $invocation.Arguments.PipelineBranch | Should -Be 'feature/lab'
    }

    It 'Validates pipeline names instead of silently defaulting an invalid selection' {
        foreach ($answer in 'build,invalid', '1', 'build,test', 'RUN') { $answers.Enqueue($answer) }
        Invoke-M365DscAzureLabOperation -Id sequential
        $invocation = Get-Content "$fixtureLab\invocation.json" -Raw | ConvertFrom-Json
        $invocation.Arguments.PipelineNames | Should -Be @('build', 'test')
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
        foreach ($answer in 'connections', 'Test', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu
        Should -Invoke Write-Error -ModuleName AzureLabManagement -Times 1
        Should -Invoke Write-Warning -ModuleName AzureLabManagement -Times 1 -ParameterFilter {
            $Message -like '*no automatic retry*'
        }
        $answers.Count | Should -Be 0
    }

    It 'Cancels an operation input back to the menu without starting a child' {
        foreach ($answer in 'start', 'q', '0') { $answers.Enqueue($answer) }
        Start-M365DscAzureLabMenu
        Test-Path "$fixtureLab\invocation.json" | Should -BeFalse
        Should -Invoke Write-Error -ModuleName AzureLabManagement -Times 0
    }
}
