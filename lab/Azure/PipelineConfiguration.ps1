. "$PSScriptRoot\WorkloadContract.ps1"

function Sync-M365DscPipelinePublicConfiguration
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$TargetRoot
    )

    $settingsPath = Join-Path $SourceRoot 'source\Global\ProjectSettings.yml'
    $azurePath = Join-Path $SourceRoot 'source\Global\Azure.yml'
    $settings = Get-Content -LiteralPath $settingsPath -Raw -ErrorAction Stop | ConvertFrom-Yaml -ErrorAction Stop
    if ($settings -isnot [Collections.IDictionary] -or
        ($null -ne $settings.BuildAgents -and $settings.BuildAgents -isnot [Collections.IDictionary]))
    {
        throw 'Public ProjectSettings.yml and its BuildAgents entry must contain settings mappings.'
    }
    foreach ($value in $settings.PersonalAccessToken, $settings.BuildAgents.Password)
    {
        if ($value -and [string]$value -notmatch '^<.+>$')
        {
            throw 'Public ProjectSettings.yml must contain credential placeholders, not a PAT or worker password.'
        }
    }
    $azure = Get-Content -LiteralPath $azurePath -Raw -ErrorAction Stop | ConvertFrom-Yaml -ErrorAction Stop
    if ($azure -isnot [Collections.IDictionary] -or
        $azure.Environments -isnot [Collections.IDictionary] -or -not $azure.Environments.Count)
    {
        throw 'Public Azure.yml must contain a non-empty Environments mapping.'
    }
    foreach ($environment in $azure.Environments.Values)
    {
        if ($environment -isnot [System.Collections.IDictionary] -or $environment.Count -ne 4 -or
            @($environment.Keys | Where-Object { $_ -notin 'AzTenantName','HasSharePointOnline','HasExchangeOnline','Identities' }).Count -or
            [string]::IsNullOrWhiteSpace($environment.AzTenantName) -or
            $environment.HasSharePointOnline -isnot [bool] -or $environment.HasExchangeOnline -isnot [bool] -or
            -not $environment.Identities)
        {
            throw 'Public Azure.yml must contain only tenant names, Boolean workload flags and identity names; migrate discovered identifiers into secret storage first.'
        }
        foreach ($identity in $environment.Identities)
        {
            if ($identity -isnot [System.Collections.IDictionary] -or $identity.Count -ne 1 -or
                -not $identity.Contains('Name') -or [string]::IsNullOrWhiteSpace($identity.Name))
            {
                throw 'Public Azure.yml identities must contain only Name, not application IDs, secrets or certificate thumbprints.'
            }
        }
    }
    $contract = Get-M365DscWorkloadContract -RepositoryRoot $TargetRoot
    foreach ($relativePath in 'source', 'source\Global', 'source\Global\ProjectSettings.yml', 'source\Global\Azure.yml')
    {
        $destination = Join-Path $contract.Root $relativePath
        if ((Test-Path -LiteralPath $destination) -and
            ((Get-Item -LiteralPath $destination -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint))
        {
            throw "Workload configuration destination '$destination' cannot traverse symbolic links or junctions."
        }
    }
    if (-not $contract.IsLegacy)
    {
        if ([string]::IsNullOrWhiteSpace([string]$settings.ProjectName) -or [string]$settings.ProjectName -match '^<.+>$')
        {
            throw 'A configured ProjectName is required for workload contract v1.'
        }
        $globalPath = Join-Path $contract.Root 'source\Global'
        New-Item -ItemType Directory -Path $globalPath -Force -ErrorAction Stop | Out-Null
        @{ ProjectName = [string]$settings.ProjectName } | ConvertTo-Yaml |
            Set-Content -LiteralPath (Join-Path $globalPath 'ProjectSettings.yml') -Encoding utf8 -ErrorAction Stop
        Copy-Item -LiteralPath $azurePath -Destination (Join-Path $globalPath 'Azure.yml') -Force -ErrorAction Stop
        return
    }
    foreach ($relativePath in 'source\Global\ProjectSettings.yml', 'source\Global\Azure.yml')
    {
        $destination = Join-Path $TargetRoot $relativePath
        New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force -ErrorAction Stop | Out-Null
        Copy-Item -LiteralPath (Join-Path $SourceRoot $relativePath) -Destination $destination -Force -ErrorAction Stop
    }
}

