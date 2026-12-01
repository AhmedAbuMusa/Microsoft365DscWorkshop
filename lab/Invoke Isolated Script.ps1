[CmdletBinding()]
param (
    [Parameter(Mandatory)]
    [string]$ScriptPath,

    [Parameter()]
    [hashtable]$Arguments = @{}
)

$powerShell = Get-Command -Name pwsh -CommandType Application -ErrorAction Stop
$payload = @{
    ScriptPath = (Resolve-Path -LiteralPath $ScriptPath -ErrorAction Stop).Path
    Arguments = $Arguments
} | ConvertTo-Json -Depth 5 -Compress
$encodedPayload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload))
$command = @'
$ErrorActionPreference = 'Stop'
try
{
    $payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD__')) |
        ConvertFrom-Json -AsHashtable -ErrorAction Stop
    $arguments = $payload.Arguments
    $arguments.InIsolatedProcess = $true
    & $payload.ScriptPath @arguments
    exit 0
}
catch
{
    Write-Error -ErrorRecord $_ -ErrorAction Continue
    exit 1
}
'@
$command = $command.Replace('__PAYLOAD__', $encodedPayload)
$encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
$startInfo = [Diagnostics.ProcessStartInfo]::new($powerShell.Source)
$startInfo.UseShellExecute = $false
$startInfo.WorkingDirectory = (Get-Location).ProviderPath
foreach ($argument in @('-NoLogo', '-NoProfile', '-OutputFormat', 'Text', '-EncodedCommand', $encodedCommand))
{
    $startInfo.ArgumentList.Add($argument)
}

# Inherit the console for secret-store and device-code prompts.
$process = [Diagnostics.Process]::Start($startInfo)
try
{
    $process.WaitForExit()
    if ($process.ExitCode -ne 0)
    {
        throw "Isolated script '$ScriptPath' failed with exit code $($process.ExitCode). See the child process error above."
    }
}
finally
{
    $process.Dispose()
}
