[CmdletBinding()]
param(
    [Parameter()][string]$PipelineBranch,
    [Parameter()][ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string[]]$EnvironmentName
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\InteractiveInput.ps1"
. "$PSScriptRoot\PipelineRuns.ps1"
Import-Module VSTeam -RequiredVersion '7.15.2' -ErrorAction Stop
Import-Module "$PSScriptRoot\AzHelpers.psm1" -Force -ErrorAction Stop
$datum = New-DatumStructure -DefinitionFile "$PSScriptRoot\..\..\source\Datum.yml"
$configuredEnvironments = @($datum.Global.Azure.Environments.Keys | ForEach-Object { [string]$_ })
if ($configuredEnvironments.Count -eq 0)
{
    throw 'Configure at least one environment in Azure.yml before validating pipeline YAML.'
}
if (-not $EnvironmentName) { $EnvironmentName = $configuredEnvironments }
$unknownEnvironments = @($EnvironmentName | Where-Object { $_ -notin $configuredEnvironments })
if ($unknownEnvironments.Count)
{
    throw "Unknown environments: $($unknownEnvironments -join ', '). Available configured environments: $($configuredEnvironments -join ', '). No YAML previews were requested."
}
$datum = Get-M365DscProjectSecrets -Datum $datum -CredentialType personal-access-token
$settings = $datum.Global.ProjectSettings
Set-VSTeamAccount -Account "https://dev.azure.com/$($settings.OrganizationName)" `
    -PersonalAccessToken $settings.PersonalAccessToken -ErrorAction Stop
$pipelineNames = @('build', 'export', 'push', 'reapply', 'test', 'deltaReport')
$pipelines = @(Get-M365DscPipelineRunDefinition -Settings $settings -PipelineNames $pipelineNames)
$PipelineBranch = Select-M365DscPipelineRunBranch -Settings $settings `
    -RepositoryId $pipelines[0].repository.id -RequestedBranch $PipelineBranch
foreach ($name in $pipelineNames)
{
    $pipeline = @($pipelines | Where-Object name -EQ "M365DSC $name")
    if ($pipeline.Count -ne 1) { throw "Exactly one pipeline 'M365DSC $name' is required for YAML validation." }
    $selections = @(@{ environments = ConvertTo-Json -InputObject @($EnvironmentName) -Compress })
    if ($name -eq 'deltaReport') { $selections = @(@{}) }
    else
    {
        foreach ($environment in $EnvironmentName)
        {
            $selections += @{ environments = ConvertTo-Json -InputObject @($environment) -Compress }
        }
    }
    foreach ($selection in $selections)
    {
        $body = @{
            previewRun = $true
            templateParameters = $selection
            resources = @{ repositories = @{ self = @{ refName = "refs/heads/$PipelineBranch" } } }
        } | ConvertTo-Json -Depth 10 -Compress
        if ($PSBoundParameters['Verbose'])
        {
            Write-Host "[YAML preview request] Pipeline: M365DSC $name; JSON body: $body"
        }
        $preview = Invoke-VSTeamRequest -Area pipelines -Id "$($pipeline[0].id)/preview" -Version 7.1 `
            -ProjectName $settings.ProjectName -Method Post -ContentType 'application/json' -Body $body `
            -Verbose:([bool]$PSBoundParameters['Verbose'])
        if ([string]::IsNullOrWhiteSpace($preview.finalYaml))
        {
            throw "Azure DevOps did not return compiled YAML for 'M365DSC $name' on '$PipelineBranch'."
        }
    }
    Write-Host "[YAML preview] Azure DevOps compiled 'M365DSC $name' for all selected environments and individual environment selections. No run was queued."
}
