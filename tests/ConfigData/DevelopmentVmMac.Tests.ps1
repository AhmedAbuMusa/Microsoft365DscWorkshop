BeforeAll {
    $root = (Resolve-Path "$PSScriptRoot\..\..").Path
    . (Join-Path $root 'lab\Azure\DevelopmentVm.ps1')
    $scriptPath = Join-Path $root 'lab\macos\Start-DevelopmentVm.sh'
    $bash = if ($IsWindows) { 'C:\Program Files\Git\bin\bash.exe' } else { (Get-Command bash -ErrorAction Stop).Source }
    if (-not (Test-Path -LiteralPath $bash)) { throw 'Bash is required to exercise the Mac development launcher.' }
    $bashScriptPath = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $scriptPath).Trim() } else { $scriptPath }
    $originalPath = $env:PATH
    $originalHome = $env:HOME
    $originalCapture = $env:M365_TEST_CAPTURE
    $originalKeyMode = $env:M365_TEST_KEY_MODE
    $originalRemoteFail = $env:M365_TEST_REMOTE_FAIL
    $originalControlPath = $env:M365DSC_SSH_CONTROL_PATH
    $originalSshLog = $env:M365_TEST_SSH_LOG
    $originalDetailsFail = $env:M365_TEST_DETAILS_FAIL
    $originalScpCapture = $env:M365_TEST_SCP_CAPTURE
    $originalPwshCapture = $env:M365_TEST_PWSH_CAPTURE
    $originalCopyExit = $env:M365_TEST_COPY_EXIT
}

AfterAll {
    $env:PATH = $originalPath
    $env:HOME = $originalHome
    $env:M365_TEST_CAPTURE = $originalCapture
    $env:M365_TEST_KEY_MODE = $originalKeyMode
    $env:M365_TEST_REMOTE_FAIL = $originalRemoteFail
    $env:M365DSC_SSH_CONTROL_PATH = $originalControlPath
    $env:M365_TEST_SSH_LOG = $originalSshLog
    $env:M365_TEST_DETAILS_FAIL = $originalDetailsFail
    $env:M365_TEST_SCP_CAPTURE = $originalScpCapture
    $env:M365_TEST_PWSH_CAPTURE = $originalPwshCapture
    $env:M365_TEST_COPY_EXIT = $originalCopyExit
}

