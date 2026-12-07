[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string[]]$EnvironmentName,
    [int[]]$TrustedPipelineId,
    [switch]$IncludeLcmCertificate,
    [switch]$GuidanceOnly,
    $Datum
)

$ErrorActionPreference = 'Stop'
if ($GuidanceOnly)
{
    Write-Host 'Native workload credential delivery (guidance only; no secrets read or published).' -ForegroundColor Cyan
    Write-Host 'Use the selected upstream workload documentation to update its existing Azure DevOps secret variables, Secure Files, service connections and certificate identifiers. Do not write plaintext credentials into Git.'
    Write-Host 'With CustomizeWorkload=false, keep the native delivery mechanism unchanged; do not enable customization merely to run the adapted publisher.'
    Write-Host 'After replacement, update all dependent pipelines and worker certificates, validate authentication, and only then retire the exact old Entra credential. This guidance does not perform those actions.' -ForegroundColor Yellow
    return
}
if (-not $Datum)
{
    if (-not (Get-Module -Name Datum))
    {
        Import-Module Datum -ErrorAction Stop
    }
    $Datum = New-DatumStructure -DefinitionFile "$PSScriptRoot\..\..\..\source\Datum.yml"
}
Import-Module powershell-yaml -ErrorAction Stop
. "$PSScriptRoot\..\..\Azure\WorkloadContract.ps1"
if (-not (Test-M365DscWorkloadCustomization -SourceRoot (Resolve-Path "$PSScriptRoot\..\..\..").Path))
{
    throw 'Protected adapted publication requires CustomizeWorkload=true. For an unchanged workload, select pipeline-creds -> guide and update its native credential delivery; no credentials were published.'
}
$names = @($Datum.Global.Azure.Environments.Keys)
if ($EnvironmentName)
{
    if (@($EnvironmentName | Where-Object { $_ -notin $names }).Count) { throw 'An unknown environment was requested; no credentials were published.' }
    $names = @($names | Where-Object { $_ -in $EnvironmentName })
}
if (-not $names.Count) { throw 'No environments are configured; no credentials were published.' }
Import-Module "$PSScriptRoot\Store.psm1" -Force -ErrorAction Stop
Import-Module "$PSScriptRoot\PipelinePublisher.psm1" -Force -ErrorAction Stop
foreach ($name in $names)
{
    Publish-M365DscKdbxPipelineSecrets -Datum $Datum -EnvironmentName $name `
        -TrustedPipelineId $TrustedPipelineId -IncludeLcmCertificate:$IncludeLcmCertificate
}
