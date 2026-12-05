. "$PSScriptRoot\DeltaReport.Helpers.ps1"

task NewM365DscDeltaReport {

    $sourceTenant = if ($env:DeltaReportSourceTenant)
    {
        $env:DeltaReportSourceTenant
    }
    else
    {
        Write-Error "The environment variable 'DeltaReportSourceTenant' is not set. Please specify the source tenant for the delta report." -ErrorAction Stop
    }

    $inputDirectory = if ($env:DeltaReportInputDirectory)
    {
        $env:DeltaReportInputDirectory
    }
    else
    {
        Join-Path -Path $OutputDirectory -ChildPath 'Export'
    }

    $reportDirectory = if ($env:DeltaReportOutputDirectory)
    {
        $env:DeltaReportOutputDirectory
    }
    else
    {
        Join-Path -Path $OutputDirectory -ChildPath 'DeltaReport'
    }

    if (-not (Test-Path -Path $inputDirectory))
    {
        Write-Error "The input directory '$inputDirectory' does not exist. Please download the 'TenantConfig-*' artifacts first." -ErrorAction Stop
    }

    Write-Host "Looking for exported tenant configurations in '$inputDirectory'" -ForegroundColor Yellow

    #The export creates '<Tenant>\<DscResource>\M365TenantConfig.ps1', hence the tenant is the grandparent of each configuration file.
    $tenants = @(Get-ChildItem -Path $inputDirectory -Filter *.ps1 -File -Recurse |
        Where-Object { $null -ne $_.Directory.Parent } |
            Group-Object -Property { $_.Directory.Parent.FullName })

    if ($tenants.Count -eq 0)
    {
        Write-Error "Could not find any exported DSC configuration (*.ps1) in '$inputDirectory'." -ErrorAction Stop
    }

    Write-Host "Found $($tenants.Count) tenant(s) in the input directory." -ForegroundColor Yellow

    $stagingDirectory = Join-Path -Path $reportDirectory -ChildPath '_staging'
    if (Test-Path -Path $reportDirectory)
    {
        Remove-Item -Path $reportDirectory -Recurse -Force
    }
    New-Item -Path $stagingDirectory -ItemType Directory -Force | Out-Null

    $mergedConfigurations = @{}

    foreach ($tenant in $tenants)
    {
        $tenantName = Split-Path -Path $tenant.Name -Leaf
        Write-Host "Merging $($tenant.Count) configuration file(s) of tenant '$tenantName'" -ForegroundColor Yellow

        $tenantStagingDirectory = Join-Path -Path $stagingDirectory -ChildPath $tenantName
        New-Item -Path $tenantStagingDirectory -ItemType Directory -Force | Out-Null

        #Join-M365DSCConfiguration merges all configurations of one folder into the base file, so the nested export structure has to be flattened first.
        $baseConfigurationFile = 'M365TenantConfig.ps1'
        $isBaseConfiguration = $true
        foreach ($configurationFile in ($tenant.Group | Sort-Object -Property FullName))
        {
            $targetName = if ($isBaseConfiguration)
            {
                $baseConfigurationFile
            }
            else
            {
                "$($configurationFile.Directory.Name).ps1"
            }
            $isBaseConfiguration = $false

            Copy-Item -Path $configurationFile.FullName -Destination (Join-Path -Path $tenantStagingDirectory -ChildPath $targetName) -Force
        }

        #Join-M365DSCConfiguration returns the merged configuration as a string instead of writing it to disk.
        $mergedConfiguration = Join-M365DSCConfiguration -ConfigurationFile $baseConfigurationFile -ConfigurationPath $tenantStagingDirectory

        if ([System.String]::IsNullOrWhiteSpace($mergedConfiguration))
        {
            Write-Error "Join-M365DSCConfiguration returned an empty configuration for tenant '$tenantName'." -ErrorAction Stop
        }

        $tenantConfigurationPath = Join-Path -Path $reportDirectory -ChildPath "$tenantName.ps1"
        Set-Content -Path $tenantConfigurationPath -Value $mergedConfiguration -Encoding utf8 -Force
        $mergedConfigurations.Add($tenantName, $tenantConfigurationPath)

        Write-Host "    Merged configuration written to '$tenantConfigurationPath'." -ForegroundColor Green
    }

    Remove-Item -Path $stagingDirectory -Recurse -Force

    if (-not $mergedConfigurations.ContainsKey($sourceTenant))
    {
        Write-Error "The source tenant '$sourceTenant' was not found in '$inputDirectory'. Available tenants: $($mergedConfigurations.Keys -join ', ')." -ErrorAction Stop
    }

    $destinationTenants = $mergedConfigurations.Keys | Where-Object { $_ -ne $sourceTenant } | Sort-Object
    if ($destinationTenants.Count -eq 0)
    {
        Write-Error "There is no destination tenant to compare with source tenant '$sourceTenant'. The input directory '$inputDirectory' contains only this tenant." -ErrorAction Stop
    }

    $tenantIdentifierMap = $null
    if ($env:DeltaReportAnonymizeTenantIdentifiers -eq 'true')
    {
        if ($env:M365DSC_CREDENTIAL_DELIVERY -and $env:M365DSC_CREDENTIAL_DELIVERY -ne 'AzureDevOps')
        {
            throw 'Only AzureDevOps credential delivery is supported.'
        }
        if ($env:M365DSC_CREDENTIAL_DELIVERY -eq 'AzureDevOps')
        {
            Import-Module -Name (Join-Path $ProjectPath 'pipelines\scripts\PipelineCredentials.psm1') -Force -ErrorAction Stop
            $publicAzure = Get-Content -LiteralPath (Join-Path $ProjectPath 'source\Global\Azure.yml') -Raw -ErrorAction Stop |
                ConvertFrom-Yaml -ErrorAction Stop
            $publicDatum = @{ Global = @{ Azure = $publicAzure } }
            $tenantIdentifierMap = Get-M365DscPipelineTenantIdentifierMap -Datum $publicDatum -TenantName @($mergedConfigurations.Keys)
            foreach ($tenantName in $mergedConfigurations.Keys)
            {
                if (-not $tenantIdentifierMap.Contains($tenantName))
                {
                    if ($tenantName -eq 'delta-report-test.onmicrosoft.com')
                    {
                        $tenantIdentifierMap[$tenantName] = 'Synthetic'
                        continue
                    }
                    throw "Exported tenant '$tenantName' is not configured in Azure.yml; refusing an incompletely anonymized report."
                }
            }
        }
        elseif ($env:M365DSC_METADATA_PATHS -or $env:M365DSC_METADATA_PATH)
        {
            Import-Module -Name (Join-Path $ProjectPath 'pipelines\scripts\PipelineCredentials.psm1') -Force -ErrorAction Stop
            $metadataPaths = if ($env:M365DSC_METADATA_PATHS)
            {
                $paths = ConvertFrom-Json -InputObject $env:M365DSC_METADATA_PATHS -NoEnumerate -ErrorAction Stop
                if ($paths -isnot [array] -or $paths.Count -eq 0 -or @($paths | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count)
                {
                    throw 'M365DSC_METADATA_PATHS must be a non-empty JSON array of metadata file paths.'
                }
                $paths
            }
            else { @($env:M365DSC_METADATA_PATH) }
            $tenantIdentifierMap = Get-M365DscPipelineTenantIdentifierMap -Path $metadataPaths
            foreach ($tenantName in $mergedConfigurations.Keys)
            {
                if (-not $tenantIdentifierMap.Contains($tenantName))
                {
                    if ($tenantName -eq 'delta-report-test.onmicrosoft.com')
                    {
                        $tenantIdentifierMap[$tenantName] = 'Synthetic'
                        continue
                    }
                    throw "Exported tenant '$tenantName' has no native metadata; refusing to publish an incompletely anonymized report."
                }
            }
        }
        else
        {
            throw 'Kdbx delta anonymization requires AzureDevOps credential delivery, M365DSC_METADATA_PATHS or M365DSC_METADATA_PATH; workers cannot access the KDBX operator database.'
        }
    }

    foreach ($destinationTenant in $destinationTenants)
    {
        $reportSourceName = $sourceTenant
        $reportDestinationName = $destinationTenant
        if ($null -ne $tenantIdentifierMap)
        {
            $reportSourceName = $tenantIdentifierMap[$sourceTenant]
            $reportDestinationName = $tenantIdentifierMap[$destinationTenant]
        }

        $reportPath = Join-Path -Path $reportDirectory -ChildPath "DeltaReport-$reportSourceName-vs-$reportDestinationName.html"
        Write-Host "Creating delta report of '$sourceTenant' against '$destinationTenant'" -ForegroundColor Yellow

        $Parameters = @{
            Source      = $mergedConfigurations[$sourceTenant]
            Destination = $mergedConfigurations[$destinationTenant]
            OutputPath  = $reportPath
            Type        = 'HTML'
            DriftOnly   = $true
        }
        New-M365DSCDeltaReport @Parameters

        if ($null -ne $tenantIdentifierMap)
        {
            Convert-DeltaReportTenantIdentifiers -Path $reportPath -TenantIdentifierMap $tenantIdentifierMap
        }

        Write-Host "    Delta report written to '$reportPath'." -ForegroundColor Green
    }

    if ($null -ne $tenantIdentifierMap -and
        ($env:M365DSC_CREDENTIAL_DELIVERY -eq 'AzureDevOps' -or $env:M365DSC_METADATA_PATHS -or $env:M365DSC_METADATA_PATH))
    {
        # Native anonymized artifacts must not retain the unredacted merge inputs.
        foreach ($configurationPath in $mergedConfigurations.Values)
        {
            Remove-Item -LiteralPath $configurationPath -Force -ErrorAction Stop
        }
    }
}
