[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Path,

    [switch]$Wait,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$localName = [Environment]::MachineName
$mofDirectory = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path
$mofs = @(Get-ChildItem -LiteralPath $mofDirectory -Filter '*.mof' -File -ErrorAction Stop)
if ($mofs.Count -ne 1 -or $mofs[0].Name -like '*.meta.mof')
{
    throw "Local DSC deployment requires exactly one configuration MOF in '$mofDirectory'; found $($mofs.Count). No configuration was applied."
}
$target = $mofs[0].BaseName
$useWorkerAlias = $false
if ($target -ine $localName -and $target -ine 'localhost')
{
    $namePattern = '^(?<stem>Lcm[A-Za-z-]+?)(?:[0-9]{2})?(?<environment>Dev|Test|Prod)$'
    $targetName = [regex]::Match($target, $namePattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $workerName = [regex]::Match($localName, $namePattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $useWorkerAlias = $targetName.Success -and $workerName.Success -and
        $targetName.Groups['stem'].Value -ieq $workerName.Groups['stem'].Value -and
        $targetName.Groups['environment'].Value -ieq $workerName.Groups['environment'].Value -and
        $env:BUILDENVIRONMENT -ieq $workerName.Groups['environment'].Value
    if (-not $useWorkerAlias)
    {
        throw "MOF target '$target' does not match worker '$localName' (agent '$env:AGENT_MACHINENAME', environment '$env:BUILDENVIRONMENT'). Only a two-digit project suffix difference in the same Dev/Test/Prod environment is allowed. Check node naming and agent capabilities. No configuration was applied."
    }
    if (-not $Wait)
    {
        throw 'Two-digit worker alias deployment requires -Wait so its temporary MOF remains available until deployment finishes.'
    }
}
if ($target -ine 'localhost' -and -not $Wait)
{
    throw 'Local CIM deployment of a machine-named MOF requires -Wait so its temporary localhost.mof remains available until deployment finishes.'
}

$session = $null
$stagingDirectory = $null
$stagedMof = $null
try
{
    if ($useWorkerAlias)
    {
        Write-Warning "Accepting two-digit worker alias '$target' for local worker '$localName' in '$env:BUILDENVIRONMENT'. Only a temporary MOF copy will be named localhost for the local CIM session."
    }
    if ($target -ine 'localhost')
    {
        $temporaryPath = Join-Path ([IO.Path]::GetTempPath()) ('M365DscLocal-' + [guid]::NewGuid().ToString('N'))
        $stagingDirectory = (New-Item -Path $temporaryPath -ItemType Directory -ErrorAction Stop).FullName
        $stagedMof = Join-Path $stagingDirectory 'localhost.mof'
        Copy-Item -LiteralPath $mofs[0].FullName -Destination $stagedMof -ErrorAction Stop
        $mofDirectory = $stagingDirectory
    }
    Write-Host "[Deployment] Verified local MOF target '$target' on worker '$localName'; using a hostname-free local CIM session without changing WinRM trust."
    # Naming even localhost selects the addressed DCOM route, which fails to marshal DSC configuration bytes.
    $session = New-CimSession -ErrorAction Stop
    Start-DscConfiguration -Path $mofDirectory -CimSession $session -Wait:$Wait -Force:$Force -ErrorAction Stop
}
finally
{
    if ($null -ne $session)
    {
        try
        {
            Remove-CimSession -CimSession $session -ErrorAction Stop
        }
        catch
        {
            Write-Warning "Could not close the local DSC CIM session: $($_.Exception.Message)"
        }
    }
    if ($stagedMof)
    {
        try
        {
            if (Test-Path -LiteralPath $stagedMof -PathType Leaf -ErrorAction Stop)
            {
                Remove-Item -LiteralPath $stagedMof -Force -ErrorAction Stop
            }
        }
        catch
        {
            Write-Warning "Could not remove temporary DSC MOF '$stagedMof': $($_.Exception.Message)"
        }
    }
    if ($stagingDirectory)
    {
        try
        {
            [IO.Directory]::Delete($stagingDirectory)
        }
        catch
        {
            Write-Warning "Could not remove temporary DSC directory '$stagingDirectory': $($_.Exception.Message)"
        }
    }
}
