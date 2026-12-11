BeforeAll {
    Import-Module powershell-yaml -ErrorAction Stop
    . "$PSScriptRoot\..\..\lab\Azure\PipelineConfiguration.ps1"
}

Describe 'Shared pipeline credential configuration' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $pipelines = Join-Path $root 'pipelines'
        New-Item -ItemType Directory -Path $pipelines -Force | Out-Null
        Copy-Item -LiteralPath "$PSScriptRoot\..\..\pipelines\buildTemplate.yml" -Destination $pipelines
        foreach ($name in 'build', 'export', 'push', 'reapply', 'test', 'deltaReport')
        {
            @'
trigger: none
parameters:
- name: poolName
  type: string
  default: OriginalPool
- name: environments
  type: stringList
  values: [Dev, Test]
  default: [Dev]
variables:
  unrelated: preserved
stages:
- template: buildTemplate.yml
  parameters:
    poolName: ${{ parameters.poolName }}
'@ | Set-Content -LiteralPath (Join-Path $pipelines "$name.yml")
        }
    }

    It 'Uses configured choices and a literal pool without adding production to the default selection' {
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test,Prod -PoolName ConfiguredPool -CredentialDelivery AzureDevOps
        $yaml = Get-Content -LiteralPath (Join-Path $pipelines 'build.yml') -Raw | ConvertFrom-Yaml -Ordered
        $parameter = @($yaml.parameters | Where-Object name -EQ environments)[0]
        $parameter.values | Should -Be @('Dev','Test','Prod')
        $parameter.default | Should -Be @('Dev')
        ($yaml.parameters | Where-Object name -EQ poolName).default | Should -Be ConfiguredPool
        $yaml.variables.unrelated | Should -Be preserved
        $yaml.variables.M365DSC_CREDENTIAL_DELIVERY | Should -Be AzureDevOps
        @($parameter.Keys)[0] | Should -Be name
    }

    It 'Keeps scoped AzureDevOps groups and initializes only requested certificates' {
        $templatePath = Join-Path $pipelines 'buildTemplate.yml'
        $legacy = Get-Content -LiteralPath $templatePath -Raw | ConvertFrom-Yaml -Ordered
        $legacyDelivery = $legacy.parameters | Where-Object name -EQ credentialDelivery
        $legacyDelivery.default = 'KeyVault'
        $legacyDelivery.values = @('KeyVault', 'AzureDevOps')
        $legacy | ConvertTo-Yaml | Set-Content -LiteralPath $templatePath
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test -PoolName Pool -CredentialDelivery AzureDevOps
        $yaml = Get-Content -LiteralPath (Join-Path $pipelines 'buildTemplate.yml') -Raw | ConvertFrom-Yaml -Ordered
        $job = $yaml.stages[0].jobs[0]['${{ each environment in parameters.environments }}'][0]
        $job.steps[0].template | Should -Be credentialInitTemplate.yml
        $job.steps[0].parameters.environmentName | Should -Be '${{ environment }}'
        @($job.steps[0].Keys)[0] | Should -Be template
        $groups = $job.variables[0]['${{ if eq(parameters.credentialDelivery, ''AzureDevOps'') }}']
        $groups[0].group | Should -Be 'M365DSC-${{ environment }}-Secrets'
        @($job.steps | Where-Object { $_.name -like 'displayEnvVariables*' }) | Should -HaveCount 0
        ($job.steps | Where-Object name -EQ build).inputs.script | Should -Match '-Tasks build'
        $job.pool.demands | Should -Contain 'buildEnvironment -equals $(BuildEnvironment)'
        ($yaml.parameters | Where-Object name -EQ credentialDelivery).default | Should -Be AzureDevOps
        @(($yaml.parameters | Where-Object name -EQ credentialDelivery).values) | Should -Be @('AzureDevOps')
    }

    It 'Preserves legacy stage and deployment dependencies while excluding unselected predecessors' {
        @'
parameters:
- name: poolName
  type: string
- name: buildEnvironments
  type: object
stages:
- ${{ each buildEnvironment in parameters.buildEnvironments }}:
  - stage: Deploy${{ buildEnvironment.Name }}
    dependsOn:
    - Build${{ buildEnvironment.Name }}
    - ${{ if buildEnvironment.DependsOn }}:
      - Test${{ buildEnvironment.DependsOn }}
    jobs:
    - deployment: ${{ buildEnvironment.Name }}
      environment: ${{ buildEnvironment.Name }}
      strategy:
        runOnce:
          deploy:
            steps:
            - task: PowerShell@2
              inputs:
                filePath: ./build.ps1
                arguments: -Tasks startConfiguration
'@ | Set-Content -LiteralPath (Join-Path $pipelines 'buildTemplate.yml')
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test,Prod -PoolName Pool -CredentialDelivery AzureDevOps
        $yaml = Get-Content -LiteralPath (Join-Path $pipelines 'buildTemplate.yml') -Raw | ConvertFrom-Yaml -Ordered
        $stage = $yaml.stages[0]['${{ each buildEnvironment in parameters.buildEnvironments }}'][0][
            '${{ if containsValue(parameters.environments, buildEnvironment.Name) }}'][0]
        $stage.stage | Should -Be 'Deploy${{ buildEnvironment.Name }}'
        $stage.dependsOn[0] | Should -Be 'Build${{ buildEnvironment.Name }}'
        @($stage.dependsOn[1].Keys)[0] | Should -Be '${{ if and(buildEnvironment.DependsOn, containsValue(parameters.environments, buildEnvironment.DependsOn)) }}'
        $stage.jobs[0].environment | Should -Be '${{ buildEnvironment.Name }}'
        $steps = $stage.jobs[0].strategy.runOnce.deploy.steps
        $steps[0].checkout | Should -Be self
        $steps[1].template | Should -Be credentialInitTemplate.yml
        $steps[1].parameters.environmentName |
            Should -Be '${{ buildEnvironment.Name }}'
        $steps[2].task | Should -Be 'DownloadPipelineArtifact@2'
        $steps[2].inputs.buildType | Should -Be current
        $steps[2].inputs.artifactName | Should -Be 'MOF_$(BuildEnvironment)'
        $steps[2].inputs.targetPath | Should -Be '$(System.DefaultWorkingDirectory)\output\MOF'
        $steps[3].inputs.arguments | Should -Be '-ResolveDependency -Tasks InitializeModuleFolder'
        $steps[3].inputs.pwsh | Should -BeTrue
        $steps[4].inputs.arguments | Should -Be '-Tasks startConfiguration'
        $before = Get-Content -LiteralPath (Join-Path $pipelines 'buildTemplate.yml') -Raw
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test,Prod -PoolName Pool -CredentialDelivery AzureDevOps
        Get-Content -LiteralPath (Join-Path $pipelines 'buildTemplate.yml') -Raw | Should -BeExactly $before
    }

    It 'Preserves explicit checkout <Checkout> without duplicating or replacing it' -ForEach @(
        @{ Checkout = 'self' }, @{ Checkout = 'none' }, @{ Checkout = 'anotherRepository' }
    ) {
        $checkoutStep = [ordered]@{ checkout = $Checkout; clean = $true; path = 'custom-source' }
        $node = [ordered]@{
            deployment = 'Test'
            strategy = @{ runOnce = @{ deploy = @{ steps = @(
                $checkoutStep
                @{ task = 'PowerShell@2'; inputs = @{ filePath = '.\build.ps1' } }
            ) } } }
        }
        Set-M365DscPipelineCredentialNodes -Node $node
        Set-M365DscPipelineCredentialNodes -Node $node
        $checkouts = @($node.strategy.runOnce.deploy.steps | Where-Object { $_.Contains('checkout') })
        $checkouts | Should -HaveCount 1
        $checkouts[0].checkout | Should -Be $Checkout
        $checkouts[0].clean | Should -BeTrue
        $checkouts[0].path | Should -Be 'custom-source'
    }

    It 'Preserves existing <DownloadKind> artifact download settings without adding another MOF download' -ForEach @(
        @{ DownloadKind = 'MOF task'; Download = @{ task = 'DownloadPipelineArtifact@2'; inputs = @{ buildType = 'specific'; artifactName = 'MOF_Custom'; targetPath = 'custom-output' } } }
        @{ DownloadKind = 'all-artifacts task'; Download = @{ task = 'DownloadPipelineArtifact@2'; inputs = @{ buildType = 'current'; targetPath = 'custom-output' } } }
        @{ DownloadKind = 'shorthand'; Download = @{ download = 'current'; artifact = 'MOF_$(BuildEnvironment)'; path = 'custom-output' } }
        @{ DownloadKind = 'parameterized'; Download = @{ task = 'DownloadPipelineArtifact@2'; inputs = @{ artifactName = '${{ parameters.artifactName }}'; targetPath = 'custom-output' } } }
    ) {
        $original = $Download | ConvertTo-Yaml
        $node = [ordered]@{
            deployment = 'Test'
            strategy = @{ runOnce = @{ deploy = @{ steps = @(
                $Download
                @{ task = 'PowerShell@2'; inputs = @{ filePath = './build.ps1'; arguments = '-Tasks startConfiguration' } }
            ) } } }
        }
        Set-M365DscPipelineCredentialNodes -Node $node
        Set-M365DscPipelineCredentialNodes -Node $node
        $downloads = @($node.strategy.runOnce.deploy.steps | Where-Object {
            $_.task -like 'Download*' -or $_.Contains('download')
        })
        $downloads | Should -HaveCount 1
        ($downloads[0] | ConvertTo-Yaml) | Should -BeExactly $original
    }

    It 'Retains unrelated downloads and inserts the current-run MOF handoff immediately before deployment' {
        $node = [ordered]@{
            deployment = 'Test'
            strategy = @{ runOnce = @{ deploy = @{ steps = @(
                @{ download = 'None' }
                @{ task = 'DownloadPipelineArtifact@2'; inputs = @{ artifactName = 'RSOP_Test'; targetPath = 'rsop-output' } }
                @{ task = 'PowerShell@2'; inputs = @{ filePath = './build.ps1'; arguments = '-Tasks "StartDscConfiguration"' } }
            ) } } }
        }
        Set-M365DscPipelineCredentialNodes -Node $node
        Set-M365DscPipelineCredentialNodes -Node $node
        $steps = @($node.strategy.runOnce.deploy.steps)
        @($steps | Where-Object download -EQ None) | Should -HaveCount 1
        @($steps | Where-Object { $_.inputs.artifactName -eq 'RSOP_Test' }) | Should -HaveCount 1
        $steps[-3].inputs.artifactName | Should -Be 'MOF_$(BuildEnvironment)'
        $steps[-3].inputs.buildType | Should -Be current
        $steps[-3].inputs.targetPath | Should -Be '$(System.DefaultWorkingDirectory)\output\MOF'
        $steps[-2].inputs.arguments | Should -Be '-ResolveDependency -Tasks InitializeModuleFolder'
        $steps[-1].inputs.arguments | Should -Be '-Tasks "StartDscConfiguration"'
        @($steps | Where-Object { $_.inputs.artifactName -eq 'MOF_$(BuildEnvironment)' }) | Should -HaveCount 1
    }

    It 'Does not inject MOF downloads into <JobKind> running <Command>' -ForEach @(
        @{ JobKind = 'deployment'; Command = 'startExistingDscConfiguration' }
        @{ JobKind = 'deployment'; Command = 'testConfiguration' }
        @{ JobKind = 'job'; Command = 'startConfiguration' }
    ) {
        $node = [ordered]@{ $JobKind = 'Test' }
        $steps = @(@{ task = 'PowerShell@2'; inputs = @{ filePath = './build.ps1'; arguments = "-Tasks $Command" } })
        if ($JobKind -eq 'deployment') { $node.strategy = @{ runOnce = @{ deploy = @{ steps = $steps } } } }
        else { $node.steps = $steps }
        Set-M365DscPipelineCredentialNodes -Node $node
        $result = if ($JobKind -eq 'deployment') { $node.strategy.runOnce.deploy.steps } else { $node.steps }
        @($result | Where-Object task -EQ 'DownloadPipelineArtifact@2') | Should -HaveCount 0
    }

    It 'Initializes modules on the reapply worker without adding a MOF download' {
        $node = [ordered]@{
            deployment = 'Test'
            strategy = @{ runOnce = @{ deploy = @{ steps = @(
                @{ task = 'PowerShell@2'; inputs = @{ filePath = '.\build.ps1'; arguments = '-Tasks startExistingDscConfiguration'; pwsh = $false } }
            ) } } }
        }
        Set-M365DscPipelineCredentialNodes -Node $node
        Set-M365DscPipelineCredentialNodes -Node $node
        $steps = @($node.strategy.runOnce.deploy.steps)
        $steps[-2].inputs.arguments | Should -Be '-ResolveDependency -Tasks InitializeModuleFolder'
        $steps[-2].inputs.pwsh | Should -BeTrue
        $steps[-1].inputs.arguments | Should -Be '-Tasks startExistingDscConfiguration'
        $steps[-1].inputs.pwsh | Should -BeFalse
        @($steps | Where-Object task -EQ 'DownloadPipelineArtifact@2') | Should -HaveCount 0
        @($steps | Where-Object { $_.inputs.arguments -eq '-ResolveDependency -Tasks InitializeModuleFolder' }) | Should -HaveCount 1
    }

    It 'Preserves an existing worker initializer before deployment' {
        $node = [ordered]@{
            deployment = 'Test'
            strategy = @{ runOnce = @{ deploy = @{ steps = @(
                @{ task = 'PowerShell@2'; displayName = 'Owner initializer'; inputs = @{ filePath = './build.ps1'; arguments = '-Tasks InitializeModuleFolder -ResolveDependency'; pwsh = $true } }
                @{ task = 'PowerShell@2'; inputs = @{ filePath = './build.ps1'; arguments = '-Tasks startConfiguration' } }
            ) } } }
        }
        Set-M365DscPipelineCredentialNodes -Node $node
        Set-M365DscPipelineCredentialNodes -Node $node
        $steps = @($node.strategy.runOnce.deploy.steps)
        @($steps | Where-Object { $_.inputs.arguments -like '*InitializeModuleFolder*' }) | Should -HaveCount 1
        ($steps | Where-Object displayName -EQ 'Owner initializer').inputs.arguments |
            Should -Be '-Tasks InitializeModuleFolder -ResolveDependency'
    }

    It 'Does not add checkout to ordinary jobs or deployment jobs without a local build script' -ForEach @(
        @{ JobKind = 'job'; FilePath = './build.ps1' }
        @{ JobKind = 'deployment'; FilePath = './another-script.ps1' }
    ) {
        $node = [ordered]@{ $JobKind = 'Test' }
        $steps = @(@{ task = 'PowerShell@2'; inputs = @{ filePath = $FilePath } })
        if ($JobKind -eq 'deployment') { $node.strategy = @{ runOnce = @{ deploy = @{ steps = $steps } } } }
        else { $node.steps = $steps }
        Set-M365DscPipelineCredentialNodes -Node $node
        $result = if ($JobKind -eq 'deployment') { $node.strategy.runOnce.deploy.steps } else { $node.steps }
        @($result | Where-Object { $_.Contains('checkout') }) | Should -HaveCount 0
    }

    It 'Repairs existing credential calls and resolves export certificate names at compile time' {
        $template = Get-Content "$PSScriptRoot\..\..\pipelines\credentialInitTemplate.yml" -Raw | ConvertFrom-Yaml
        $download = $template.steps[0].Values[0][0]
        $download.inputs.secureFile |
            Should -BeExactly '${{ format(''M365DSC-{0}-Secrets.Export.pfx'', parameters.environmentName) }}'
        $legacyCall = [ordered]@{
            steps = @([ordered]@{
                template = 'credentialInitTemplate.yml'
                parameters = @{ credentialDelivery = '${{ parameters.credentialDelivery }}'; exportCertificate = $true }
            })
        }
        Set-M365DscPipelineCredentialNodes -Node $legacyCall -EnvironmentExpression '${{ buildEnvironment.Name }}'
        $legacyCall.steps | Should -HaveCount 1
        $legacyCall.steps[0].parameters.environmentName | Should -Be '${{ buildEnvironment.Name }}'
        $legacyCall.steps[0].parameters.exportCertificate | Should -BeTrue
    }

    It 'Is idempotent and refuses invalid environment aliases before modifying YAML' {
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test -PoolName Pool -CredentialDelivery AzureDevOps
        $before = Get-Content -LiteralPath (Join-Path $pipelines 'buildTemplate.yml') -Raw
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test -PoolName Pool -CredentialDelivery AzureDevOps
        Get-Content -LiteralPath (Join-Path $pipelines 'buildTemplate.yml') -Raw | Should -BeExactly $before
        { Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName '../Prod' -PoolName Pool -CredentialDelivery AzureDevOps } |
            Should -Throw '*valid environment alias*'
    }
    It 'Scopes delta-report identifier groups idempotently and rejects retired delivery without changing files' {
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test -PoolName Pool -CredentialDelivery AzureDevOps
        $path = Join-Path $pipelines 'deltaReport.yml'
        $before = Get-Content -LiteralPath $path -Raw
        $yaml = $before | ConvertFrom-Yaml
        @($yaml.variables | Where-Object group | ForEach-Object group) | Should -Be @('M365DSC-Dev-Secrets','M365DSC-Test-Secrets')
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test -PoolName Pool -CredentialDelivery AzureDevOps
        (Get-Content -LiteralPath $path -Raw) | Should -BeExactly $before
        { Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test -PoolName Pool -CredentialDelivery KeyVault } |
            Should -Throw '*AzureDevOps*'
        (Get-Content -LiteralPath $path -Raw) | Should -BeExactly $before
    }
}

