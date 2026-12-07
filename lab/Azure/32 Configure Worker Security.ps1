[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]$EnvironmentName,
    [switch]$ValidateOnly,
    [switch]$AllowDeallocate
)

$ErrorActionPreference = 'Stop'
if ($ValidateOnly -and $AllowDeallocate) { throw 'ValidateOnly cannot be combined with AllowDeallocate.' }
$env:PSModulePath += [IO.Path]::PathSeparator + "$PSScriptRoot\..\..\output\RequiredModules"
Import-Module "$PSScriptRoot\AzHelpers.psm1" -Force -ErrorAction Stop
Import-Module "$PSScriptRoot\WorkerSecurity.psm1" -Force -ErrorAction Stop
$datum = Get-M365DscProjectConfiguration -Datum (New-DatumStructure -DefinitionFile "$PSScriptRoot\..\..\source\Datum.yml")
Update-M365DscEnvironmentMetadata -Datum $datum -ProjectName $datum.Global.ProjectSettings.ProjectName -EnvironmentName $EnvironmentName | Out-Null
$names = @($datum.Global.Azure.Environments.Keys)
if ($EnvironmentName)
{
    if (@($EnvironmentName | Where-Object { $_ -notin $names }).Count) { throw 'An unknown environment was requested.' }
    $names = @($names | Where-Object { $_ -in $EnvironmentName })
}
foreach ($name in $names)
{
    $environment = $datum.Global.Azure.Environments[$name]
    Connect-M365DscEnvironmentContext -TenantName $environment.AzTenantName | Out-Null
    Set-AzContext -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId -ErrorAction Stop | Out-Null
    $vm = Get-M365DscAgentVm -ProjectName $datum.Global.ProjectSettings.ProjectName -EnvironmentName $name
    if (-not $vm) { throw "No configured worker VM was found for '$name'." }
    if ($ValidateOnly) { Test-M365DscWorkerSecurity -VmResourceId $vm.Id }
    elseif ($PSCmdlet.ShouldProcess($vm.Id, 'Deploy worker security controls (logging charges apply)'))
    {
        Initialize-M365DscResourceProvider -SubscriptionId $environment.AzSubscriptionId `
            -ProviderNamespace 'Microsoft.Compute', 'Microsoft.ManagedIdentity', 'Microsoft.Insights', 'Microsoft.OperationalInsights', 'Microsoft.PolicyInsights', 'Microsoft.GuestConfiguration' -ErrorAction Stop
        Set-M365DscWorkerSecurity -VmResourceId $vm.Id -AllowDeallocate:$AllowDeallocate -Confirm:$false
    }
}
