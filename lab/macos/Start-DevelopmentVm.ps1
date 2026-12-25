[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$WindowsSshHost,
    [Parameter(Mandatory)][string]$WindowsCheckoutPath,
    [ValidateSet('Provision','Restore','Repair','Configure')][string]$Action = 'Provision',
    [string]$MacPrivateKeyPath
)

function Invoke-M365DscMacDevelopmentVm
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WindowsSshHost,
        [Parameter(Mandatory)][string]$WindowsCheckoutPath,
        [Parameter(Mandatory)][ValidateSet('Provision','Restore','Repair','Configure')][string]$Action,
        [string]$MacPrivateKeyPath
    )
    if ($WindowsSshHost -notmatch '^[A-Za-z0-9._@:-]+$' -or $WindowsSshHost.StartsWith('-'))
    {
        throw 'Use an SSH host alias or user@hostname without spaces or shell characters.'
    }
    if ($WindowsCheckoutPath -notmatch '^(?:[A-Za-z]:\\|\\\\[^\\]+\\[^\\]+)')
    {
        throw 'WindowsCheckoutPath must be an absolute Windows checkout path.'
    }
    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false
    $remotePath = $WindowsCheckoutPath.TrimEnd('\') + '\lab\macos\Start-DevelopmentVm.sh'
    $encodedPath = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($remotePath))
    $remoteCommand = "`$ErrorActionPreference = 'Stop'; try { `$path = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$encodedPath')); [Console]::Out.Write([Convert]::ToBase64String([IO.File]::ReadAllBytes(`$path))) } catch { [Console]::Error.WriteLine(`$_.Exception.Message); exit 1 }"
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($remoteCommand))
    $controlRoot = if ($IsMacOS) { '/tmp' } else { [IO.Path]::GetTempPath() }
    $controlDirectory = Join-Path $controlRoot ("m365dsc-" + [guid]::NewGuid().ToString('N').Substring(0, 12))
    $controlPath = Join-Path $controlDirectory 'c'
    $previousControlPath = $env:M365DSC_SSH_CONTROL_PATH
    $directoryCreated = $false
    $masterStarted = $false
    $temporary = $null
    try
    {
        $null = New-Item -ItemType Directory -Path $controlDirectory -ErrorAction Stop
        $directoryCreated = $true
        & chmod 700 $controlDirectory
        if ($LASTEXITCODE -ne 0) { throw 'Could not protect the temporary SSH control directory.' }
        Write-Host "Opening one reusable SSH connection to $WindowsSshHost."
        & ssh -M -S $controlPath -o ControlPersist=300 -o ClearAllForwardings=yes `
            -o ServerAliveInterval=30 -o ServerAliveCountMax=6 -fN -- $WindowsSshHost
        if ($LASTEXITCODE -ne 0) { throw "Could not open the Windows SSH connection (exit code $LASTEXITCODE)." }
        $masterStarted = $true
        & ssh -S $controlPath -O check -- $WindowsSshHost
        if ($LASTEXITCODE -ne 0) { throw 'The shared Windows SSH connection is unavailable.' }
        Write-Host "Fetching the current Mac launcher from $WindowsSshHost."
        $encodedScript = @(& ssh -T -S $controlPath -o ClearAllForwardings=yes -- $WindowsSshHost "pwsh -NoLogo -NoProfile -EncodedCommand $encodedCommand") -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "Could not retrieve the Mac launcher from '$WindowsSshHost' (SSH exit code $LASTEXITCODE)." }
        try { $bytes = [Convert]::FromBase64String($encodedScript) }
        catch { throw 'The Windows host returned invalid launcher data. No Mac launcher was executed.' }
        if ($bytes.Length -eq 0) { throw 'The Windows host returned an empty Mac launcher. No Mac launcher was executed.' }

        $temporary = [IO.Path]::GetTempFileName()
        [IO.File]::WriteAllBytes($temporary, $bytes)
        $arguments = @($temporary, $WindowsSshHost, $WindowsCheckoutPath, $Action)
        if ($MacPrivateKeyPath) { $arguments += $MacPrivateKeyPath }
        $env:M365DSC_SSH_CONTROL_PATH = $controlPath
        & sh @arguments
        if ($LASTEXITCODE -ne 0) { throw "The Mac development launcher failed (exit code $LASTEXITCODE)." }
    }
    finally
    {
        $env:M365DSC_SSH_CONTROL_PATH = $previousControlPath
        if ($masterStarted)
        {
            & ssh -S $controlPath -O exit -- $WindowsSshHost
            if ($LASTEXITCODE -ne 0) { Write-Warning 'Could not close the temporary Windows SSH connection cleanly.' }
        }
        if ($temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction Stop }
        if ($directoryCreated)
        {
            if (Test-Path -LiteralPath $controlPath) { Remove-Item -LiteralPath $controlPath -Force -ErrorAction Stop }
            Remove-Item -LiteralPath $controlDirectory -Force -ErrorAction Stop
        }
    }
}

if (-not $IsMacOS)
{
    throw 'Run this PowerShell launcher on the Mac client, not on the Windows provisioning host.'
}
Invoke-M365DscMacDevelopmentVm -WindowsSshHost $WindowsSshHost -WindowsCheckoutPath $WindowsCheckoutPath `
    -Action $Action -MacPrivateKeyPath $MacPrivateKeyPath
