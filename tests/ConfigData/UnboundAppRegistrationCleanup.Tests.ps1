BeforeAll {
    $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
    $fixture = Join-Path $TestDrive 'unbound-app-cleanup'
    $null = New-Item -ItemType Directory -Force -Path "$fixture\lab\Azure", "$fixture\output\RequiredModules"
    $scriptPath = Join-Path $fixture 'lab\Azure\97 Cleanup Unbound App Registrations.ps1'
    Copy-Item "$repositoryRoot\lab\Azure\97 Cleanup Unbound App Registrations.ps1" $scriptPath
    Copy-Item "$repositoryRoot\lab\InteractiveInput.ps1" "$fixture\lab\InteractiveInput.ps1"

    function Import-PowerShellDataFile { [CmdletBinding()]param($Path) }
    function New-DatumStructure { param($DefinitionFile) }
    function Open-M365DscSecretStore { param([switch]$ExistingOnly) }
    function Close-M365DscSecretStore {}
    function Get-M365DscSecretName {}
    function Get-M365DscSecret { param($Name) }
    function Connect-MgGraph { [CmdletBinding()]param($TenantId, $Scopes, [switch]$UseDeviceCode, $ContextScope, [switch]$NoWelcome) }
    function Get-MgContext {}
    function Disconnect-MgGraph {}
    function Get-MgApplication { [CmdletBinding()]param($Filter, $Property, [switch]$All, $ApplicationId) }
    function Remove-MgApplication { [CmdletBinding(SupportsShouldProcess)]param($ApplicationId) }
}

