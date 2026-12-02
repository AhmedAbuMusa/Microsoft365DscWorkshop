task InitLab {

    $requiredModuleVersions = Import-PowerShellDataFile -Path (Join-Path -Path $ProjectPath -ChildPath 'RequiredModules.psd1')
    $exchangeOnlineManagementVersion = $requiredModuleVersions['ExchangeOnlineManagement']
    if ($exchangeOnlineManagementVersion -is [hashtable])
    {
        $exchangeOnlineManagementVersion = $exchangeOnlineManagementVersion.Version
    }

    if (-not $exchangeOnlineManagementVersion -or $exchangeOnlineManagementVersion -eq 'latest')
    {
        throw "Module 'ExchangeOnlineManagement' must have an explicit version in RequiredModules.psd1."
    }

    #workaround for https://github.com/microsoftgraph/msgraph-sdk-powershell/issues/3331
    $dummyCred = [pscredential]::new('dummy', ('123' | ConvertTo-SecureString -AsPlainText -Force))
    Import-Module -Name ExchangeOnlineManagement -RequiredVersion $exchangeOnlineManagementVersion -ErrorAction Stop
    try
    {
        Connect-ExchangeOnline -UserPrincipalName dummy@contoso.com -Credential $dummyCred -ErrorAction Ignore | Out-Null
    }
    catch
    {
        # Exception is expected
    }

    foreach ($runtimeModule in 'WorkloadKeyVault', 'PipelineCredentials', 'DscRuntime')
    {
        $runtimeModulePath = Join-Path $ProjectPath "pipelines\scripts\$runtimeModule.psm1"
        Write-Host "Importing workload module '$runtimeModule' from '$runtimeModulePath'." -ForegroundColor Yellow
        Import-Module -Name $runtimeModulePath -Force -ErrorAction Stop
    }

    if ($PSVersionTable.PSEdition -eq 'Core')
    {
        Write-Host "Importing module 'MofConvert' from path '$ProjectPath\export\MofConvert.psm1'." -ForegroundColor Yellow
        Import-Module -Name $ProjectPath\export\MofConvert.psm1 -Force
    }
    else
    {
        Write-Host "The module 'MofConvert.psm1' cannot be loaded on Windows PowerShell."
    }

    Write-Host ''

    $modulesToImport = @(
        'ExchangeOnlineManagement',
        'Az.Accounts',
        'Az.Resources',
        'Az.Compute',
        'Az.ManagedServiceIdentity',
        'Microsoft365DSC'
    )

    foreach ($moduleToImport in $modulesToImport)
    {
        $moduleVersion = $requiredModuleVersions[$moduleToImport]
        if ($moduleVersion -is [hashtable])
        {
            $moduleVersion = $moduleVersion.Version
        }

        if (-not $moduleVersion -or $moduleVersion -eq 'latest')
        {
            throw "Module '$moduleToImport' must have an explicit version in RequiredModules.psd1."
        }

        $module = Import-Module -Name $moduleToImport -RequiredVersion $moduleVersion -PassThru -ErrorAction Stop
        Write-Host "'$module' pinned module version $($module.Version) is imported." -ForegroundColor Yellow

    }

}
