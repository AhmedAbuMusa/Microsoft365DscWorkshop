[CmdletBinding()]
param (
    [Parameter(Mandatory)]
    [string]$ScriptPath,

    [Parameter()]
    [hashtable]$Arguments = @{},

    [Parameter()]
    [string]$WorkingDirectory = (Get-Location).ProviderPath,

    [Parameter()]
    [string]$RequiredModulesPath
)

$powerShell = Get-Command -Name pwsh -CommandType Application -ErrorAction Stop
$payload = @{
    ScriptPath = (Resolve-Path -LiteralPath $ScriptPath -ErrorAction Stop).Path
    Arguments = $Arguments
    InputHelpersPath = Join-Path $PSScriptRoot 'InteractiveInput.ps1'
} | ConvertTo-Json -Depth 5 -Compress
$encodedPayload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload))
$command = @'
$ErrorActionPreference = 'Stop'
try
{
    $payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD__')) |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
    . $payload.InputHelpersPath
    $arguments = $payload.Arguments
    $scriptCommand = Get-Command -Name $payload.ScriptPath -ErrorAction Stop
    if ($scriptCommand.Parameters.ContainsKey('InIsolatedProcess'))
    {
        $arguments.InIsolatedProcess = $true
    }
    & $payload.ScriptPath @arguments
    exit 0
}
catch
{
    if (Test-M365DscInputCancellation -ErrorRecord $_) { exit 130 }
    Write-Error -ErrorRecord $_ -ErrorAction Continue
    exit 1
}
'@
$command = $command.Replace('__PAYLOAD__', $encodedPayload)
$encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
$startInfo = [Diagnostics.ProcessStartInfo]::new($powerShell.Source)
$startInfo.UseShellExecute = $false
$startInfo.WorkingDirectory = (Resolve-Path -LiteralPath $WorkingDirectory -ErrorAction Stop).Path
if ($RequiredModulesPath)
{
    $modulePath = (Resolve-Path -LiteralPath $RequiredModulesPath -ErrorAction Stop).Path
    $startInfo.Environment['PSModulePath'] = $modulePath + [IO.Path]::PathSeparator + $env:PSModulePath
}
foreach ($argument in @('-NoLogo', '-NoProfile', '-OutputFormat', 'Text', '-EncodedCommand', $encodedCommand))
{
    $startInfo.ArgumentList.Add($argument)
}

# Inherit the console for secret-store and device-code prompts.
$process = [Diagnostics.Process]::Start($startInfo)
try
{
    $process.WaitForExit()
    if ($process.ExitCode -eq 130)
    {
        throw [OperationCanceledException]::new('Input cancelled in the isolated process.')
    }
    if ($process.ExitCode -ne 0)
    {
        throw "Isolated script '$ScriptPath' failed with exit code $($process.ExitCode). See the child process error above."
    }
}
finally
{
    $process.Dispose()
}