function Set-M365DscPipelineCredentialNodes
{
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()]$Node,
        [string]$EnvironmentExpression = '${{ environment }}',
        [switch]$DeploymentJob
    )

    if ($Node -is [System.Collections.IDictionary])
    {
        if ($Node.Contains('job') -or $Node.Contains('deployment'))
        {
            $DeploymentJob = $Node.Contains('deployment')
            $variables = [System.Collections.Generic.List[object]]::new()
            if ($Node.variables -is [System.Collections.IDictionary])
            {
                foreach ($name in $Node.variables.Keys) { $variables.Add([ordered]@{ name = $name; value = $Node.variables[$name] }) }
            }
            else
            {
                foreach ($variable in @($Node.variables))
                {
                    if (-not $variable) { continue }
                    if ($variable.name)
                    {
                        $namedVariable = [ordered]@{ name = $variable.name }
                        foreach ($key in $variable.Keys) { if ($key -ne 'name') { $namedVariable[$key] = $variable[$key] } }
                        $variables.Add($namedVariable)
                    }
                    else { $variables.Add($variable) }
                }
            }
            if (-not @($variables | Where-Object name -EQ 'M365DSC_CREDENTIAL_DELIVERY').Count)
            {
                $variables.Add(@{
                    '${{ if eq(parameters.credentialDelivery, ''AzureDevOps'') }}' = @(
                        @{ group = "M365DSC-$EnvironmentExpression-Secrets" }
                    )
                })
                $variables.Add([ordered]@{ name = 'M365DSC_CREDENTIAL_DELIVERY'; value = '${{ parameters.credentialDelivery }}' })
            }
            if (-not @($variables | Where-Object name -EQ 'BuildEnvironment').Count)
            {
                $variables.Add([ordered]@{ name = 'BuildEnvironment'; value = $EnvironmentExpression })
            }
            $Node.variables = $variables
        }
        foreach ($key in @($Node.Keys))
        {
            if ($key -eq 'jobs')
            {
                $jobs = [System.Collections.Generic.List[object]]::new()
                foreach ($job in $Node[$key])
                {
                    if ($job -is [System.Collections.IDictionary] -and $job.job -and
                        $job.strategy -and $job.strategy.Contains('matrix'))
                    {
                        $job.Remove('strategy')
                        $job.job = "$($job.job)_`${{ environment }}"
                        Set-M365DscPipelineCredentialNodes -Node $job
                        $jobs.Add(@{ '${{ each environment in parameters.environments }}' = @($job) })
                    }
                    else
                    {
                        Set-M365DscPipelineCredentialNodes -Node $job -EnvironmentExpression $EnvironmentExpression -DeploymentJob:$DeploymentJob
                        $jobs.Add($job)
                    }
                }
                $Node[$key] = $jobs
            }
            elseif ($key -eq 'steps')
            {
                $steps = [System.Collections.Generic.List[object]]::new()
                $buildScriptPattern = '^(?:\.[\\/])?build\.ps1$'
                $exportCertificate = $false
                foreach ($step in $Node[$key])
                {
                    if ($step.name -like 'displayEnvVariables*' -and $step.inputs.script -match 'env:') { continue }
                    if ($step.template -eq 'credentialInitTemplate.yml')
                    {
                        $step = [ordered]@{ template = $step.template; parameters = $step.parameters }
                        if (-not $step.parameters) { $step.parameters = @{} }
                        $step.parameters.environmentName = $EnvironmentExpression
                    }
                    if ($step.task -eq 'PowerShell@2' -and $step.inputs.arguments -match '(?i)-Tasks\s+export(?:\s|$)')
                    {
                        $exportCertificate = $true
                        if (-not $step.env) { $step.env = [ordered]@{} }
                        $step.env['${{ if eq(parameters.credentialDelivery, ''AzureDevOps'') }}'] = @{
                            M365DSC_EXPORT_PFX_PATH = '$(pipelineExportCertificate.secureFilePath)'
                            M365DSC_EXPORT_PFX_PASSWORD = '$(M365DSC_EXPORT_PFX_PASSWORD)'
                        }
                    }
                    $steps.Add($step)
                }
                if (-not @($steps | Where-Object template -EQ 'credentialInitTemplate.yml').Count)
                {
                    $steps.Insert(0, [ordered]@{
                        template = 'credentialInitTemplate.yml'
                        parameters = @{
                            credentialDelivery = '${{ parameters.credentialDelivery }}'
                            exportCertificate = $exportCertificate
                            environmentName = $EnvironmentExpression
                        }
                    })
                }
                if ($DeploymentJob -and
                    @($steps | Where-Object {
                        $_.task -eq 'PowerShell@2' -and $_.inputs.filePath -match $buildScriptPattern
                    }).Count -gt 0 -and
                    @($steps | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.Contains('checkout') }).Count -eq 0)
                {
                    $steps.Insert(0, [ordered]@{ checkout = 'self' })
                }
                if ($DeploymentJob)
                {
                    $deployIndex = -1
                    $moduleInitIndex = -1
                    for ($index = 0; $index -lt $steps.Count; $index++)
                    {
                        $step = $steps[$index]
                        if ($step.task -eq 'PowerShell@2' -and $step.inputs.filePath -match $buildScriptPattern -and
                            $step.inputs.arguments -match '(?i)(?:^|\s)-Tasks\s+[''"]?(?:startConfiguration|StartDscConfiguration|startExistingDscConfiguration)[''"]?(?:\s|$)')
                        {
                            $moduleInitIndex = $index
                            if ($step.inputs.arguments -notmatch '(?i)startExistingDscConfiguration')
                            {
                                $deployIndex = $index
                            }
                            break
                        }
                    }
                    $hasMofDownload = @($steps | Where-Object {
                        if ($_.task -match '^Download(?:PipelineArtifact|BuildArtifacts)@\d+$')
                        {
                            $artifact = if ($_.inputs.artifactName) { $_.inputs.artifactName } else { $_.inputs.artifact }
                        }
                        elseif ($_ -is [System.Collections.IDictionary] -and $_.Contains('download') -and $_.download -ne 'none')
                        {
                            $artifact = $_.artifact
                        }
                        else { return $false }
                        [string]::IsNullOrWhiteSpace([string]$artifact) -or $artifact -like 'MOF_*' -or
                            $artifact -match '^\$(?:\(|\{\{)'
                    }).Count -gt 0
                    if ($moduleInitIndex -ge 0)
                    {
                        $hasModuleInit = @($steps | Select-Object -First $moduleInitIndex | Where-Object {
                            $_.task -eq 'PowerShell@2' -and $_.inputs.filePath -match $buildScriptPattern -and
                            $_.inputs.arguments -match '(?i)(?:^|\s)-Tasks\s+[''"]?InitializeModuleFolder[''"]?(?:\s|$)'
                        }).Count -gt 0
                        if (-not $hasModuleInit)
                        {
                            $steps.Insert($moduleInitIndex, [ordered]@{
                                task = 'PowerShell@2'
                                displayName = 'Initialize patched worker modules'
                                inputs = [ordered]@{
                                    filePath = './build.ps1'
                                    arguments = '-ResolveDependency -Tasks InitializeModuleFolder'
                                    pwsh = $true
                                }
                            })
                        }
                    }
                    if ($deployIndex -ge 0 -and -not $hasMofDownload)
                    {
                        $steps.Insert($deployIndex, [ordered]@{
                            task = 'DownloadPipelineArtifact@2'
                            displayName = 'Download compiled MOF for $(BuildEnvironment)'
                            inputs = [ordered]@{
                                buildType = 'current'
                                artifactName = 'MOF_$(BuildEnvironment)'
                                targetPath = '$(System.DefaultWorkingDirectory)\output\MOF'
                            }
                        })
                    }
                }
                $Node[$key] = $steps
            }
            elseif ([string]$key -match '^\$\{\{ each (\w+) in parameters\.buildEnvironments \}\}$')
            {
                $variable = $Matches[1]
                $expression = '${{ ' + $variable + '.Name }}'
                $selection = '${{ if containsValue(parameters.environments, ' + $variable + '.Name) }}'
                if (-not @($Node[$key] | Where-Object { $_ -is [System.Collections.IDictionary] -and $_.Contains($selection) }).Count)
                {
                    $Node[$key] = @(@{ $selection = $Node[$key] })
                }
                Set-M365DscPipelineCredentialNodes -Node $Node[$key] -EnvironmentExpression $expression -DeploymentJob:$DeploymentJob
            }
            elseif ([string]$key -match '^\$\{\{ if (\w+)\.DependsOn \}\}$')
            {
                $variable = $Matches[1]
                $replacement = '${{ if and(' + $variable + '.DependsOn, containsValue(parameters.environments, ' + $variable + '.DependsOn)) }}'
                $Node[$replacement] = $Node[$key]
                $Node.Remove($key)
            }
            elseif ($key -notin 'parameters', 'variables', 'env', 'inputs')
            {
                Set-M365DscPipelineCredentialNodes -Node $Node[$key] -EnvironmentExpression $EnvironmentExpression -DeploymentJob:$DeploymentJob
            }
        }
    }
    elseif ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [string])
    {
        foreach ($child in $Node)
        {
            if ($null -ne $child) { Set-M365DscPipelineCredentialNodes -Node $child -EnvironmentExpression $EnvironmentExpression -DeploymentJob:$DeploymentJob }
        }
    }
}

