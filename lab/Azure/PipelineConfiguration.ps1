. "$PSScriptRoot\WorkloadContract.ps1"

function Test-M365DscYamlShape
{
    param($Template, $Current, [switch]$Exact)
    if ($Template -is [Collections.IDictionary])
    {
        if ($Current -isnot [Collections.IDictionary] -or ($Exact -and $Template.Count -ne $Current.Count)) { return $false }
        foreach ($key in $Template.Keys)
        {
            if (-not $Current.Contains($key) -or -not (Test-M365DscYamlShape $Template[$key] $Current[$key] -Exact:$Exact)) { return $false }
        }
    }
    elseif ($Template -is [Collections.IList])
    {
        if ($Current -isnot [Collections.IList] -or $Current.Count -lt $Template.Count -or ($Exact -and $Current.Count -ne $Template.Count)) { return $false }
        for ($index = 0; $index -lt $Template.Count; $index++)
        {
            if (-not (Test-M365DscYamlShape $Template[$index] $Current[$index] -Exact:$Exact)) { return $false }
        }
    }
    elseif ($Current -is [Collections.IDictionary] -or $Current -is [Collections.IList]) { return $false }
    return $true
}

function Get-M365DscWorkloadYamlTemplate
{
    param([string]$RepositoryRoot, [string]$RelativePath, [string]$SourceText, [string]$FallbackText)
    $path = Join-Path $RepositoryRoot $RelativePath.Replace('/', '\')
    $current = if (Test-Path -LiteralPath $path -PathType Leaf) { [IO.File]::ReadAllText($path) } else { $null }
    if (Test-Path -LiteralPath (Join-Path $RepositoryRoot '.git'))
    {
        $revision = $null
        foreach ($candidate in 'refs/bootstrap/github-selected', 'HEAD')
        {
            git -C $RepositoryRoot rev-parse --verify --quiet $candidate | Out-Null
            if ($LASTEXITCODE -eq 0) { $revision = $candidate; break }
            if ($LASTEXITCODE -ne 1) { throw "Could not inspect original workload YAML revision '$candidate'." }
        }
        if ($revision)
        {
            $tracked = @(git -C $RepositoryRoot ls-tree --name-only $revision -- $RelativePath)
            if ($LASTEXITCODE -ne 0) { throw "Could not locate original workload YAML '$RelativePath'." }
            if ($tracked.Count)
            {
                $start = [Diagnostics.ProcessStartInfo]::new()
                $start.FileName = (Get-Command git -ErrorAction Stop).Source
                $start.UseShellExecute = $false
                $start.RedirectStandardOutput = $true
                $start.RedirectStandardError = $true
                foreach ($argument in '-C', $RepositoryRoot, 'show', "${revision}:$RelativePath") { $start.ArgumentList.Add($argument) }
                $process = [Diagnostics.Process]::Start($start)
                try
                {
                    $original = $process.StandardOutput.ReadToEnd()
                    $errorText = $process.StandardError.ReadToEnd()
                    $process.WaitForExit()
                    if ($process.ExitCode -ne 0) { throw "Could not read original workload YAML '$RelativePath': $errorText" }
                }
                finally { $process.Dispose() }
                if ($null -eq $current) { return $original }
                $originalData = ConvertFrom-Yaml -Yaml $original -ErrorAction Stop
                $currentData = ConvertFrom-Yaml -Yaml $current -ErrorAction Stop
                if (-not (Test-M365DscYamlShape $originalData $currentData))
                {
                    $sourceData = ConvertFrom-Yaml -Yaml $SourceText -ErrorAction Stop
                    if ($RelativePath -match '(^|/)source/Global/ProjectSettings\.yml$' -and
                        $sourceData -is [Collections.IDictionary] -and $currentData -is [Collections.IDictionary])
                    {
                        foreach ($optionalKey in 'GithubLocalPath', 'CustomizeWorkload')
                        {
                            if (-not $currentData.Contains($optionalKey)) { $sourceData.Remove($optionalKey) }
                        }
                    }
                    $oldProjection = $currentData -is [Collections.IDictionary] -and
                        $currentData.Count -eq 1 -and $currentData.Contains('ProjectName')
                    if (-not $oldProjection -and -not (Test-M365DscYamlShape $sourceData $currentData -Exact))
                    {
                        throw "Workload YAML '$RelativePath' differs from the original schema and is not a previous bootstrap copy. Restore its template manually to avoid discarding custom edits."
                    }
                    Write-Host "Restoring the original workload schema for '$RelativePath' before updating its values." -ForegroundColor Yellow
                    return $original
                }
            }
        }
    }
    if ($null -ne $current) { return $current }
    return $FallbackText
}

function Publish-M365DscPipelinePublicConfiguration
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][string]$Branch
    )

    $paths = @(Get-M365DscWorkloadConfigurationPaths -Contract (Get-M365DscWorkloadContract -RepositoryRoot $RepositoryRoot))
    foreach ($path in $paths)
    {
        $text = Get-Content -LiteralPath (Join-Path $RepositoryRoot $path.Replace('/', '\')) -Raw -ErrorAction Stop
        $null = Update-M365DscYamlScalarValues -Text $text -Values @{}
    }
    $staged = @(git -C $RepositoryRoot diff --cached --name-only)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect staged workload changes before configuration publication.' }
    if ($staged.Count) { throw 'Configuration publication requires an empty Git index; preserve staged changes before retrying.' }
    $changed = @(git -C $RepositoryRoot diff --name-only HEAD -- $paths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect workload configuration changes.' }
    $newFiles = @(git -C $RepositoryRoot ls-files --others --exclude-standard -- $paths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect new workload configuration files.' }
    $changed = @(@($changed) + $newFiles | Select-Object -Unique)
    if ($changed.Count)
    {
        git -C $RepositoryRoot add -- $changed
        if ($LASTEXITCODE -ne 0) { throw 'Could not stage public workload configuration.' }
        git -C $RepositoryRoot commit --only -m 'Populate public workload configuration' `
            -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>' -- $changed | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit public workload configuration.' }
    }
    git -C $RepositoryRoot push --no-force origin "HEAD:refs/heads/$Branch"
    if ($LASTEXITCODE -ne 0) { throw 'Could not publish public workload configuration. The commit remains local; synchronize the branch before retrying.' }
}

function Get-M365DscPipelineEnvironmentMetadata
{
    param([string]$EnvironmentName, [string]$TenantName)
    Import-Module (Join-Path $PSScriptRoot '..\Secrets\Kdbx\Store.psm1') -ErrorAction Stop
    $recordName = "Environment/$EnvironmentName"
    if (-not (Test-M365DscSecret $recordName))
    {
        Write-Warning "No KDBX metadata exists for '$EnvironmentName'; workload identifier values remain unchanged until application registration completes."
        return $null
    }
    $secureValue = Get-M365DscSecret $recordName
    try { $metadata = [Net.NetworkCredential]::new('', $secureValue).Password | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    finally { $secureValue.Dispose() }
    if ($metadata -isnot [Collections.IDictionary] -or $metadata.AzTenantName -ne $TenantName)
    {
        Write-Warning "KDBX metadata does not match the configured tenant for '$EnvironmentName'; existing workload identifiers are not updated from that record."
        return $null
    }
    return $metadata
}

function Update-M365DscYamlScalarValues
{
    param([string]$Text, [Collections.IDictionary]$Values)
    $stream = [YamlDotNet.RepresentationModel.YamlStream]::new()
    $reader = [IO.StringReader]::new($Text)
    try { $stream.Load($reader) }
    finally { $reader.Dispose() }
    if ($stream.Documents.Count -ne 1 -or $stream.Documents[0].RootNode -isnot [YamlDotNet.RepresentationModel.YamlMappingNode])
    {
        throw 'Workload YAML must contain a single configuration mapping.'
    }
    $edits = [Collections.Generic.List[object]]::new()
    $serializer = [YamlDotNet.Serialization.SerializerBuilder]::new().Build()
    function Update-Node($Node, $Value)
    {
        if ($Node -is [YamlDotNet.RepresentationModel.YamlMappingNode])
        {
            if ($null -ne $Value -and $Value -isnot [Collections.IDictionary]) { throw 'Cannot replace a workload mapping with a scalar or sequence.' }
            foreach ($entry in $Node.Children.GetEnumerator())
            {
                $key = $entry.Key.Value
                if ($key -match '(?i)(password|personalaccesstoken|applicationsecret|clientsecret|privatekey|pfx|accesstoken|refreshtoken)')
                {
                    if ($entry.Value -isnot [YamlDotNet.RepresentationModel.YamlScalarNode] -or
                        ($entry.Value.Value -and $entry.Value.Value -notmatch '^(<.+>|\$\(.+\)|\$\{\{.+\}\})$'))
                    {
                        throw "Workload YAML property '$key' must retain a credential placeholder, not a plaintext secret."
                    }
                    continue
                }
                $childValue = $null
                if ($Value -is [Collections.IDictionary] -and $Value.Contains($key)) { $childValue = $Value[$key] }
                Update-Node $entry.Value $childValue
            }
        }
        elseif ($Node -is [YamlDotNet.RepresentationModel.YamlSequenceNode])
        {
            if ($null -ne $Value -and $Value -isnot [Collections.IList]) { throw 'Cannot replace a workload sequence with a scalar or mapping.' }
            $items = @($Value)
            $targetNames = @($Node.Children | Where-Object { $_ -is [YamlDotNet.RepresentationModel.YamlMappingNode] } |
                ForEach-Object { $_.Children[[YamlDotNet.RepresentationModel.YamlScalarNode]::new('Name')].Value })
            $sourceNames = @($items | Where-Object { $_ -is [Collections.IDictionary] } | ForEach-Object { $_.Name })
            $unmatchedSource = @($items | Where-Object { $_ -is [Collections.IDictionary] -and $_.Name -notin $targetNames })
            $unmatchedTarget = @($targetNames | Where-Object { $_ -notin $sourceNames })
            for ($index = 0; $index -lt $Node.Children.Count; $index++)
            {
                $child = $Node.Children[$index]
                if ($child -is [YamlDotNet.RepresentationModel.YamlMappingNode] -and
                    $child.Children.ContainsKey([YamlDotNet.RepresentationModel.YamlScalarNode]::new('Name')))
                {
                    $name = $child.Children[[YamlDotNet.RepresentationModel.YamlScalarNode]::new('Name')].Value
                    $matches = @($items | Where-Object { $_ -is [Collections.IDictionary] -and $_.Name -eq $name })
                    if ($matches.Count -gt 1) { throw "Ambiguous configured identity '$name'." }
                    if (-not $matches.Count -and $unmatchedSource.Count -eq 1 -and $unmatchedTarget.Count -eq 1)
                    {
                        $matches = @($unmatchedSource[0])
                    }
                    Update-Node $child $(if ($matches.Count) { $matches[0] } else { $null })
                }
                else { Update-Node $child $(if ($index -lt $items.Count) { $items[$index] } else { $null }) }
            }
        }
        elseif ($null -ne $Value -and $Node -is [YamlDotNet.RepresentationModel.YamlScalarNode])
        {
            if ($Value -is [Collections.IDictionary] -or $Value -is [Collections.IList]) { throw 'Cannot replace a workload scalar with a mapping or sequence.' }
            if ($Node.Value -ceq [string]$Value) { return }
            if (-not $Node.Anchor.IsEmpty -or $Node.Style -in @([YamlDotNet.Core.ScalarStyle]::Literal, [YamlDotNet.Core.ScalarStyle]::Folded))
            {
                throw 'Updating anchored or multiline workload values requires an explicit template edit; no YAML files were written.'
            }
            if ($Value -is [string] -and $Node.Style -eq [YamlDotNet.Core.ScalarStyle]::SingleQuoted)
            {
                $replacement = "'" + $Value.Replace("'", "''") + "'"
            }
            elseif ($Value -is [string] -and $Node.Style -eq [YamlDotNet.Core.ScalarStyle]::DoubleQuoted)
            {
                $replacement = ConvertTo-Json -InputObject $Value -Compress
            }
            else { $replacement = $serializer.Serialize($Value).TrimEnd("`r", "`n") }
            $edits.Add(@{ Start = $Node.Start.Index; Length = $Node.End.Index - $Node.Start.Index; Text = $replacement })
        }
    }
    Update-Node $stream.Documents[0].RootNode $Values
    foreach ($edit in @($edits | Sort-Object Start -Descending))
    {
        $Text = $Text.Remove($edit.Start, $edit.Length).Insert($edit.Start, $edit.Text)
    }
    $null = ConvertFrom-Yaml -Yaml $Text -ErrorAction Stop
    return $Text
}

function Sync-M365DscPipelinePublicConfiguration
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$TargetRoot,
        [switch]$IncludeMetadata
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
    }
    $plans = @()
    foreach ($name in 'ProjectSettings', 'Azure')
    {
        $sourcePath = Join-Path $SourceRoot "source\Global\$name.yml"
        $sourceText = [IO.File]::ReadAllText($sourcePath)
        $fallback = if ($name -eq 'ProjectSettings' -and -not $contract.IsLegacy) {
            @{ ProjectName = [string]$settings.ProjectName } | ConvertTo-Yaml
        } else { $sourceText }
        $relativePath = "$($contract.Prefix)source/Global/$name.yml"
        $template = Get-M365DscWorkloadYamlTemplate -RepositoryRoot $TargetRoot -RelativePath $relativePath `
            -SourceText $sourceText -FallbackText $fallback
        if ($name -eq 'Azure' -and $IncludeMetadata)
        {
            $targetAzure = ConvertFrom-Yaml -Yaml $template -ErrorAction Stop
            foreach ($environmentName in $azure.Environments.Keys)
            {
                if ($targetAzure.Environments -isnot [Collections.IDictionary] -or
                    -not $targetAzure.Environments.Contains($environmentName)) { continue }
                $targetEnvironment = $targetAzure.Environments[$environmentName]
                $identifierFields = @('AzTenantId', 'AzSubscriptionId', 'ApplicationId', 'CertificateThumbprint')
                $targetFields = @($targetEnvironment.Keys) + @($targetEnvironment.Identities | ForEach-Object { $_.Keys })
                if (-not @($targetFields | Where-Object { $_ -in $identifierFields }).Count) { continue }
                $environment = $azure.Environments[$environmentName]
                $metadata = Get-M365DscPipelineEnvironmentMetadata -EnvironmentName $environmentName -TenantName $environment.AzTenantName
                if ($null -eq $metadata) { continue }
                foreach ($field in 'AzTenantId', 'AzSubscriptionId')
                {
                    if (-not $targetEnvironment.Contains($field)) { continue }
                    if (-not [guid]::TryParse([string]$metadata[$field], [ref]([guid]::Empty))) { throw "Invalid KDBX $field for '$environmentName'." }
                    $environment[$field] = [string]$metadata[$field]
                }
                $targetNames = @($targetEnvironment.Identities | ForEach-Object { $_.Name })
                $sourceNames = @($environment.Identities | ForEach-Object { $_.Name })
                $unmatchedTargets = @($targetEnvironment.Identities | Where-Object { $_.Name -notin $sourceNames })
                $unmatchedSources = @($environment.Identities | Where-Object { $_.Name -notin $targetNames })
                foreach ($identity in $environment.Identities)
                {
                    $templateIdentities = @($targetEnvironment.Identities | Where-Object Name -EQ $identity.Name)
                    if (-not $templateIdentities.Count -and $unmatchedTargets.Count -eq 1 -and $unmatchedSources.Count -eq 1)
                    {
                        $templateIdentities = @($unmatchedTargets[0])
                    }
                    if (-not $templateIdentities.Count) { continue }
                    if ($templateIdentities.Count -ne 1) { throw "Ambiguous workload identity '$($identity.Name)'." }
                    $stored = @($metadata.Identities | Where-Object Name -EQ $identity.Name)
                    foreach ($field in 'ApplicationId', 'CertificateThumbprint')
                    {
                        if (-not $templateIdentities[0].Contains($field)) { continue }
                        if ($stored.Count -ne 1 -or
                            ($field -eq 'ApplicationId' -and -not [guid]::TryParse([string]$stored[0][$field], [ref]([guid]::Empty))) -or
                            ($field -eq 'CertificateThumbprint' -and $stored[0][$field] -notmatch '^[A-Fa-f0-9]{40}$'))
                        {
                            throw "Missing or invalid KDBX $field for '$environmentName/$($identity.Name)'."
                        }
                        $identity[$field] = [string]$stored[0][$field]
                    }
                }
            }
        }
        $values = if ($name -eq 'ProjectSettings') { $settings } else { $azure }
        $updated = Update-M365DscYamlScalarValues -Text $template -Values $values
        $destination = Join-Path $TargetRoot $relativePath.Replace('/', '\')
        $encodingPath = if (Test-Path -LiteralPath $destination -PathType Leaf) { $destination } else { $sourcePath }
        $reader = [IO.StreamReader]::new($encodingPath, $true)
        try { $null = $reader.Peek(); $encoding = $reader.CurrentEncoding }
        finally { $reader.Dispose() }
        if ($encoding.CodePage -eq 65001)
        {
            $bytes = [IO.File]::ReadAllBytes($encodingPath)
            $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191
            $encoding = [Text.UTF8Encoding]::new($hasBom)
        }
        $plans += @{ Path = $destination; Text = $updated; Encoding = $encoding }
    }
    foreach ($plan in $plans)
    {
        New-Item -ItemType Directory -Path (Split-Path $plan.Path -Parent) -Force -ErrorAction Stop | Out-Null
        [IO.File]::WriteAllText($plan.Path, $plan.Text, $plan.Encoding)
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