Describe 'Unbound app registration cleanup' {
    BeforeEach {
        $tenantId = '11111111-1111-1111-1111-111111111111'
        $firstId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        $secondId = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        $firstObject = 'cccccccc-cccc-cccc-cccc-cccccccccccc'
        $secondObject = 'dddddddd-dddd-dddd-dddd-dddddddddddd'
        $apps = @(
            [pscustomobject]@{ Id = $firstObject; AppId = $firstId; DisplayName = 'M365DscSetupApplication-old' }
            [pscustomobject]@{ Id = $secondObject; AppId = $secondId; DisplayName = 'M365DscSetupApplication' }
            [pscustomobject]@{ Id = 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee'; AppId = 'ffffffff-ffff-ffff-ffff-ffffffffffff'; DisplayName = 'M365DscSetupApplicationOther' }
        )
        $fixtureBindings = @{}
        $datum = @{ Global = @{ Azure = @{ Environments = [ordered]@{
            Test = [pscustomobject]@{ AzTenantName = 'test.example' }
            Dev = [pscustomobject]@{ AzTenantName = 'test.example' }
        } } } }
        $answers = [Collections.Generic.Queue[string]]::new()
        $messages = [Collections.Generic.List[string]]::new()
        Mock Import-PowerShellDataFile { @{} }
        Mock Import-Module {}
        Mock New-DatumStructure { $datum }
        Mock Open-M365DscSecretStore {}
        Mock Close-M365DscSecretStore {}
        Mock Get-M365DscSecretName { $fixtureBindings.Keys }
        Mock Get-M365DscSecret {
            $content = if ($Name -like 'Environment/*') {
                @{ AzTenantName = 'test.example'; AzTenantId = $tenantId } | ConvertTo-Json -Compress
            }
            else { $fixtureBindings[$Name] }
            ConvertTo-SecureString $content -AsPlainText -Force
        }
        Mock Connect-MgGraph {}
        Mock Get-MgContext { @{ TenantId = $tenantId } }
        Mock Disconnect-MgGraph {}
        Mock Get-MgApplication {
            if ($ApplicationId) { $apps | Where-Object Id -EQ $ApplicationId }
            elseif ($Filter -like "*M365DscSetupApplication*") { $apps }
        }
        Mock Remove-MgApplication {}
        Mock Write-Host { $messages.Add([string]$Object) }
        Mock Write-Warning { $messages.Add([string]$Message) }
        Mock Read-Host {
            if (-not $answers.Count) { throw "Unexpected prompt: $Prompt" }
            $answers.Dequeue()
        }
    }

    It 'reviews each match separately, skips one, and deletes only the confirmed object' {
        foreach ($answer in "DELETE $firstId", '') { $answers.Enqueue($answer) }
        & $scriptPath -EnvironmentName Test

        Should -Invoke Connect-MgGraph -Times 1 -Exactly -ParameterFilter {
            $UseDeviceCode -and $ContextScope -eq 'Process' -and $TenantId -eq $tenantId
        }
        Should -Invoke Remove-MgApplication -Times 1 -Exactly -ParameterFilter { $ApplicationId -eq $firstObject }
        Should -Invoke Read-Host -Times 2 -Exactly -ParameterFilter { $Prompt -eq 'Delete app' }
        ($messages -join "`n") | Should -Match ([regex]::Escape("App ID: $firstId | Object ID: $firstObject"))
        ($messages -join "`n") | Should -Not -Match 'M365DscSetupApplicationOther'
        Should -Invoke Disconnect-MgGraph -Times 1 -Exactly
        Should -Invoke Close-M365DscSecretStore -Times 1 -Exactly
        $answers.Count | Should -Be 0
    }

    It 'skips IDs bound anywhere in the current KDBX, including old environments' {
        $fixtureBindings['Application/Old/M365DscSetupApplication'] = $firstId
        $answers.Enqueue('')
        & $scriptPath -EnvironmentName Test
        Should -Invoke Remove-MgApplication -Times 0
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Delete app' }
        ($messages -join "`n") | Should -Match 'bound in the current KDBX'
    }

    It 'refuses to review candidates when a binding is malformed' {
        $fixtureBindings['Application/Old/M365DscSetupApplication'] = 'invalid'
        { & $scriptPath -EnvironmentName Test } | Should -Throw '*Invalid KDBX application binding*'
        Should -Invoke Connect-MgGraph -Times 0
        Should -Invoke Remove-MgApplication -Times 0
    }

    It 'connects once when selected environments share a tenant' {
        foreach ($answer in '', '') { $answers.Enqueue($answer) }
        & $scriptPath
        Should -Invoke Connect-MgGraph -Times 1 -Exactly
        Should -Invoke Read-Host -Times 2 -Exactly -ParameterFilter { $Prompt -eq 'Delete app' }
    }

    It 'reports when a tenant has no matching registrations' {
        Mock Get-MgApplication {}
        & $scriptPath -EnvironmentName Test
        ($messages -join "`n") | Should -Match 'No matching app registrations found'
        Should -Invoke Read-Host -Times 0
        Should -Invoke Remove-MgApplication -Times 0
    }

    It 'stops further review when the operator cancels' {
        foreach ($answer in "DELETE $firstId", 'q') { $answers.Enqueue($answer) }
        & $scriptPath -EnvironmentName Test
        Should -Invoke Remove-MgApplication -Times 1 -Exactly -ParameterFilter { $ApplicationId -eq $firstObject }
        ($messages -join "`n") | Should -Match 'Earlier deletions, if any, were not rolled back'
    }

    It 'retries an incorrect confirmation and allows skipping' {
        foreach ($answer in 'DELETE wrong', '1', '', '') { $answers.Enqueue($answer) }
        & $scriptPath -EnvironmentName Test
        Should -Invoke Remove-MgApplication -Times 0
        Should -Invoke Read-Host -Times 3 -Exactly -ParameterFilter { $Prompt -eq 'Delete app' }
        $answers.Count | Should -Be 0
    }

    It 'does not prompt or delete during WhatIf' {
        & $scriptPath -EnvironmentName Test -WhatIf
        Should -Invoke Read-Host -Times 0
        Should -Invoke Remove-MgApplication -Times 0
        ($messages -join "`n") | Should -Match ([regex]::Escape($firstId))
    }

    It 'fails closed for the wrong Graph tenant' {
        Mock Get-MgContext { @{ TenantId = 'wrong' } }
        { & $scriptPath -EnvironmentName Test } | Should -Throw '*unexpected tenant*'
        Should -Invoke Get-MgApplication -Times 0
        Should -Invoke Remove-MgApplication -Times 0
        Should -Invoke Disconnect-MgGraph -Times 1 -Exactly
    }

    It 'does not delete if the app changes after confirmation' {
        Mock Get-MgApplication {
            if ($ApplicationId) { [pscustomobject]@{ Id = $firstObject; AppId = $firstId; DisplayName = 'renamed' } }
            elseif ($Filter -like "*M365DscSetupApplication*") { $apps[0] }
        }
        $answers.Enqueue("DELETE $firstId")
        { & $scriptPath -EnvironmentName Test } | Should -Throw '*changed during review*'
        Should -Invoke Remove-MgApplication -Times 0
    }

    It 'surfaces deletion failure and stops before the next candidate' {
        Mock Remove-MgApplication { throw 'Synthetic Graph failure' }
        $answers.Enqueue("DELETE $firstId")
        { & $scriptPath -EnvironmentName Test } | Should -Throw '*Synthetic Graph failure*'
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Delete app' }
        Should -Invoke Disconnect-MgGraph -Times 1 -Exactly
    }
}
