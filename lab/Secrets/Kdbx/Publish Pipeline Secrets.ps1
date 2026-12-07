[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string[]]$EnvironmentName,
    [int[]]$TrustedPipelineId,
    [switch]$IncludeLcmCertificate,
    $Datum
)

$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Store.psm1" -Force -ErrorAction Stop
Import-Module "$PSScriptRoot\PipelinePublisher.psm1" -Force -ErrorAction Stop
if (-not $Datum)
{
    if (-not (Get-Module -Name Datum))
    {
        Import-Module Datum -ErrorAction Stop
    }
    $Datum = New-DatumStructure -DefinitionFile "$PSScriptRoot\..\..\..\source\Datum.yml"
}
foreach ($name in $EnvironmentName)
{
    Publish-M365DscKdbxPipelineSecrets -Datum $Datum -EnvironmentName $name `
        -TrustedPipelineId $TrustedPipelineId -IncludeLcmCertificate:$IncludeLcmCertificate
}