function Set-M365DscPipelineConfiguration
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepositoryPath,
        [Parameter(Mandatory)][string[]]$EnvironmentName,
        [Parameter(Mandatory)][string]$PoolName,
        [Parameter(Mandatory)][ValidateSet('AzureDevOps')][string]$CredentialDelivery,
        [string[]]$TenantName
    )

    $contract = Get-M365DscWorkloadContract -RepositoryRoot $RepositoryPath
    if ($CredentialDelivery -notin $contract.CredentialDelivery)
    {
        throw "Workload contract does not support credential delivery '$CredentialDelivery'."
    }
    $RepositoryPath = $contract.Root
    if (-not $EnvironmentName.Count -or @($EnvironmentName | Where-Object { $_ -notmatch '^[A-Za-z][A-Za-z0-9_]*$' }).Count)
    {
        throw 'Configure at least one valid environment alias in Azure.yml before configuring pipelines.'
    }
    $templates = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in 'build', 'export', 'push', 'reapply', 'test', 'deltaReport')
    {
        $path = Join-Path $RepositoryPath "pipelines\$name.yml"
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Required shared pipeline '$path' is missing." }
        $yaml = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Yaml -Ordered -ErrorAction Stop
        if (-not $yaml.variables) { $yaml.variables = [ordered]@{} }
        if ($name -eq 'deltaReport' -and $yaml.variables -isnot [System.Collections.IDictionary])
        {
            $namedVariables = [ordered]@{}
            foreach ($variable in $yaml.variables)
            {
                if ($variable.name) { $namedVariables[$variable.name] = $variable.value }
                elseif ($variable.group -notlike 'M365DSC-*-Secrets') { throw "Unexpected variable group in '$path'; preserve its configuration before retrying." }
            }
            $yaml.variables = $namedVariables
        }
        if ($yaml.variables -isnot [System.Collections.IDictionary]) { throw "Pipeline '$path' must declare named variables as a mapping." }
        $yaml.variables['M365DSC_CREDENTIAL_DELIVERY'] = $CredentialDelivery
        if (-not $contract.IsLegacy) { $yaml.variables['M365DSC_WORKLOAD_CONTRACT_VERSION'] = '1' }
        $parameters = [System.Collections.Generic.List[object]]::new()
        $defaults = @()
        foreach ($parameter in @($yaml.parameters))
        {
            if ($parameter.name -eq 'buildEnvironments') { $defaults = @($parameter.default | ForEach-Object Name); continue }
            if ($parameter.name -eq 'environments') { $defaults = @($parameter.default); continue }
            if ($parameter.name -eq 'poolName') { $parameter.default = $PoolName }
            if ($parameter.name -eq 'sourceTenant' -and $TenantName.Count)
            {
                $parameter.values = @($TenantName)
                if ($parameter.default -notin $TenantName) { $parameter.default = $TenantName[0] }
            }
            $namedParameter = [ordered]@{ name = $parameter.name }
            foreach ($key in $parameter.Keys) { if ($key -ne 'name') { $namedParameter[$key] = $parameter[$key] } }
            $parameters.Add($namedParameter)
        }
        if ($name -ne 'deltaReport')
        {
            $defaults = @($defaults | Where-Object { $_ -in $EnvironmentName })
            if (-not $defaults.Count) { $defaults = @($EnvironmentName[0]) }
            $parameters.Add([ordered]@{ name = 'environments'; displayName = 'Environments'; type = 'stringList'; values = @($EnvironmentName); default = $defaults })
        }
        $yaml.parameters = $parameters
        $configured = @(
            for ($index = 0; $index -lt $EnvironmentName.Count; $index++)
            {
                $environment = [ordered]@{ Name = $EnvironmentName[$index] }
                if ($name -in 'build', 'push', 'reapply' -and $index -gt 0) { $environment.DependsOn = $EnvironmentName[$index - 1] }
                $environment
            }
        )
        foreach ($stage in @($yaml.stages))
        {
            if (-not $stage.template -or $stage.template -match 'environmentMatrixTemplate\.yml$') { continue }
            $templatePath = Join-Path (Split-Path $path -Parent) $stage.template
            if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) { throw "Pipeline stage template '$templatePath' is missing." }
            if ($contract.IsLegacy) { [void]$templates.Add($templatePath) }
            if (-not $stage.parameters) { $stage.parameters = [ordered]@{} }
            if ($stage.parameters.Contains('buildEnvironments')) { $stage.parameters.buildEnvironments = $configured }
            $stage.parameters['environments'] = '${{ parameters.environments }}'
            $stage.parameters['credentialDelivery'] = '${{ variables.M365DSC_CREDENTIAL_DELIVERY }}'
        }
        if ($name -eq 'deltaReport')
        {
            $yaml.steps = @($yaml.steps | Where-Object { -not ($_.name -like 'displayEnvVariables*' -and $_.inputs.script -match 'env:') })
            if ($CredentialDelivery -eq 'AzureDevOps')
            {
                $yaml.variables = @(
                    foreach ($key in $yaml.variables.Keys) { [ordered]@{ name = $key; value = $yaml.variables[$key] } }
                    foreach ($environment in $EnvironmentName) { [ordered]@{ group = "M365DSC-$environment-Secrets" } }
                )
            }
        }
        $content = $yaml | ConvertTo-Yaml
        if ((Get-Content -LiteralPath $path -Raw) -cne $content) { Set-Content -LiteralPath $path -Value $content -NoNewline -Encoding utf8 }
    }
    foreach ($path in $templates)
    {
        $yaml = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Yaml -Ordered -ErrorAction Stop
        $parameters = [System.Collections.Generic.List[object]]::new()
        foreach ($parameter in @($yaml.parameters))
        {
            if (-not $parameter) { continue }
            if ($parameter.name -eq 'credentialDelivery')
            {
                $parameter.default = 'AzureDevOps'
                $parameter.values = @('AzureDevOps')
            }
            $namedParameter = [ordered]@{ name = $parameter.name }
            foreach ($key in $parameter.Keys) { if ($key -ne 'name') { $namedParameter[$key] = $parameter[$key] } }
            $parameters.Add($namedParameter)
        }
        if (-not @($parameters | Where-Object name -EQ 'credentialDelivery').Count)
        {
            $parameters.Add([ordered]@{ name = 'credentialDelivery'; type = 'string'; default = 'AzureDevOps'; values = @('AzureDevOps') })
        }
        if (-not @($parameters | Where-Object name -EQ 'environments').Count)
        {
            $parameters.Add([ordered]@{ name = 'environments'; type = 'object'; default = @($EnvironmentName) })
        }
        $yaml.parameters = $parameters
        Set-M365DscPipelineCredentialNodes -Node $yaml
        $content = $yaml | ConvertTo-Yaml
        if ((Get-Content -LiteralPath $path -Raw) -cne $content) { Set-Content -LiteralPath $path -Value $content -NoNewline -Encoding utf8 }
    }
}
