BeforeAll {
    $scriptPath = (Resolve-Path "$PSScriptRoot\..\..\pipelines\scripts\Start-LocalDscConfiguration.ps1").Path
    . "$PSScriptRoot\..\..\lab\Azure\PipelineCredentials.ps1"
    function New-CimSessionOption { [CmdletBinding()]param($Protocol) }
    function New-CimSession { [CmdletBinding()]param($ComputerName, $SessionOption) }
    function Start-DscConfiguration { [CmdletBinding()]param($Path, $CimSession, [switch]$Wait, [switch]$Force) }
    function Remove-CimSession { [CmdletBinding()]param($CimSession) }
}

Describe 'Identity-checked local DSC deployment' {
    BeforeEach {
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $directory | Out-Null
        $localName = [Environment]::MachineName
        Mock New-CimSessionOption { 'dcom-options' }
        Mock New-CimSession { [pscustomobject]@{ Id = 'local-session' } }
        $observation = @{}
        Mock Start-DscConfiguration {
            $observation.Path = $Path
            $observation.Mofs = @(Get-ChildItem -LiteralPath $Path -Filter '*.mof')
            $observation.Content = [IO.File]::ReadAllBytes($observation.Mofs[0].FullName)
        }
        Mock Remove-CimSession {}
        Mock Write-Host {}
    }

    It 'Uses hostname-free local CIM for a verified <TargetKind> <Encoding> MOF without rewriting it' -ForEach @(
        @{ TargetKind = 'machine-name'; Encoding = 'utf-8' }
        @{ TargetKind = 'localhost'; Encoding = 'utf-8' }
        @{ TargetKind = 'machine-name'; Encoding = 'utf-16' }
        @{ TargetKind = 'localhost'; Encoding = 'utf-16' }
    ) {
        $target = if ($TargetKind -eq 'localhost') { 'localhost' } else { $localName.ToLowerInvariant() }
        $mofPath = Join-Path $directory "$target.mof"
        $textEncoding = [Text.Encoding]::GetEncoding($Encoding)
        $bytes = $textEncoding.GetBytes('compiled configuration')
        if ($Encoding -eq 'utf-16') { $bytes = [byte[]]($textEncoding.GetPreamble() + $bytes) }
        [IO.File]::WriteAllBytes($mofPath, $bytes)
        $hash = (Get-FileHash $mofPath).Hash
        & $scriptPath -Path $directory -Wait -Force

        Should -Invoke New-CimSessionOption -Times 0
        Should -Invoke New-CimSession -Times 1 -Exactly -ParameterFilter { -not $ComputerName -and -not $SessionOption }
        Should -Invoke Start-DscConfiguration -Times 1 -Exactly -ParameterFilter {
            $CimSession.Id -eq 'local-session' -and $Wait -and $Force
        }
        $observation.Mofs.Count | Should -Be 1
        $observation.Mofs[0].Name | Should -BeExactly 'localhost.mof'
        $observation.Content | Should -Be $bytes
        if ($TargetKind -eq 'localhost') {
            $observation.Path | Should -Be $directory
        }
        else {
            $observation.Path | Should -Not -Be $directory
            Test-Path -LiteralPath $observation.Path | Should -BeFalse
        }
        Should -Invoke Remove-CimSession -Times 1 -Exactly -ParameterFilter { $CimSession.Id -eq 'local-session' }
        (Get-FileHash $mofPath).Hash | Should -Be $hash
    }

    It 'Requires synchronous deployment before staging a machine-named MOF' {
        'configuration' | Set-Content -LiteralPath (Join-Path $directory "$localName.mof")
        { & $scriptPath -Path $directory } | Should -Throw '*requires -Wait*'
        Should -Invoke New-CimSession -Times 0
        Should -Invoke Start-DscConfiguration -Times 0
    }

    It 'Refuses a remote or stale MOF target before opening a session' {
        'remote configuration' | Set-Content -LiteralPath (Join-Path $directory 'DifferentWorker.mof')
        { & $scriptPath -Path $directory -Wait -Force } | Should -Throw "*does not match worker '$localName'*"
        Should -Invoke New-CimSession -Times 0
        Should -Invoke Start-DscConfiguration -Times 0
    }

    It 'Refuses <Case> artifacts without applying any configuration' -ForEach @(
        @{ Case = 'missing'; Files = @() }
        @{ Case = 'multiple'; Files = @('localhost.mof','another.mof') }
        @{ Case = 'metadata-only'; Files = @('localhost.meta.mof') }
    ) {
        foreach ($file in $Files) { 'configuration' | Set-Content -LiteralPath (Join-Path $directory $file) }
        { & $scriptPath -Path $directory } | Should -Throw '*exactly one configuration MOF*'
        Should -Invoke New-CimSession -Times 0
        Should -Invoke Start-DscConfiguration -Times 0
    }

    It 'Propagates a DSC failure and still closes the local session' {
        'configuration' | Set-Content -LiteralPath (Join-Path $directory 'localhost.mof')
        Mock Start-DscConfiguration { throw 'Synthetic resource failure' }
        { & $scriptPath -Path $directory -Wait -Force } | Should -Throw '*Synthetic resource failure*'
        Should -Invoke Start-DscConfiguration -Times 1 -Exactly
        Should -Invoke Remove-CimSession -Times 1 -Exactly
    }

    It 'Does not apply configuration when session creation fails' {
        'configuration' | Set-Content -LiteralPath (Join-Path $directory 'localhost.mof')
        Mock New-CimSession { throw 'Synthetic local CIM failure' }
        { & $scriptPath -Path $directory } | Should -Throw '*Synthetic local CIM failure*'
        Should -Invoke Start-DscConfiguration -Times 0
        Should -Invoke Remove-CimSession -Times 0
    }

    It 'Surfaces session cleanup failure without hiding the original deployment error' {
        'configuration' | Set-Content -LiteralPath (Join-Path $directory 'localhost.mof')
        Mock Start-DscConfiguration { throw 'Synthetic resource failure' }
        Mock Remove-CimSession { throw 'Synthetic cleanup failure' }
        Mock Write-Warning {}
        { & $scriptPath -Path $directory } | Should -Throw '*Synthetic resource failure*'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Synthetic cleanup failure*' }
    }
}