Describe 'Generated Mac command block' {
    BeforeEach {
        $blockRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bin = Join-Path $blockRoot 'bin'
        $homePath = Join-Path $blockRoot 'home'
        $null = New-Item -ItemType Directory -Path $bin, $homePath -Force
        $scpScript = @(
            '#!/bin/sh'
            'printf ''%s\n'' "$@" > "$M365_TEST_SCP_CAPTURE"'
            'exit "${M365_TEST_COPY_EXIT:-0}"'
        ) -join "`n"
        $pwshScript = @(
            '#!/bin/sh'
            'printf ''%s\n'' "$@" > "$M365_TEST_PWSH_CAPTURE"'
        ) -join "`n"
        [IO.File]::WriteAllText((Join-Path $bin 'scp'), "$scpScript`n", [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $bin 'pwsh'), "$pwshScript`n", [Text.UTF8Encoding]::new($false))
        $binForBash = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $bin).Trim() } else { $bin }
        $env:HOME = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $homePath).Trim() } else { $homePath }
        & $bash -c 'chmod 700 "$1/scp" "$1/pwsh"' -- $binForBash
        if ($LASTEXITCODE -ne 0) { throw 'Unable to prepare command-block test fixtures.' }
        $scpCapture = Join-Path $blockRoot 'scp.txt'
        $pwshCapture = Join-Path $blockRoot 'pwsh.txt'
        $env:M365_TEST_SCP_CAPTURE = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $scpCapture).Trim() } else { $scpCapture }
        $env:M365_TEST_PWSH_CAPTURE = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $pwshCapture).Trim() } else { $pwshCapture }
        $env:M365_TEST_COPY_EXIT = '0'
    }

    It 'Runs the entire block with an inferred host and a checkout containing spaces and quotes' {
        $checkout = "C:\Operator's repo\project"
        $block = Get-M365DscMacLaunchCommand -Root $checkout -Action Repair -SshConnection '192.168.100.10 54321 192.168.100.15 22'
        ([regex]::Matches($block, '192\.168\.100\.15')).Count | Should -Be 1
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash -c "$1"' -- $binForBash $block 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        $scpArguments = @(Get-Content $scpCapture)
        $scpArguments[0] | Should -Be "192.168.100.15:C:/Operator's repo/project/lab/macos/Start-DevelopmentVm.ps1"
        $pwshArguments = @(Get-Content $pwshCapture)
        $pwshArguments | Should -Contain '192.168.100.15'
        $pwshArguments | Should -Contain $checkout
        $pwshArguments[-1] | Should -Be Repair
    }

    It 'Uses an editable host placeholder when SSH context is unavailable or unsuitable' -ForEach @(
        @{ Connection = '' }
        @{ Connection = '192.0.2.1 1234 127.0.0.1 22' }
        @{ Connection = '192.0.2.1 1234 192.168.100.15 2222' }
        @{ Connection = 'invalid' }
    ) {
        $block = Get-M365DscMacLaunchCommand -Root 'C:\repo' -Action Provision -SshConnection $Connection
        ([regex]::Matches($block, '<windows-ssh-host>')).Count | Should -Be 1
    }

    It 'Formats an inferred IPv6 address correctly for scp and SSH' {
        $block = Get-M365DscMacLaunchCommand -Root 'C:\repo' -Action Configure -SshConnection '2001:db8::2 1234 2001:db8::1 22'
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash -c "$1"' -- $binForBash $block 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        @(Get-Content $scpCapture)[0] | Should -Be '[2001:db8::1]:C:/repo/lab/macos/Start-DevelopmentVm.ps1'
        @(Get-Content $pwshCapture) | Should -Contain '2001:db8::1'
    }

    It 'Stops the block when copying the launcher fails' {
        $env:M365_TEST_COPY_EXIT = '3'
        $block = Get-M365DscMacLaunchCommand -Root 'C:\repo' -Action Repair -SshConnection '192.0.2.1 1234 192.168.100.15 22'
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash -c "$1"' -- $binForBash $block 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 3
        Test-Path -LiteralPath $pwshCapture | Should -BeFalse
    }
}

