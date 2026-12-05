task ConfigDataPreparation {

    if ($env:M365DSC_CREDENTIAL_DELIVERY -and $env:M365DSC_CREDENTIAL_DELIVERY -ne 'AzureDevOps')
    {
        throw 'Only AzureDevOps credential delivery is supported.'
    }
    if ($env:M365DSC_CREDENTIAL_DELIVERY -eq 'AzureDevOps')
    {
        if (-not $env:BuildEnvironment)
        {
            throw 'BuildEnvironment is required for native Azure DevOps credential delivery.'
        }
        Import-Module -Name (Join-Path $BuildRoot 'pipelines\scripts\PipelineCredentials.psm1') -Force -ErrorAction Stop
        Get-M365DscPipelineEnvironment -Datum $datum -EnvironmentName $env:BuildEnvironment | Out-Null
    }
    elseif ($env:M365DSC_METADATA_PATH)
    {
        if (-not $env:BuildEnvironment)
        {
            throw 'BuildEnvironment is required with M365DSC_METADATA_PATH.'
        }
        Import-Module -Name (Join-Path $BuildRoot 'pipelines\scripts\PipelineCredentials.psm1') -Force -ErrorAction Stop
        $datum = Update-M365DscDatumFromPipelineMetadata -Datum $datum -Path $env:M365DSC_METADATA_PATH -EnvironmentName $env:BuildEnvironment
    }
    elseif ($env:BuildEnvironment)
    {
        throw 'Operational Kdbx builds require AzureDevOps credential delivery or M365DSC_METADATA_PATH; workers cannot access the KDBX operator database.'
    }

    $global:azBuildParameters = @{}

    foreach ($env in $datum.Global.Azure.Environments.GetEnumerator())
    {
        if ($env:BuildEnvironment -and $env.Name -eq $env:BuildEnvironment -and -not $env.Value.AzTenantId)
        {
            throw "AzureDevOps pipeline credentials did not provide tenant metadata for build environment '$($env.Name)'."
        }

        Write-Build DarkGray "`tAdding Azure environment '$($env.Name)' to build parameters."
        $identities = @($env.Value.Identities | Where-Object { $_.CertificateThumbprint })
        $tenantId = [string]$env.Value.AzTenantId
        if (-not $tenantId)
        {
            $tenantHash = [System.Security.Cryptography.SHA256]::HashData(
                [System.Text.Encoding]::UTF8.GetBytes("Microsoft365DscWorkshopBuildOnly|$($env.Name)|tenant")
            )
            $tenantId = [Guid]::new([byte[]]$tenantHash[0..15]).ToString()
            $identities = foreach ($identityName in 'M365DscLcmApplication', 'M365DscExportApplication')
            {
                $identityHash = [System.Security.Cryptography.SHA256]::HashData(
                    [System.Text.Encoding]::UTF8.GetBytes("Microsoft365DscWorkshopBuildOnly|$($env.Name)|$identityName")
                )
                $thumbprint = [System.Convert]::ToHexString(
                    [System.Security.Cryptography.SHA1]::HashData(
                        [System.Text.Encoding]::UTF8.GetBytes("Microsoft365DscWorkshopBuildOnly|$($env.Name)|$identityName")
                    )
                )
                @{
                    Name                 = $identityName
                    ApplicationId        = [Guid]::new([byte[]]$identityHash[0..15]).ToString()
                    CertificateThumbprint = $thumbprint
                }
            }
        }

        $global:azBuildParameters."$($env.Name)" = @{
            AzTenantId   = $tenantId
            AzTenantName = $env.Value.AzTenantName
            Identities   = $identities
        }

    }

    if ($datum.Global.ProjectSettings.ProjectName -eq '<ProjectName>')
    {
        Write-Host "The ProjectName placeholder will be replaced with 'Microsoft365DscWorkshopDemoTemplate' for the build to work." -ForegroundColor Yellow
        $datum.Global.ProjectSettings.ProjectName = 'Microsoft365DscWorkshopDemoTemplate'
    }
}
