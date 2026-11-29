[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PipelineBranch,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z][A-Za-z0-9_]*$')][string[]]$EnvironmentName
)

$ErrorActionPreference = 'Stop'
Import-Module VSTeam -RequiredVersion '7.15.2' -ErrorAction Stop
Import-Module "$PSScriptRoot\AzHelpers.psm1" -Force -ErrorAction Stop
$datum = New-DatumStructure -DefinitionFile "$PSScriptRoot\..\..\source\Datum.yml"
Get-M365DscProjectSecrets -Datum $datum -CredentialType personal-access-token | Out-Null
$settings = $datum.Global.ProjectSettings
Set-VSTeamAccount -Account "https://dev.azure.com/$($settings.OrganizationName)" `
    -PersonalAccessToken $settings.PersonalAccessToken -ErrorAction Stop
$pipelines = @((Invoke-VSTeamRequest -Area pipelines -Version 7.1 -Method Get -ProjectName $settings.ProjectName).value)
foreach ($name in 'build', 'export', 'push', 'reapply', 'test', 'deltaReport')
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
