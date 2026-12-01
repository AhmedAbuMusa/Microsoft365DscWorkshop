[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName,

    [Parameter(DontShow)]
    [switch]$InIsolatedProcess
)

if (-not $InIsolatedProcess)
{
    & "$PSScriptRoot\..\Invoke Isolated Script.ps1" -ScriptPath $PSCommandPath -Arguments $PSBoundParameters
    return
}

$requiredModulesPath = (Resolve-Path -Path $PSScriptRoot\..\..\output\RequiredModules).Path
$requiredModuleVersions = Import-PowerShellDataFile -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..\RequiredModules.psd1')
$existingModulePaths = $env:PSModulePath -split [System.IO.Path]::PathSeparator |
    Where-Object { $_ -and $_ -ne $requiredModulesPath }
$env:PSModulePath = (@($requiredModulesPath) + $existingModulePaths) -join [System.IO.Path]::PathSeparator

try
{
    Import-Module -Name Az.Accounts -RequiredVersion $requiredModuleVersions['Az.Accounts'] -ErrorAction Stop
    Import-Module -Name Az.Compute -RequiredVersion $requiredModuleVersions['Az.Compute'] -ErrorAction Stop
    Import-Module -Name Az.Resources -RequiredVersion $requiredModuleVersions['Az.Resources'] -ErrorAction Stop
}
catch
{
    throw "Failed to load the pinned Azure PowerShell modules in the isolated process. Verify the restored dependencies in output\RequiredModules. $($_.Exception.Message)"
}

if ($EnvironmentName)
{
    Write-Host "Filtering environments to: $($EnvironmentName -join ', ')" -ForegroundColor Magenta
}

Import-Module -Name $PSScriptRoot\AzHelpers.psm1 -Force
$projectSettings = Get-Content $PSScriptRoot\..\..\source\Global\ProjectSettings.yml | ConvertFrom-Yaml -ErrorAction Stop
$datum = New-DatumStructure -DefinitionFile $PSScriptRoot\..\..\source\Datum.yml
$datum = Get-M365DscProjectConfiguration -Datum $datum
$projectSettings = $datum.Global.ProjectSettings
$selectedEnvironmentNames = @($datum.Global.Azure.Environments.Keys | Where-Object {
        -not $EnvironmentName -or $_ -in $EnvironmentName
    })
Update-M365DscEnvironmentMetadata `
    -Datum $datum `
    -ProjectName $projectSettings.ProjectName `
    -EnvironmentName $selectedEnvironmentNames | Out-Null

foreach ($envName in $datum.Global.Azure.Environments.Keys)
{
    if ($EnvironmentName -and $envName -notin $EnvironmentName)
    {
        Write-Host "Skipping environment '$envName'" -ForegroundColor Yellow
        continue
    }

    $environment = $datum.Global.Azure.Environments.$envName
    Write-M365DscEnvironmentContext -EnvironmentName $envName -TenantName $environment.AzTenantName `
        -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId -KeyVaultName $environment.KeyVaultName `
        -Operation 'Starting worker VMs'

    $param = @{
        TenantId       = $environment.AzTenantId
        TenantName     = $environment.AzTenantName
        SubscriptionId = $environment.AzSubscriptionId
    }

    # 'HasExchangeOnline' is maintained by the user and controls whether Exchange Online is expected.
    $param.SkipExchangeOnline = $environment.HasExchangeOnline -eq $false

    Connect-M365Dsc @param -ErrorAction Stop
    Set-AzContext -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId -ErrorAction Stop | Out-Null

    $vmName = Get-M365DscAgentVmName -ProjectName $projectSettings.ProjectName -EnvironmentName $envName
    $vm = Get-M365DscAgentVm -ProjectName $projectSettings.ProjectName -EnvironmentName $envName -ErrorAction Stop
    if ($null -eq $vm)
    {
        throw "Expected one VM named '$vmName' in subscription '$($environment.AzSubscriptionId)', but none was found."
    }

    Write-Host "Starting VM '$vmName' in resource group '$($vm.ResourceGroupName)' for environment '$envName'." -ForegroundColor Magenta
    if ($vm.PowerState -ne 'VM running')
    {
        Start-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vmName -ErrorAction Stop | Out-Null
    }
    else
    {
        Write-Host "VM '$vmName' is already running."
    }
}