Describe 'Azure DevOps pipeline YAML preview' {
    BeforeAll {
        function New-DatumStructure { param($DefinitionFile) }
        function Get-M365DscProjectSecrets { param($Datum, $CredentialType) }
        function Set-VSTeamAccount { param($Account, $PersonalAccessToken) }
        function Get-VSTeamGitRepository { param($Name, $ProjectName) }
        function Invoke-VSTeamRequest { param($Url, $Area, $Id, $Version, $ProjectName, $Method, $ContentType, $Body) }
        $previewScript = "$PSScriptRoot\..\..\lab\Azure\21 Test Pipeline YAML.ps1"
    }
    BeforeEach {
        $global:M365DscTestPreviews = [System.Collections.Generic.List[object]]::new()
        Mock Import-Module {}
        $configuredEnvironments = [ordered]@{ Dev=@{}; Test=@{}; Prod=@{} }
        $pipelineNames = @('build','export','push','reapply','test','deltaReport')
        $pipelineDefinitions = @(for ($index = 0; $index -lt $pipelineNames.Count; $index++) {
            @{ id=($index + 1); name="M365DSC $($pipelineNames[$index])"; process=@{ type=2 }
                repository=@{ id='synthetic-repository-id'; type='TfsGit' } }
        })
        Mock New-DatumStructure { @{ Global = @{
            ProjectSettings = @{ OrganizationName='Synthetic'; ProjectName='Workshop'; RepositoryName='Workload'; PersonalAccessToken='synthetic-pat' }
            Azure = @{ Environments = $configuredEnvironments }
        } } }
        Mock Get-M365DscProjectSecrets { $Datum }
        Mock Set-VSTeamAccount {}
        Mock Get-VSTeamGitRepository { @{ id='synthetic-repository-id'; name='Workload' } }
        Mock Read-Host { throw "Unexpected prompt: $Prompt" }
        Mock Write-Host {}
        Mock Invoke-VSTeamRequest {
            if ($Method -eq 'Get')
            {
                if ($Url -match '/build/definitions/(\d+)\?')
                {
                    return $pipelineDefinitions | Where-Object id -EQ ([int]$Matches[1])
                }
                if ($Url -match '/stats/branches\?')
                {
                    return @{ value = @(@{ name='main' }, @{ name='feature/unified' }, @{ name='archive/old' }) }
                }
                @{ value = $pipelineDefinitions }
            }
            else
            {
                $Id | Should -Match '^\d+/preview$'
                $ContentType | Should -BeExactly 'application/json'
                $parsed = $Body | ConvertFrom-Json -AsHashtable
                foreach ($value in $parsed.templateParameters.Values)
                {
                    $value | Should -BeOfType string
                    $decoded = ConvertFrom-Json -InputObject $value -NoEnumerate
                    Should -ActualValue $decoded -BeOfType array
                }
                $global:M365DscTestPreviews.Add($parsed)
                @{ finalYaml = 'stages: []' }
            }

        }
    }
    AfterEach {
        Remove-Variable M365DscTestPreviews -Scope Global -ErrorAction SilentlyContinue
    }

    It 'Requests actual service compilation on the selected branch for all and individual selections without queuing runs' {
        & $previewScript -PipelineBranch feature/unified -EnvironmentName Dev,Prod
        $global:M365DscTestPreviews | Should -HaveCount 16
        foreach ($preview in $global:M365DscTestPreviews)
        {
            $preview.previewRun | Should -BeTrue
            $preview.resources.repositories.self.refName | Should -Be refs/heads/feature/unified
        }
        @($global:M365DscTestPreviews | Where-Object { $_.templateParameters.environments -ceq '["Dev","Prod"]' }) | Should -HaveCount 5
        @($global:M365DscTestPreviews | Where-Object { $_.templateParameters.environments -ceq '["Dev"]' }) | Should -HaveCount 5
        @($global:M365DscTestPreviews | Where-Object { $_.templateParameters.environments -ceq '["Prod"]' }) | Should -HaveCount 5
        @($global:M365DscTestPreviews | Where-Object { $_.templateParameters.Count -eq 0 }) | Should -HaveCount 1
    }

    It 'Does not report success if the service fails compilation or omits compiled YAML' {
        Mock Invoke-VSTeamRequest { @{ error = 'invalid pipeline' } } -ParameterFilter { $Method -eq 'Post' }
        { & $previewScript -PipelineBranch main -EnvironmentName Dev } | Should -Throw '*compiled YAML*'
        Mock Invoke-VSTeamRequest { throw 'Synthetic YAML compile failure' } -ParameterFilter { $Method -eq 'Post' }
        { & $previewScript -PipelineBranch main -EnvironmentName Dev } | Should -Throw '*Synthetic YAML compile failure*'
    }

    It 'Defaults omitted environments to every configured environment without requesting input' {
        & $previewScript -PipelineBranch feature/unified
        $global:M365DscTestPreviews | Should -HaveCount 21
        @($global:M365DscTestPreviews | Where-Object { $_.templateParameters.environments -ceq '["Dev","Test","Prod"]' }) | Should -HaveCount 5
        foreach ($environment in $configuredEnvironments.Keys)
        {
            $selection = ConvertTo-Json -InputObject @($environment) -Compress
            @($global:M365DscTestPreviews | Where-Object { $_.templateParameters.environments -ceq $selection }) | Should -HaveCount 5
        }
        Should -Invoke Read-Host -Times 0 -Exactly
    }

    It 'Lists all hosted branches and previews the numbered selection' {
        Mock Read-Host { '2' } -ParameterFilter { $Prompt -like 'Select pipeline branch*' }
        & $previewScript -EnvironmentName Test
        foreach ($preview in $global:M365DscTestPreviews)
        {
            $preview.resources.repositories.self.refName | Should -Be refs/heads/feature/unified
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq '[1] archive/old' }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq '[2] feature/unified' }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq '[3] main' }
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Select pipeline branch*' }
    }

    It 'Cancels hosted branch selection before requesting any YAML previews' {
        Mock Read-Host { 'q' } -ParameterFilter { $Prompt -like 'Select pipeline branch*' }
        { & $previewScript } | Should -Throw '*Input cancelled*'
        $global:M365DscTestPreviews | Should -HaveCount 0
        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Rejects an unknown environment before authenticating or requesting previews' {
        { & $previewScript -EnvironmentName Unknown -PipelineBranch main } | Should -Throw '*Unknown environments: Unknown*'
        Should -Invoke Set-VSTeamAccount -Times 0 -Exactly
        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly
    }

    It 'Rejects an empty configured environment list instead of validating an empty selection' {
        $configuredEnvironments.Clear()
        { & $previewScript -PipelineBranch main } | Should -Throw '*Configure at least one environment*'
        Should -Invoke Set-VSTeamAccount -Times 0 -Exactly
        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly
    }
}

