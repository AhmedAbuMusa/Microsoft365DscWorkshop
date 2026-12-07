BeforeAll {
    $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
    Import-Module powershell-yaml -ErrorAction Stop
    $fixtureRoot = Join-Path $TestDrive 'operator'
    $fixtureKdbx = Join-Path $fixtureRoot 'lab\Secrets\Kdbx'
    $null = New-Item -ItemType Directory -Path $fixtureKdbx, "$fixtureRoot\lab\Azure", "$fixtureRoot\source\Global" -Force
    Copy-Item "$repositoryRoot\lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1" -Destination $fixtureKdbx
    Copy-Item "$repositoryRoot\lab\Azure\WorkloadContract.ps1" -Destination "$fixtureRoot\lab\Azure"
    $publisherScript = Join-Path $fixtureKdbx 'Publish Pipeline Secrets.ps1'
    function Publish-M365DscKdbxPipelineSecrets
    {
        param($Datum, [string]$EnvironmentName, [int[]]$TrustedPipelineId, [switch]$IncludeLcmCertificate)
        throw 'Unexpected real publication'
    }
}

Describe 'Menu pipeline credential delivery boundary' {
    BeforeEach {
        $datum = @{ Global = @{ Azure = @{ Environments = @{ Dev = @{}; Test = @{} } } } }
        Set-Content -LiteralPath "$fixtureRoot\source\Global\ProjectSettings.yml" -Value 'CustomizeWorkload: true'
        Mock Import-Module {}
        Mock Publish-M365DscKdbxPipelineSecrets {}
        Mock Write-Host {}
    }

    It 'Shows native guidance without loading dependencies or reading/publishing secrets' {
        & $publisherScript -GuidanceOnly
        Should -Invoke Import-Module -Times 0
        Should -Invoke Publish-M365DscKdbxPipelineSecrets -Times 0
        Should -Invoke Write-Host -Times 1 -ParameterFilter { $Object -like '*no secrets read or published*' }
    }

    It 'Rejects adapted publication for an unchanged workload before loading secret modules' {
        Set-Content -LiteralPath "$fixtureRoot\source\Global\ProjectSettings.yml" -Value 'CustomizeWorkload: false'
        { & $publisherScript -Datum $datum -EnvironmentName Dev } | Should -Throw '*requires CustomizeWorkload=true*'
        Should -Invoke Publish-M365DscKdbxPipelineSecrets -Times 0
        Should -Invoke Import-Module -Times 0 -ParameterFilter { $Name -match 'Store\.psm1|PipelinePublisher\.psm1' }
    }

    It 'Publishes all configured environments when no environment was selected' {
        & $publisherScript -Datum $datum
        Should -Invoke Publish-M365DscKdbxPipelineSecrets -Times 2 -Exactly
        Should -Invoke Publish-M365DscKdbxPipelineSecrets -Times 1 -Exactly -ParameterFilter { $EnvironmentName -eq 'Dev' }
        Should -Invoke Publish-M365DscKdbxPipelineSecrets -Times 1 -Exactly -ParameterFilter { $EnvironmentName -eq 'Test' }
    }

    It 'Restricts publication to the selected environment and forwards explicit trust and LCM choices' {
        & $publisherScript -Datum $datum -EnvironmentName Dev -TrustedPipelineId 42 -IncludeLcmCertificate
        Should -Invoke Publish-M365DscKdbxPipelineSecrets -Times 1 -Exactly -ParameterFilter {
            $EnvironmentName -eq 'Dev' -and $TrustedPipelineId.Count -eq 1 -and $TrustedPipelineId[0] -eq 42 -and $IncludeLcmCertificate
        }
    }

    It 'Rejects unknown environments before publishing any known environment' {
        { & $publisherScript -Datum $datum -EnvironmentName Dev,Missing } | Should -Throw '*unknown environment*'
        Should -Invoke Publish-M365DscKdbxPipelineSecrets -Times 0
    }

    It 'Rejects an empty deployment explicitly' {
        $datum.Global.Azure.Environments.Clear()
        { & $publisherScript -Datum $datum } | Should -Throw '*No environments are configured*'
        Should -Invoke Publish-M365DscKdbxPipelineSecrets -Times 0
    }
}