Describe 'Mac PowerShell launcher' {
    BeforeAll {
        $powerShellLauncher = Join-Path $root 'lab\macos\Start-DevelopmentVm.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($powerShellLauncher, [ref]$null, [ref]$null)
        $function = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-M365DscMacDevelopmentVm'
        }, $true)
        . ([scriptblock]::Create($function.Extent.Text))
        function ssh {}
        function sh {}
        function chmod {}
        $savedLastExitCode = $global:LASTEXITCODE
    }
    AfterAll { $global:LASTEXITCODE = $savedLastExitCode }
    BeforeEach {
        $state = @{}
        $env:M365DSC_SSH_CONTROL_PATH = $null
        Mock Write-Host {}
        Mock chmod { $global:LASTEXITCODE = 0 }
        Mock ssh {
            $global:LASTEXITCODE = 0
            if ($args -ccontains '-M') { $state.ControlPath = $args[2]; return }
            if ($args -ccontains '-O') { return }
            $state.SshArguments = @($args)
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("#!/bin/sh`necho test`n"))
        }
        Mock sh {
            $state.ShellArguments = @($args)
            $state.ScriptContent = [IO.File]::ReadAllText($args[0])
            $state.ChildControlPath = $env:M365DSC_SSH_CONTROL_PATH
            $global:LASTEXITCODE = 0
        }
    }

    It 'Fetches the current shell launcher and forwards action and key arguments' {
        $checkout = "C:\A path\operator's checkout"
        Invoke-M365DscMacDevelopmentVm -WindowsSshHost 'operator@server' -WindowsCheckoutPath $checkout `
            -Action Repair -MacPrivateKeyPath '/Users/test/.ssh/key with space'
        $state.ShellArguments[1] | Should -Be 'operator@server'
        $state.ShellArguments[2] | Should -Be $checkout
        $state.ShellArguments[3] | Should -Be Repair
        $state.ShellArguments[4] | Should -Be '/Users/test/.ssh/key with space'
        $state.ScriptContent | Should -Match '^#!/bin/sh'
        $state.ChildControlPath | Should -Be $state.ControlPath
        $state.SshArguments | Should -Contain $state.ControlPath
        Test-Path -LiteralPath (Split-Path $state.ControlPath -Parent) | Should -BeFalse
        $env:M365DSC_SSH_CONTROL_PATH | Should -BeNullOrEmpty
        Test-Path -LiteralPath $state.ShellArguments[0] | Should -BeFalse
        $remote = $state.SshArguments[-1]
        $remoteCommand = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String(($remote -split ' ')[-1]))
        $encodedPath = [regex]::Match($remoteCommand, "FromBase64String\('([^']+)'\)").Groups[1].Value
        [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encodedPath)) |
            Should -Be "$checkout\lab\macos\Start-DevelopmentVm.sh"
    }

    It 'Retrieves actual script bytes through the encoded Windows PowerShell command' -Skip:(-not $IsWindows) {
        $checkout = Join-Path $TestDrive "operator's checkout"
        $directory = Join-Path $checkout 'lab\macos'
        $null = New-Item -ItemType Directory -Path $directory -Force
        $content = "#!/bin/sh`nprintf test`n"
        [IO.File]::WriteAllText((Join-Path $directory 'Start-DevelopmentVm.sh'), $content)
        Mock ssh {
            if ($args -ccontains '-M' -or $args -ccontains '-O') { $global:LASTEXITCODE = 0; return }
            $encoded = ($args[-1] -split ' ')[-1]
            & (Join-Path $PSHOME 'pwsh.exe') -NoLogo -NoProfile -EncodedCommand $encoded
        }
        Invoke-M365DscMacDevelopmentVm -WindowsSshHost server -WindowsCheckoutPath $checkout -Action Repair
        $state.ScriptContent | Should -BeExactly $content
        $state.ShellArguments[3] | Should -Be Repair
    }

    It 'Stops before executing when the SSH download fails' {
        Mock ssh {
            if ($args -ccontains '-M' -or $args -ccontains '-O') { $global:LASTEXITCODE = 0; return }
            $global:LASTEXITCODE = 1
        }
        { Invoke-M365DscMacDevelopmentVm -WindowsSshHost server -WindowsCheckoutPath 'C:\repo' -Action Provision } |
            Should -Throw '*Could not retrieve*'
        Should -Invoke sh -Times 0
    }

    It 'Rejects invalid launcher data without executing it' {
        Mock ssh {
            $global:LASTEXITCODE = 0
            if ($args -ccontains '-M' -or $args -ccontains '-O') { return }
            'not base64!'
        }
        { Invoke-M365DscMacDevelopmentVm -WindowsSshHost server -WindowsCheckoutPath 'C:\repo' -Action Provision } |
            Should -Throw '*invalid launcher data*'
        Should -Invoke sh -Times 0
    }

    It 'Reports launcher failures and removes its temporary file' {
        Mock sh {
            $state.Temporary = $args[0]
            $global:LASTEXITCODE = 7
        }
        { Invoke-M365DscMacDevelopmentVm -WindowsSshHost server -WindowsCheckoutPath 'C:\repo' -Action Restore } |
            Should -Throw '*exit code 7*'
        Test-Path -LiteralPath $state.Temporary | Should -BeFalse
    }

    It 'Stops and cleans up when the shared SSH connection cannot open' {
        Mock ssh { $state.ControlPath = $args[2]; $global:LASTEXITCODE = 1 }
        { Invoke-M365DscMacDevelopmentVm -WindowsSshHost server -WindowsCheckoutPath 'C:\repo' -Action Provision } |
            Should -Throw '*Could not open the Windows SSH connection*'
        Test-Path -LiteralPath (Split-Path $state.ControlPath -Parent) | Should -BeFalse
        Should -Invoke sh -Times 0
    }

    It 'Rejects malformed host and checkout arguments before connecting' {
        { Invoke-M365DscMacDevelopmentVm -WindowsSshHost '--bad' -WindowsCheckoutPath 'C:\repo' -Action Provision } | Should -Throw '*SSH host*'
        { Invoke-M365DscMacDevelopmentVm -WindowsSshHost server -WindowsCheckoutPath 'relative' -Action Provision } | Should -Throw '*absolute Windows checkout*'
        Should -Invoke ssh -Times 0
    }

    It 'Refuses to run the client launcher on Windows' -Skip:(-not $IsWindows) {
        { & $powerShellLauncher -WindowsSshHost server -WindowsCheckoutPath 'C:\repo' } | Should -Throw '*on the Mac client*'
    }
}

Describe 'Mac development VM launcher' {
    BeforeEach {
        $testRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $bin = Join-Path $testRoot 'bin'
        $homePath = Join-Path $testRoot 'home'
        $null = New-Item -ItemType Directory -Path $bin, $homePath -Force
        $keygen = @'
#!/bin/sh
if [ "$1" = "-t" ]; then
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "-f" ]; then shift; key=$1; break; fi
    shift
  done
  printf '%s\n' 'TEST-PRIVATE-KEY-MARKER' > "$key"
  printf '%s\n' 'ssh-ed25519 TESTPUBLICKEY mac' > "$key.pub"
elif [ "$1" = "-y" ] && [ "${2:-}" = "-P" ]; then
  [ "${M365_TEST_KEY_MODE:-protected}" = unprotected ]
elif [ "$1" = "-y" ]; then
  if [ "${M365_TEST_KEY_MODE:-protected}" = mismatch ]; then
    printf '%s\n' 'ssh-ed25519 OTHERKEY mac'
  else
    printf '%s\n' 'ssh-ed25519 TESTPUBLICKEY mac'
  fi
else
  exit 1
fi
'@
        $ssh = @'
#!/bin/sh
printf '%s\n' "$*" >> "$M365_TEST_SSH_LOG"
if [ "$1" = "-M" ] || [ "$1" = "-S" ]; then exit 0; fi
if [ "$1" = "-T" ]; then
  if [ "${M365_TEST_DETAILS_FAIL:-0}" = 1 ]; then exit 1; fi
  printf '%s\n' "${M365_TEST_PRIVATE_IP:-10.250.0.4}"
  exit 0
fi
printf '%s\n' "$@" > "$M365_TEST_CAPTURE"
if [ "${M365_TEST_REMOTE_FAIL:-0}" = 1 ]; then exit 1; fi
'@
        [IO.File]::WriteAllText((Join-Path $bin 'ssh-keygen'), $keygen.Replace("`r`n", "`n"), [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $bin 'ssh'), $ssh.Replace("`r`n", "`n"), [Text.UTF8Encoding]::new($false))
        $binForBash = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $bin).Trim() } else { $bin }
        $homeForBash = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $homePath).Trim() } else { $homePath }
        & $bash -c 'chmod 700 "$1/ssh" "$1/ssh-keygen"' -- $binForBash
        if ($LASTEXITCODE -ne 0) { throw 'Unable to prepare shell test fixtures.' }
        $env:PATH = "$bin$([IO.Path]::PathSeparator)$originalPath"
        $env:HOME = $homeForBash
        $capture = Join-Path $testRoot 'ssh-arguments.txt'
        $env:M365_TEST_CAPTURE = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $capture).Trim() } else { $capture }
        $env:M365_TEST_KEY_MODE = 'protected'
        $env:M365_TEST_REMOTE_FAIL = '0'
        $env:M365DSC_SSH_CONTROL_PATH = $null
        $env:M365_TEST_DETAILS_FAIL = '0'
        $sshLog = Join-Path $testRoot 'ssh-log.txt'
        $env:M365_TEST_SSH_LOG = if ($IsWindows) { (& $bash -c 'cygpath -u "$1"' -- $sshLog).Trim() } else { $sshLog }
    }

    It 'Creates the key locally and passes only the public key to the remote provision action' {
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'operator@server' 'C:\A path\project' 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0
        Test-Path (Join-Path $homePath '.ssh\m365dsc-development-ed25519') | Should -BeTrue
        $arguments = @(Get-Content $capture)
        $arguments | Should -Contain 'operator@server'
        $arguments | Should -Contain '-S'
        @((Get-Content $sshLog) | Where-Object { $_ -like '-M *' }) | Should -HaveCount 1
        @((Get-Content $sshLog) | Where-Object { $_ -like '-S * -O exit *' }) | Should -HaveCount 1
        $encodedCommand = ($arguments[-1] -split ' ')[-1]
        $command = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encodedCommand))
        $command | Should -Match "-Action 'Provision'"
        $command | Should -Not -Match 'TEST-PRIVATE-KEY-MARKER'
        $encodedValues = [regex]::Matches($command, "FromBase64String\('([^']+)'\)")
        [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encodedValues[0].Groups[1].Value)) |
            Should -Be 'C:\A path\project'
        [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encodedValues[1].Groups[1].Value)) |
            Should -Be 'ssh-ed25519 TESTPUBLICKEY'
        $output | Should -Not -Match 'TEST-PRIVATE-KEY-MARKER'
        $sshConfig = Get-Content (Join-Path $homePath '.ssh\config') -Raw
        $sshConfig | Should -Match '(?m)^Host m365dsc-development$'
        $sshConfig | Should -Match 'HostName 10\.250\.0\.4'
        $sshConfig | Should -Match 'IdentitiesOnly yes'
    }

    It 'Reuses an existing key and forwards the restore action' {
        $sshDirectory = Join-Path $homePath '.ssh'
        $null = New-Item -ItemType Directory -Path $sshDirectory
        Set-Content (Join-Path $sshDirectory 'key') 'TEST-PRIVATE-KEY-MARKER'
        Set-Content (Join-Path $sshDirectory 'key.pub') 'ssh-ed25519 TESTPUBLICKEY existing'
        $key = "$homeForBash/.ssh/key"
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 'Restore' $key 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        (Get-Content (Join-Path $sshDirectory 'key') -Raw).Trim() | Should -Be 'TEST-PRIVATE-KEY-MARKER'
        $encodedCommand = ((Get-Content $capture)[-1] -split ' ')[-1]
        [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encodedCommand)) | Should -Match "-Action 'Restore'"
    }

    It 'Uses an existing key for repair and forwards the repair action' {
        $sshDirectory = Join-Path $homePath '.ssh'
        $null = New-Item -ItemType Directory -Path $sshDirectory
        Set-Content (Join-Path $sshDirectory 'key') 'TEST-PRIVATE-KEY-MARKER'
        Set-Content (Join-Path $sshDirectory 'key.pub') 'ssh-ed25519 TESTPUBLICKEY existing'
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 'Repair' "$homeForBash/.ssh/key" 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        $encodedCommand = ((Get-Content $capture)[-1] -split ' ')[-1]
        [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encodedCommand)) | Should -Match "-Action 'Repair'"
    }

    It 'Does not generate a key for repair' {
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 'Repair' 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Match 'Repair requires the existing Mac key pair'
        Test-Path (Join-Path $homePath '.ssh\m365dsc-development-ed25519') | Should -BeFalse
    }

    It 'Does not print connection instructions when remote SSH fails' {
        $env:M365_TEST_REMOTE_FAIL = '1'
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Not -Match 'After connecting to the VPN'
    }

    It 'Reports a failed details SSH request instead of treating it as an invalid address' {
        $env:M365_TEST_DETAILS_FAIL = '1'
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Match 'Could not retrieve development connection details'
        Test-Path $capture | Should -BeFalse
    }

    It 'Reuses an inherited control connection without opening or closing it' {
        $env:M365DSC_SSH_CONTROL_PATH = '/tmp/inherited-control'
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        $log = @(Get-Content $sshLog)
        @($log | Where-Object { $_ -like '-M *' }) | Should -HaveCount 0
        @($log | Where-Object { $_ -like '* -O exit *' }) | Should -HaveCount 0
        @($log | Where-Object { $_ -like '-T -S /tmp/inherited-control *' }) | Should -HaveCount 1
        @($log | Where-Object { $_ -like '-tt -S /tmp/inherited-control *' }) | Should -HaveCount 1
    }

    It 'Returns a failure exit code from the actual encoded remote command' {
        $remoteRoot = Join-Path $testRoot 'remote'
        $remoteScripts = Join-Path $remoteRoot 'lab\Azure'
        $null = New-Item -ItemType Directory -Path $remoteScripts -Force
        Set-Content (Join-Path $remoteScripts '32 Manage Development VM.ps1') 'throw "Synthetic remote deployment failure"'
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' $remoteRoot 2>&1 | Out-Null
        $encodedCommand = ((Get-Content $capture)[-1] -split ' ')[-1]
        $PSNativeCommandUseErrorActionPreference = $false
        & pwsh -NoLogo -NoProfile -EncodedCommand $encodedCommand 2>&1 | Out-Null
        $LASTEXITCODE | Should -Not -Be 0
    }

    It 'Configures an existing VM only with an existing key and does not request provisioning' {
        $sshDirectory = Join-Path $homePath '.ssh'
        $null = New-Item -ItemType Directory -Path $sshDirectory
        Set-Content (Join-Path $sshDirectory 'key') 'TEST-PRIVATE-KEY-MARKER'
        Set-Content (Join-Path $sshDirectory 'key.pub') 'ssh-ed25519 TESTPUBLICKEY existing'
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 'Configure' "$homeForBash/.ssh/key" 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'does not add or verify a key'
        $encodedCommand = ((Get-Content $capture)[-1] -split ' ')[-1]
        [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encodedCommand)) | Should -Match "-Action 'SshSetup'"
        (Get-Content (Join-Path $sshDirectory 'config') -Raw) | Should -Match 'HostName 10\.250\.0\.4'
    }

    It 'Does not generate a key for configuring an existing VM' {
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 'Configure' 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Match 'does not generate or authorize'
        Test-Path (Join-Path $homePath '.ssh\m365dsc-development-ed25519') | Should -BeFalse
        Test-Path $capture | Should -BeFalse
    }

    It 'Refuses to start SSH for an unprotected private key' {
        $env:M365_TEST_KEY_MODE = 'unprotected'
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Match 'no passphrase'
        Test-Path $capture | Should -BeFalse
    }

    It 'Refuses mismatched keys without overwriting them or starting SSH' {
        $env:M365_TEST_KEY_MODE = 'mismatch'
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Match 'do not match'
        Test-Path $capture | Should -BeFalse
    }

    It 'Refuses an incomplete existing key pair without overwriting it' {
        $directory = Join-Path $homePath '.ssh'
        $null = New-Item -ItemType Directory -Path $directory
        $private = Join-Path $directory 'm365dsc-development-ed25519'
        Set-Content $private 'existing-key'
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Match 'without its counterpart'
        (Get-Content $private -Raw).Trim() | Should -Be 'existing-key'
        Test-Path $capture | Should -BeFalse
    }

    It 'Rejects invalid host and action arguments before generating a key' {
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath '--bad-host' 'C:\repo' 2>&1 | Out-Null
        $LASTEXITCODE | Should -Not -Be 0
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 'Remove' 2>&1 | Out-Null
        $LASTEXITCODE | Should -Not -Be 0
        Test-Path (Join-Path $homePath '.ssh\m365dsc-development-ed25519') | Should -BeFalse
        Test-Path $capture | Should -BeFalse
    }

    It 'Updates only its managed host entry while preserving unrelated SSH configuration' {
        $directory = Join-Path $homePath '.ssh'
        $null = New-Item -ItemType Directory -Path $directory
        $configPath = Join-Path $directory 'config'
        @'
# BEGIN M365DSC DEVELOPMENT
Host m365dsc-development
    HostName 10.1.1.1
# END M365DSC DEVELOPMENT
Host existing-server
    User alice
'@ | Set-Content $configPath
        & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        $content = Get-Content $configPath -Raw
        $content | Should -Match 'HostName 10\.250\.0\.4'
        $content | Should -Match 'Host existing-server'
        $content | Should -Not -Match '10\.1\.1\.1'
        ([regex]::Matches($content, '# BEGIN M365DSC DEVELOPMENT')).Count | Should -Be 1
    }

    It 'Does not overwrite an existing unmanaged host with the same alias: <Line>' -ForEach @(
        @{ Line = 'Host m365dsc-development' }
        @{ Line = 'Host=m365dsc-development' }
    ) {
        $directory = Join-Path $homePath '.ssh'
        $null = New-Item -ItemType Directory -Path $directory
        $configPath = Join-Path $directory 'config'
        $original = "$Line`n    HostName 10.1.1.1`n"
        [IO.File]::WriteAllText($configPath, $original)
        $output = & $bash -c 'export PATH="$1:$PATH"; shift; exec bash "$@"' -- $binForBash $bashScriptPath 'server' 'C:\repo' 2>&1 | Out-String
        $LASTEXITCODE | Should -Not -Be 0
        $output | Should -Match 'conflicting host'
        [IO.File]::ReadAllText($configPath) | Should -BeExactly $original
    }
}