Describe 'Public pipeline configuration synchronization' {
    BeforeEach {
        $source = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $configurationDirectory = Join-Path $source 'source\Global'
        New-Item -ItemType Directory -Path $configurationDirectory -Force | Out-Null
        $settings = @{ PersonalAccessToken = '<from secret storage>'; BuildAgents = @{ Password = '<from secret storage>' } }
        $azure = @{ Environments = @{ Dev = @{
            AzTenantName = 'synthetic.onmicrosoft.com'; HasSharePointOnline = $false; HasExchangeOnline = $false
            Identities = @(@{ Name = 'M365DscExportApplication' })
        } } }
    }
    It 'Copies the name-only tenant manifest without a metadata JSON resource' {
        $settings | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'ProjectSettings.yml')
        $azure | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'Azure.yml')
        Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target
        $copied = Get-Content (Join-Path $target 'source\Global\Azure.yml') -Raw | ConvertFrom-Yaml
        $copied.Environments.Dev.AzTenantName | Should -Be $azure.Environments.Dev.AzTenantName
        @($copied.Environments.Dev.Identities[0].Keys) | Should -Be @('Name')
        @(Get-ChildItem $target -Recurse -File) | Should -HaveCount 2
    }
    It 'Rejects plaintext <Field> before creating any target configuration' -ForEach @(
        @{ Field = 'PAT' }, @{ Field = 'worker password' }, @{ Field = 'application secret' }
    ) {
        switch ($Field)
        {
            PAT { $settings.PersonalAccessToken = 'synthetic-plaintext' }
            'worker password' { $settings.BuildAgents.Password = 'synthetic-plaintext' }
            'application secret' { $azure.Environments.Dev.Identities[0].ApplicationSecret = 'synthetic-plaintext' }
        }
        $settings | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'ProjectSettings.yml')
        $azure | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'Azure.yml')
        { Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target } | Should -Throw '*must*'
        Test-Path $target | Should -BeFalse
    }
    It 'Rejects discovered identifiers before copying the public configuration' {
        $azure.Environments.Dev.AzTenantId = '01234567-89ab-cdef-0123-456789abcdef'
        $settings | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'ProjectSettings.yml')
        $azure | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'Azure.yml')
        { Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target } | Should -Throw '*only tenant names*'
        Test-Path $target | Should -BeFalse
    }
    It 'Rejects malformed public mappings before creating target files: <Field>' -ForEach @(
        @{ Field = 'ProjectSettings' }
        @{ Field = 'Azure' }
    ) {
        $settings | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'ProjectSettings.yml')
        $azure | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'Azure.yml')
        if ($Field -eq 'ProjectSettings') { 'not-a-mapping' | Set-Content (Join-Path $configurationDirectory 'ProjectSettings.yml') }
        else { @{ Environments = @{} } | ConvertTo-Yaml | Set-Content (Join-Path $configurationDirectory 'Azure.yml') }

        { Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target } | Should -Throw '*mapping*'

        Test-Path $target | Should -BeFalse
    }

    It 'Updates existing template values and KDBX identifiers without changing formatting or adding properties: BOM=<HasBom>' -ForEach @(
        @{ HasBom = $false }, @{ HasBom = $true }
    ) {
        $settings.ProjectName = "Current's project"
        $settings.OrganizationName = 'CurrentOrganization'
        $settings.NumbertOfBuildAgents = 3
        $settings.GithubLocalPath = 'C:\synthetic\github'
        $azure.Environments.Dev.HasSharePointOnline = $true
        $azure.Environments.Dev.Identities = @(@{ Name = 'Setup' }, @{ Name = 'Export' })
        $settings | ConvertTo-Yaml | Set-Content "$configurationDirectory\ProjectSettings.yml"
        $azure | ConvertTo-Yaml | Set-Content "$configurationDirectory\Azure.yml"
        New-Item -ItemType Directory -Path "$target\source\Global" -Force | Out-Null
        $projectTemplate = @'
# Original project template
OrganizationName: "<OrganizationName>" # organization
ProjectName: '<ProjectName>'
PersonalAccessToken: <PersonalAccessToken>
NumbertOfBuildAgents: 4
BuildAgents:
  Password: <Password>
CustomProperty: keep-me
'@ -replace "`r?`n", "`r`n"
        $azureTemplate = @'
# Original tenant template
Environments:
  Dev:
    AzTenantName: '<TenantFQDN>' # tenant
    AzTenantId: <TenantId>
    AzSubscriptionId: <SubscriptionId>
    HasExchangeOnline: false
    HasSharePointOnline: false
    Identities:
    - Name: Export
      ApplicationId: <ExportId>
      CertificateThumbprint: '<Thumbprint>'
    - Name: Setup
      ApplicationId: <SetupId>
      ApplicationSecret: <ApplicationSecret>
'@ -replace "`r?`n", "`r`n"
        $projectPath = "$target\source\Global\ProjectSettings.yml"
        $azureTargetPath = "$target\source\Global\Azure.yml"
        $encoding = [Text.UTF8Encoding]::new($HasBom)
        [IO.File]::WriteAllText($projectPath, $projectTemplate, $encoding)
        [IO.File]::WriteAllText($azureTargetPath, $azureTemplate, $encoding)
        Mock Get-M365DscPipelineEnvironmentMetadata {
            @{
                AzTenantId = '11111111-2222-3333-4444-555555555555'
                AzSubscriptionId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
                Identities = @(
                    @{ Name = 'Setup'; ApplicationId = '22222222-3333-4444-5555-666666666666'; ApplicationSecret = 'synthetic-private-value' }
                    @{ Name = 'Export'; ApplicationId = '33333333-4444-5555-6666-777777777777'; CertificateThumbprint = ('B' * 40) }
                )
            }
        }

        Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target -IncludeMetadata

        $expectedProject = $projectTemplate.Replace('<OrganizationName>', 'CurrentOrganization').
            Replace('<ProjectName>', "Current''s project").Replace('NumbertOfBuildAgents: 4', 'NumbertOfBuildAgents: 3')
        $expectedAzure = $azureTemplate.Replace('<TenantFQDN>', 'synthetic.onmicrosoft.com').
            Replace('<TenantId>', '11111111-2222-3333-4444-555555555555').
            Replace('<SubscriptionId>', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee').
            Replace('HasSharePointOnline: false', 'HasSharePointOnline: true').
            Replace('<ExportId>', '33333333-4444-5555-6666-777777777777').
            Replace('<SetupId>', '22222222-3333-4444-5555-666666666666').
            Replace('<Thumbprint>', ('B' * 40))
        [IO.File]::ReadAllText($projectPath) | Should -BeExactly $expectedProject
        [IO.File]::ReadAllText($azureTargetPath) | Should -BeExactly $expectedAzure
        $bytes = [IO.File]::ReadAllBytes($projectPath)
        ($bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) | Should -Be $HasBom
        $expectedAzure | Should -Not -Match 'synthetic-private-value'
        Should -Invoke Get-M365DscPipelineEnvironmentMetadata -Times 1 -Exactly
    }

    It 'Restores original credential placeholders while preserving other local template edits' {
        $settings.ProjectName = 'CurrentProject'
        $settings | ConvertTo-Yaml | Set-Content "$configurationDirectory\ProjectSettings.yml"
        $azure | ConvertTo-Yaml | Set-Content "$configurationDirectory\Azure.yml"
        New-Item -ItemType Directory -Path "$target\source\Global" -Force | Out-Null
        $projectText = "# Original template`nProjectName: OriginalProject`nPersonalAccessToken: '<PAT>' # protected`nBuildAgents:`n  Password: '<Password>'`nCustomProperty: upstream`n"
        [IO.File]::WriteAllText("$target\source\Global\ProjectSettings.yml", $projectText)
        git init --quiet --initial-branch=main $target
        git -C $target add --all
        git -C $target -c user.name=Fixture -c user.email=fixture@example.invalid commit --quiet -m 'Original template' `
            -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>'
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit the original YAML fixture.' }
        git -C $target update-ref refs/bootstrap/github-selected HEAD
        if ($LASTEXITCODE -ne 0) { throw 'Could not record the selected YAML fixture revision.' }
        $localText = $projectText.Replace('<PAT>', 'synthetic-plaintext-pat').
            Replace('<Password>', 'synthetic-plaintext-password').Replace('upstream', 'local-edit')
        [IO.File]::WriteAllText("$target\source\Global\ProjectSettings.yml", $localText)
        git -C $target add --all
        git -C $target -c user.name=Fixture -c user.email=fixture@example.invalid commit --quiet -m 'Synthetic legacy configuration' `
            -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>'
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit the synthetic legacy YAML fixture.' }

        Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target

        $expected = $projectText.Replace('OriginalProject', 'CurrentProject').Replace('upstream', 'local-edit')
        [IO.File]::ReadAllText("$target\source\Global\ProjectSettings.yml") | Should -BeExactly $expected
        $null = Update-M365DscYamlScalarValues -Text $expected -Values @{}
    }

    It 'Does not restore credentials from an unsafe or missing original placeholder: <TemplateCredential>' -ForEach @(
        @{ TemplateCredential = 'synthetic-upstream-plaintext' }
        @{ TemplateCredential = $null }
    ) {
        $template = if ($null -eq $TemplateCredential) { @{} } else { @{ PersonalAccessToken = $TemplateCredential } }
        { Update-M365DscYamlScalarValues -Text 'PersonalAccessToken: synthetic-local-plaintext' -Values @{} -CredentialTemplateValues $template } |
            Should -Throw '*credential placeholder*'
    }

    It 'Restores identity credential placeholders by name rather than sequence position' {
        $text = "Identities:`n- Name: Export`n  ApplicationSecret: 'synthetic-export-secret'`n- Name: Setup`n  ApplicationSecret: 'synthetic-setup-secret'`n"
        $template = @{ Identities = @(
            @{ Name = 'Setup'; ApplicationSecret = '<SetupSecret>' }
            @{ Name = 'Export'; ApplicationSecret = '<ExportSecret>' }
        ) }

        $updated = Update-M365DscYamlScalarValues -Text $text -Values @{} -CredentialTemplateValues $template

        $expected = $text.Replace('synthetic-export-secret', '<ExportSecret>').
            Replace('synthetic-setup-secret', '<SetupSecret>')
        $updated | Should -BeExactly $expected
    }

    It 'Fills public values before registration and KDBX identifiers afterwards without changing either schema' {
        $settings.ProjectName = 'CurrentProject'
        $settings.CustomizeWorkload = $false
        $settings | ConvertTo-Yaml | Set-Content "$configurationDirectory\ProjectSettings.yml"
        $azure | ConvertTo-Yaml | Set-Content "$configurationDirectory\Azure.yml"
        $operatorSettings = [IO.File]::ReadAllText("$configurationDirectory\ProjectSettings.yml")
        $operatorAzure = [IO.File]::ReadAllText("$configurationDirectory\Azure.yml")
        New-Item -ItemType Directory -Path "$target\source\Global" -Force | Out-Null
        $projectTemplate = "# Workload settings`nProjectName: '<ProjectName>'`nWorkloadOnly: preserve-me`n"
        $tenantTemplate = @'
# Workload tenants
Environments:
  Dev:
    AzTenantName: '<TenantFQDN>'
    AzTenantId: <TenantId>
    Identities:
    - Name: M365DscExportApplication
      ApplicationId: <ApplicationId>
      CertificateThumbprint: '<Thumbprint>'
      ApplicationSecret: <ApplicationSecret>
'@
        [IO.File]::WriteAllText("$target\source\Global\ProjectSettings.yml", $projectTemplate)
        [IO.File]::WriteAllText("$target\source\Global\Azure.yml", $tenantTemplate)
        Mock Get-M365DscPipelineEnvironmentMetadata { $null }

        Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target -IncludeMetadata

        $firstTenant = $tenantTemplate.Replace('<TenantFQDN>', 'synthetic.onmicrosoft.com')
        [IO.File]::ReadAllText("$target\source\Global\Azure.yml") | Should -BeExactly $firstTenant
        Mock Get-M365DscPipelineEnvironmentMetadata {
            @{
                AzTenantName = 'synthetic.onmicrosoft.com'
                AzTenantId = '11111111-2222-3333-4444-555555555555'
                Identities = @(@{
                    Name = 'M365DscExportApplication'
                    ApplicationId = '22222222-3333-4444-5555-666666666666'
                    CertificateThumbprint = ('B' * 40)
                    ApplicationSecret = 'synthetic-private-secret'
                })
            }
        }

        Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target -IncludeMetadata

        $expectedTenant = $firstTenant.Replace('<TenantId>', '11111111-2222-3333-4444-555555555555').
            Replace('<ApplicationId>', '22222222-3333-4444-5555-666666666666').Replace('<Thumbprint>', ('B' * 40))
        [IO.File]::ReadAllText("$target\source\Global\Azure.yml") | Should -BeExactly $expectedTenant
        [IO.File]::ReadAllText("$target\source\Global\ProjectSettings.yml") |
            Should -BeExactly $projectTemplate.Replace('<ProjectName>', 'CurrentProject')
        [IO.File]::ReadAllText("$configurationDirectory\ProjectSettings.yml") | Should -BeExactly $operatorSettings
        [IO.File]::ReadAllText("$configurationDirectory\Azure.yml") | Should -BeExactly $operatorAzure
    }

    It 'Rejects existing plaintext secrets in unmapped target sections before writing either YAML file' {
        $settings.ProjectName = 'ChangedProject'
        $settings | ConvertTo-Yaml | Set-Content "$configurationDirectory\ProjectSettings.yml"
        $azure | ConvertTo-Yaml | Set-Content "$configurationDirectory\Azure.yml"
        New-Item -ItemType Directory -Path "$target\source\Global" -Force | Out-Null
        $projectText = "ProjectName: OriginalProject`n"
        $targetAzureText = "Environments: {}`nCustomCredentials:`n  ClientSecret: synthetic-plaintext`n"
        [IO.File]::WriteAllText("$target\source\Global\ProjectSettings.yml", $projectText)
        [IO.File]::WriteAllText("$target\source\Global\Azure.yml", $targetAzureText)

        { Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target } |
            Should -Throw '*credential placeholder*'

        [IO.File]::ReadAllText("$target\source\Global\ProjectSettings.yml") | Should -BeExactly $projectText
        [IO.File]::ReadAllText("$target\source\Global\Azure.yml") | Should -BeExactly $targetAzureText
    }

    It 'Rejects live credentials before any configuration commit or push' {
        $settings.PersonalAccessToken = 'synthetic-plaintext'
        New-Item -ItemType Directory -Path "$target\source\Global" -Force | Out-Null
        $settings | ConvertTo-Yaml | Set-Content "$target\source\Global\ProjectSettings.yml"
        $azure | ConvertTo-Yaml | Set-Content "$target\source\Global\Azure.yml"
        Mock git { throw 'Credential-bearing YAML must not reach Git mutation.' }

        { Publish-M365DscPipelinePublicConfiguration -RepositoryRoot $target -Branch main } |
            Should -Throw '*credential placeholder*'
        Should -Invoke git -Times 0
    }

    It 'Preserves the workload identity schema independently of upstream and operator schemas: <MissingPosition>' -ForEach @(
        @{ MissingPosition = 'First' }
        @{ MissingPosition = 'Last' }
    ) {
        $settings | ConvertTo-Yaml | Set-Content "$configurationDirectory\ProjectSettings.yml"
        $azure | ConvertTo-Yaml | Set-Content "$configurationDirectory\Azure.yml"
        New-Item -ItemType Directory -Path "$target\source\Global" -Force | Out-Null
        $export = "    - Name: M365DscExportApplication`n      ApplicationId: <ExportId>`n"
        $managed = "    - Name: ManagedIdentity`n      IsManagedIdentity: true`n      ApplicationId: <ManagedId>`n"
        $header = "# Upstream template`nEnvironments:`n  Dev:`n    AzTenantName: <TenantFQDN>`n    AzTenantId: <TenantId>`n    HasExchangeOnline: false`n    HasSharePointOnline: false`n    Identities:`n"
        $original = $header + $(if ($MissingPosition -eq 'First') { $managed + $export } else { $export + $managed })
        $tenantPath = "$target\source\Global\Azure.yml"
        [IO.File]::WriteAllText($tenantPath, $original)
        git init --quiet --initial-branch=main $target
        git -C $target add --all
        git -C $target -c user.name=Fixture -c user.email=fixture@example.invalid commit --quiet -m 'Original tenant template' `
            -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>'
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit the original tenant fixture.' }
        $tenantId = '11111111-2222-3333-4444-555555555555'
        $exportId = '22222222-3333-4444-5555-666666666666'
        $current = ($header + $export + "      WorkloadOnly: keep-me # custom field`n").
            Replace('<TenantId>', $tenantId).Replace('<ExportId>', $exportId)
        [IO.File]::WriteAllText($tenantPath, $current)

        Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target

        $expected = $current.Replace('<TenantFQDN>', 'synthetic.onmicrosoft.com')
        [IO.File]::ReadAllText($tenantPath) | Should -BeExactly $expected
    }

    It 'Fills existing workload settings without replacing their schema: <PreviousCopy>' -ForEach @(
        @{ PreviousCopy = 'Exact' }
        @{ PreviousCopy = 'WithoutGithubLocalPath' }
        @{ PreviousCopy = 'CustomProperty' }
        @{ PreviousCopy = 'MissingProjectName' }
        @{ PreviousCopy = 'InvalidBuildAgents' }
    ) {
        $settings.ProjectName = 'CurrentProject'
        $settings.GithubLocalPath = 'C:\synthetic\github'
        $settings | ConvertTo-Yaml | Set-Content "$configurationDirectory\ProjectSettings.yml"
        $azure | ConvertTo-Yaml | Set-Content "$configurationDirectory\Azure.yml"
        New-Item -ItemType Directory -Path "$target\source\Global" -Force | Out-Null
        $projectText = "# Original template`nProjectName: '<ProjectName>'`nPersonalAccessToken: <PAT>`nOriginalOnly: preserved`n"
        $tenantText = "# Original tenant`nEnvironments:`n  Dev:`n    AzTenantName: '<TenantFQDN>'`n    AzTenantId: <TenantId>`n"
        [IO.File]::WriteAllText("$target\source\Global\ProjectSettings.yml", $projectText)
        [IO.File]::WriteAllText("$target\source\Global\Azure.yml", $tenantText)
        git init --quiet --initial-branch=main $target
        git -C $target -c user.name=Fixture -c user.email=fixture@example.invalid add --all
        git -C $target -c user.name=Fixture -c user.email=fixture@example.invalid commit --quiet -m 'Original template' `
            -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>'
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit the original YAML fixture.' }
        Copy-Item -LiteralPath "$configurationDirectory\ProjectSettings.yml", "$configurationDirectory\Azure.yml" `
            -Destination "$target\source\Global" -Force
        $previousSettings = Get-Content "$target\source\Global\ProjectSettings.yml" -Raw | ConvertFrom-Yaml
        if ($PreviousCopy -ne 'Exact') { $previousSettings.Remove('GithubLocalPath') }
        switch ($PreviousCopy)
        {
            CustomProperty { $previousSettings.CustomProperty = 'keep-custom-edit' }
            MissingProjectName { $previousSettings.Remove('ProjectName') }
            InvalidBuildAgents { $previousSettings.BuildAgents = 'not-a-mapping' }
        }
        $previousSettings | ConvertTo-Yaml | Set-Content "$target\source\Global\ProjectSettings.yml"

        $previousTenantText = [IO.File]::ReadAllText("$target\source\Global\Azure.yml")
        if ($PreviousCopy -eq 'InvalidBuildAgents')
        {
            $previousProjectText = [IO.File]::ReadAllText("$target\source\Global\ProjectSettings.yml")
            $previousTenantText = [IO.File]::ReadAllText("$target\source\Global\Azure.yml")
            { Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target } |
                Should -Throw '*Cannot replace a workload scalar*'
            [IO.File]::ReadAllText("$target\source\Global\ProjectSettings.yml") | Should -BeExactly $previousProjectText
            [IO.File]::ReadAllText("$target\source\Global\Azure.yml") | Should -BeExactly $previousTenantText
            return
        }

        Sync-M365DscPipelinePublicConfiguration -SourceRoot $source -TargetRoot $target

        $filledSettings = Get-Content "$target\source\Global\ProjectSettings.yml" -Raw | ConvertFrom-Yaml
        $filledSettings.Count | Should -Be $previousSettings.Count
        foreach ($key in $previousSettings.Keys)
        {
            $filledSettings.Contains($key) | Should -BeTrue
        }
        if ($PreviousCopy -eq 'CustomProperty') { $filledSettings.CustomProperty | Should -Be 'keep-custom-edit' }
        if ($PreviousCopy -eq 'MissingProjectName') { $filledSettings.Contains('ProjectName') | Should -BeFalse }
        [IO.File]::ReadAllText("$target\source\Global\Azure.yml") |
            Should -BeExactly $previousTenantText
    }
}