Describe 'Two-digit local worker aliases' {
    BeforeAll {
        function New-IdentityTestScript {
            param([string]$Worker)
            # Substitute immutable platform values only in this test copy, not through production override parameters.
            $content = (Get-Content -LiteralPath $scriptPath -Raw).Replace('[Environment]::MachineName', "'$Worker'")
            $content = $content.Replace('[IO.Path]::GetTempPath()', "'$($temporaryRoot.Replace("'", "''"))'")
            $content | Set-Content -LiteralPath $identityScript
            return $identityScript
        }
    }

    BeforeEach {
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $temporaryRoot = Join-Path $directory 'temporary'
        $artifactDirectory = Join-Path $directory 'artifact'
        New-Item -ItemType Directory -Path $temporaryRoot, $artifactDirectory | Out-Null
        $identityScript = Join-Path $directory 'identity-test.ps1'
        $previousEnvironment = $env:BUILDENVIRONMENT
        $env:BUILDENVIRONMENT = 'Prod'
        $observation = @{}
        Mock New-CimSessionOption { 'dcom-options' }
        Mock New-CimSession { [pscustomobject]@{ Id = 'local-session' } }
        Mock Start-DscConfiguration {
            $observation.Mofs = @(Get-ChildItem -LiteralPath $Path -Filter '*.mof')
            $observation.Content = [IO.File]::ReadAllBytes($observation.Mofs[0].FullName)
        }
        Mock Remove-CimSession {}
        Mock Write-Host {}
        Mock Write-Warning {}
    }

    AfterEach {
        $env:BUILDENVIRONMENT = $previousEnvironment
    }

    It 'Accepts <Target> on <Worker> only through a temporary localhost copy' -ForEach @(
        @{ Target = 'LcmDSCProd'; Worker = 'LcmDSC79Prod'; Environment = 'Prod' }
        @{ Target = 'LcmDSC79Prod'; Worker = 'LcmDSCProd'; Environment = 'Prod' }
        @{ Target = 'LcmDSC79Prod'; Worker = 'LcmDSC80Prod'; Environment = 'Prod' }
        @{ Target = 'lcmdsctest'; Worker = 'LcmDSC79Test'; Environment = 'tEsT' }
        @{ Target = 'LcmDSCDev'; Worker = 'LcmDSC01Dev'; Environment = 'Dev' }
    ) {
        $env:BUILDENVIRONMENT = $Environment
        $testScript = New-IdentityTestScript -Worker $Worker
        $mofPath = Join-Path $artifactDirectory "$Target.mof"
        $bytes = [byte[]]@(255,254,99,0,111,0,110,0,102,0)
        [IO.File]::WriteAllBytes($mofPath, $bytes)
        $hash = (Get-FileHash $mofPath).Hash
        & $testScript -Path $artifactDirectory -Wait -Force

        Should -Invoke New-CimSessionOption -Times 0
        Should -Invoke New-CimSession -Times 1 -Exactly -ParameterFilter { -not $ComputerName -and -not $SessionOption }
        Should -Invoke Start-DscConfiguration -Times 1 -Exactly -ParameterFilter {
            $Path -ne $artifactDirectory -and $CimSession.Id -eq 'local-session' -and $Wait -and $Force
        }
        $observation.Mofs.Count | Should -Be 1
        $observation.Mofs[0].Name | Should -BeExactly 'localhost.mof'
        $observation.Content | Should -Be $bytes
        (Get-FileHash $mofPath).Hash | Should -Be $hash
        @(Get-ChildItem -LiteralPath $temporaryRoot -Force).Count | Should -Be 0
        Should -Invoke Remove-CimSession -Times 1 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Accepting two-digit worker alias*' }
    }

    It 'Rejects alias <Target> on <Worker> with environment <Environment>' -ForEach @(
        @{ Target = 'LcmOtherProd'; Worker = 'LcmDSC79Prod'; Environment = 'Prod' }
        @{ Target = 'LcmDSCTest'; Worker = 'LcmDSC79Prod'; Environment = 'Prod' }
        @{ Target = 'LcmDSCProd'; Worker = 'LcmDSC79Prod'; Environment = 'Test' }
        @{ Target = 'LcmDSCProd'; Worker = 'LcmDSC79Prod'; Environment = '' }
        @{ Target = 'LcmDSCProd'; Worker = 'LcmDSC7Prod'; Environment = 'Prod' }
        @{ Target = 'LcmDSCProd'; Worker = 'LcmDSC179Prod'; Environment = 'Prod' }
        @{ Target = 'OtherDSCProd'; Worker = 'LcmDSC79Prod'; Environment = 'Prod' }
        @{ Target = 'LcmDSCProd.example'; Worker = 'LcmDSC79Prod'; Environment = 'Prod' }
    ) {
        $env:BUILDENVIRONMENT = $Environment
        $testScript = New-IdentityTestScript -Worker $Worker
        'configuration' | Set-Content -LiteralPath (Join-Path $artifactDirectory "$Target.mof")
        { & $testScript -Path $artifactDirectory -Wait } | Should -Throw '*does not match worker*'
        Should -Invoke New-CimSession -Times 0
        Should -Invoke Start-DscConfiguration -Times 0
        @(Get-ChildItem -LiteralPath $temporaryRoot -Force).Count | Should -Be 0
    }

    It 'Requires synchronous deployment before creating temporary artifacts' {
        $testScript = New-IdentityTestScript -Worker 'LcmDSC79Prod'
        'configuration' | Set-Content -LiteralPath (Join-Path $artifactDirectory 'LcmDSCProd.mof')
        { & $testScript -Path $artifactDirectory } | Should -Throw '*requires -Wait*'
        Should -Invoke New-CimSession -Times 0
        @(Get-ChildItem -LiteralPath $temporaryRoot -Force).Count | Should -Be 0
    }

    It 'Cleans temporary MOFs when <Failure> fails without hiding that failure' -ForEach @(
        @{ Failure = 'session' }, @{ Failure = 'deployment' }, @{ Failure = 'deployment-and-session-cleanup' }
    ) {
        $testScript = New-IdentityTestScript -Worker 'LcmDSC79Prod'
        $mofPath = Join-Path $artifactDirectory 'LcmDSCProd.mof'
        'configuration' | Set-Content -LiteralPath $mofPath
        if ($Failure -eq 'session') {
            Mock New-CimSession { throw 'Synthetic primary failure' }
        }
        else {
            Mock Start-DscConfiguration { throw 'Synthetic primary failure' }
        }
        if ($Failure -eq 'deployment-and-session-cleanup') {
            Mock Remove-CimSession { throw 'Synthetic cleanup failure' }
        }
        { & $testScript -Path $artifactDirectory -Wait } | Should -Throw '*Synthetic primary failure*'
        @(Get-ChildItem -LiteralPath $temporaryRoot -Force).Count | Should -Be 0
        Test-Path -LiteralPath $mofPath | Should -BeTrue
        if ($Failure -eq 'deployment-and-session-cleanup') {
            Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Synthetic cleanup failure*' }
        }
    }

    It 'Surfaces temporary-file cleanup failures without hiding a deployment error' {
        $testScript = New-IdentityTestScript -Worker 'LcmDSC79Prod'
        'configuration' | Set-Content -LiteralPath (Join-Path $artifactDirectory 'LcmDSCProd.mof')
        Mock Start-DscConfiguration { throw 'Synthetic primary failure' }
        Mock Remove-Item { throw 'Synthetic file cleanup failure' }
        { & $testScript -Path $artifactDirectory -Wait } | Should -Throw '*Synthetic primary failure*'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Could not remove temporary DSC MOF*Synthetic file cleanup failure*' }
    }
}

Describe 'Legacy local DSC task adaptation' {
    BeforeAll {
        $original = @'
task StartDscConfiguration {
    # owner setup remains
    try {
        Start-DscConfiguration -Path "$mofOutputDirectory\$environment" -Wait -Force -Verbose -ErrorAction Stop
    }
    catch {
        Start-Sleep -Seconds 30
        Start-DscConfiguration -Path "$mofOutputDirectory\$environment" -Wait -Force -Verbose -ErrorAction Stop
    }
}
task StartExistingDscConfiguration {
    Start-DscConfiguration -UseExisting -Wait -Verbose -ErrorAction Stop
}
'@
    }

    It 'Adapts only the push calls and preserves retry/reapply behavior and <Ending> line endings' -ForEach @(
        @{ Ending = 'LF'; Newline = "`n" }, @{ Ending = 'CRLF'; Newline = "`r`n" }
    ) {
        $inputText = $original.Replace("`r`n","`n").Replace("`n",$Newline)
        $result = ConvertTo-M365DscLocalDeploymentTasks -Content $inputText
        ([regex]::Matches($result,[regex]::Escape('pipelines\scripts\Start-LocalDscConfiguration.ps1'))).Count | Should -Be 2
        $result | Should -Match '# owner setup remains'
        $result | Should -Match 'Start-Sleep -Seconds 30'
        $result | Should -Match 'Start-DscConfiguration -UseExisting -Wait -Verbose -ErrorAction Stop'
        (ConvertTo-M365DscLocalDeploymentTasks -Content $result) | Should -BeExactly $result
        if ($Ending -eq 'CRLF') { $result.Replace("`r`n",'') | Should -Not -Match "`n" }
    }

    It 'Refuses custom transport parameters rather than replacing them' {
        { ConvertTo-M365DscLocalDeploymentTasks -Content $original.Replace('-Wait -Force','-ComputerName remote -Wait -Force') } |
            Should -Throw '*custom parameters*'
    }

    It 'Refuses missing or ambiguous deployment tasks' {
        { ConvertTo-M365DscLocalDeploymentTasks -Content 'task Other {}' } | Should -Throw '*exactly one*'
        { ConvertTo-M365DscLocalDeploymentTasks -Content ($original + "`n" + $original) } | Should -Throw '*exactly one*'
    }
}