Describe 'Pipeline preview HTTP transport' {
    BeforeAll {
        Import-Module VSTeam -RequiredVersion 7.15.2 -ErrorAction Stop
    }
    BeforeEach {
        $script:previousTeamPat = $env:TEAM_PAT
        $script:previousTeamAccount = $env:TEAM_ACCT
        $script:previousTeamToken = $env:TEAM_TOKEN
        $script:previousTeamVersion = $env:TEAM_VERSION
        $script:previousAccount = [vsteam_lib.Versions]::Account
        $script:previousDefaults = $global:PSDefaultParameterValues
        $env:TEAM_PAT = 'synthetic'
        $global:PSDefaultParameterValues = @{ 'Invoke-VSTeamRequest:ContentType' = 'application/x-www-form-urlencoded' }
        Mock _hasAccount -ModuleName VSTeam {}
        Mock _getVSTeamAPIVersion -ModuleName VSTeam { 'VSTS' }
        Mock Set-VSTeamAPIVersion -ModuleName VSTeam {}
        Mock Clear-VSTeamDefaultProject -ModuleName VSTeam {}
        Mock _invalidate -ModuleName VSTeam {}
        Mock Invoke-RestMethod -ModuleName VSTeam {
            param($Uri, $Method, $ContentType, $Body)
            if ([string]$Uri -match '/_apis/projects\?')
            {
                return @{ count = 1; value = @(@{ id = '11111111-2222-3333-4444-555555555555'; name = 'Workshop'; state = 'wellFormed' }) }
            }
            $Uri | Should -BeExactly 'https://dev.azure.com/Synthetic/Workshop/_apis/pipelines/42/preview?api-version=7.1'
            [string]$Method | Should -Be Post
            $ContentType | Should -BeExactly application/json
            $Body | Should -BeOfType string
            $parsed = $Body | ConvertFrom-Json -AsHashtable
            $parsed | Should -BeOfType hashtable
            $parsed.previewRun | Should -BeTrue
            $parsed.templateParameters.environments | Should -BeOfType string
            $parsed.templateParameters.environments | Should -BeExactly '["Dev","Prod"]'
            (ConvertFrom-Json -InputObject $parsed.templateParameters.environments -NoEnumerate) | Should -Be @('Dev', 'Prod')
            $parsed.resources.repositories.self.refName | Should -Be refs/heads/feature/unified
            @{ finalYaml = 'stages: []' }
        }
    }
    AfterEach {
        $env:TEAM_PAT = $script:previousTeamPat
        $env:TEAM_ACCT = $script:previousTeamAccount
        $env:TEAM_TOKEN = $script:previousTeamToken
        $env:TEAM_VERSION = $script:previousTeamVersion
        [vsteam_lib.Versions]::Account = $script:previousAccount
        $global:PSDefaultParameterValues = $script:previousDefaults
    }
    It 'Sends a JSON object to the preview action through the installed VSTeam client despite conflicting defaults' {
        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot '..\..\lab\Azure\21 Test Pipeline YAML.ps1'), [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $request = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Invoke-VSTeamRequest' -and
            $node.Extent.Text -match '-Method Post'
        }, $true)
        $pipeline = @(@{ id = 42 })
        $settings = @{ OrganizationName = 'Synthetic'; ProjectName = 'Workshop'; PersonalAccessToken = 'synthetic' }
        $accountSetup = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Set-VSTeamAccount'
        }, $true)
        $setupCommand = $accountSetup.Extent.Text -replace '^Set-VSTeamAccount', 'VSTeam\Set-VSTeamAccount'
        & ([scriptblock]::Create($setupCommand))
        $body = @{
            previewRun = $true
            templateParameters = @{ environments = ConvertTo-Json -InputObject @('Dev', 'Prod') -Compress }
            resources = @{ repositories = @{ self = @{ refName = 'refs/heads/feature/unified' } } }
        } | ConvertTo-Json -Depth 10 -Compress
        $command = $request.Extent.Text -replace '^Invoke-VSTeamRequest', 'VSTeam\Invoke-VSTeamRequest'

        $preview = & ([scriptblock]::Create($command))

        $preview.finalYaml | Should -BeExactly 'stages: []'
        Should -Invoke Invoke-RestMethod -ModuleName VSTeam -Times 1 -Exactly -ParameterFilter { [string]$Method -eq 'Post' }
    }
}
