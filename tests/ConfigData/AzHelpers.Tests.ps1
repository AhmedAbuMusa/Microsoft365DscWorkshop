BeforeAll {
    $requiredModulesPath = (Resolve-Path -Path $PSScriptRoot\..\..\output\RequiredModules).Path
    if ($env:PSModulePath -notlike "*$requiredModulesPath*")
    {
        $env:PSModulePath = $env:PSModulePath + [IO.Path]::PathSeparator + $requiredModulesPath
    }

    $requiredModules = Import-PowerShellDataFile -Path $PSScriptRoot\..\..\RequiredModules.psd1

    # Importing a binary Az or Graph module into a session that already holds it fails with
    # 'Assembly with same name is already loaded'. The build session loads Az before 'TestConfigData'
    # runs, so take whatever is loaded and pin the version only for a session that has none.
    $moduleNames = 'Az.Accounts',
    'Az.Compute',
    'Az.Resources',
    'Microsoft.Graph.Authentication',
    'Microsoft.Graph.Applications',
    'Microsoft.Graph.Identity.DirectoryManagement',
    'Microsoft.Graph.Identity.Governance',
    'ExchangeOnlineManagement'

    foreach ($moduleName in $moduleNames)
    {
        if (Get-Module -Name $moduleName)
        {
            continue
        }

        $requiredVersion = $requiredModules[$moduleName]
        if ($requiredVersion -is [hashtable])
        {
            $requiredVersion = $requiredVersion.Version
        }

        if ($requiredVersion -and $requiredVersion -ne 'latest')
        {
            Import-Module -Name $moduleName -RequiredVersion $requiredVersion
        }
        else
        {
            Import-Module -Name $moduleName
        }
    }

    Import-Module -Name $PSScriptRoot\..\..\lab\AutomatedLab\AzHelpers.psm1 -Force
}

Describe 'Agent VM naming and selection' {
    It 'Should return the canonical hyphenated resource group and stable VM and identity names' {
        Get-M365DscAgentResourceGroupName -ProjectName 'DSC' -EnvironmentName 'Dev' |
            Should -Be 'DSC-Dev-rg'
        Get-M365DscAgentVmName -ProjectName 'DSC' -EnvironmentName 'Dev' |
            Should -Be 'LcmDSCDev'
        Get-M365DscAgentIdentityName -ProjectName 'DSC' -EnvironmentName 'Dev' |
            Should -Be 'M365DscLcmDSCDevIdentity'
    }

    It 'Should prefer a VM in the canonical resource group when names are duplicated' {
        InModuleScope -ModuleName AzHelpers {
            Mock -CommandName Get-AzVM -MockWith {
                [pscustomobject]@{ Name = 'LcmDSCDev'; ResourceGroupName = 'DSCDev' }
                [pscustomobject]@{ Name = 'LcmDSCDev'; ResourceGroupName = 'DSC-Dev-rg' }
            }

            $vm = Get-M365DscAgentVm -ProjectName 'DSC' -EnvironmentName 'Dev'

            $vm.ResourceGroupName | Should -Be 'DSC-Dev-rg'
        }
    }

    It 'Should retain compatibility with a uniquely named legacy AutomatedLab resource group' {
        InModuleScope -ModuleName AzHelpers {
            Mock -CommandName Get-AzVM -MockWith {
                [pscustomobject]@{ Name = 'LcmDSCDev'; ResourceGroupName = 'DSCDev' }
            }

            $vm = Get-M365DscAgentVm -ProjectName 'DSC' -EnvironmentName 'Dev'

            $vm.ResourceGroupName | Should -Be 'DSCDev'
        }
    }

    It 'Should return null when no VM with the expected name exists' {
        InModuleScope -ModuleName AzHelpers {
            Mock -CommandName Get-AzVM -MockWith {}

            Get-M365DscAgentVm -ProjectName 'DSC' -EnvironmentName 'Dev' |
                Should -BeNullOrEmpty
        }
    }

    It 'Should reject duplicate VM names when neither canonical resource group is present' {
        InModuleScope -ModuleName AzHelpers {
            Mock -CommandName Get-AzVM -MockWith {
                [pscustomobject]@{ Name = 'LcmDSCDev'; ResourceGroupName = 'OtherGroup1' }
                [pscustomobject]@{ Name = 'LcmDSCDev'; ResourceGroupName = 'OtherGroup2' }
            }

            { Get-M365DscAgentVm -ProjectName 'DSC' -EnvironmentName 'Dev' } |
                Should -Throw '*could not uniquely select the canonical or legacy resource group*'
        }
    }
}

Describe 'Connect-M365DscAzure' -Tag Integration {
    BeforeEach {
        Mock -CommandName Connect-AzAccount -ModuleName AzHelpers -MockWith {
            [pscustomobject]@{
                Context = [pscustomobject]@{
                    Subscription = [pscustomobject]@{
                        Name = 'Configured subscription'
                        Id   = '9522bd96-d34f-4910-9667-0517ab5dc595'
                    }
                    Account      = [pscustomobject]@{
                        Id = 'test-application'
                    }
                }
            }
        }
        Mock -CommandName Get-AzAccessToken -ModuleName AzHelpers -MockWith {
            $token = [securestring]::new()
            foreach ($character in 'token'.ToCharArray())
            {
                $token.AppendChar($character)
            }
            $token.MakeReadOnly()

            [pscustomobject]@{
                Token = $token
            }
        }
        Mock -CommandName Connect-MgGraph -ModuleName AzHelpers
        Mock -CommandName Get-MgContext -ModuleName AzHelpers -MockWith {
            [pscustomobject]@{
                TenantId = 'b246c1af-87ab-41d8-9812-83cd5ff534cb'
                ClientId = 'test-application'
            }
        }
    }

    It 'Should select the configured subscription when using an application secret' {
        $secret = [securestring]::new()
        foreach ($character in 'secret'.ToCharArray())
        {
            $secret.AppendChar($character)
        }
        $secret.MakeReadOnly()

        Connect-M365DscAzure `
            -TenantId 'b246c1af-87ab-41d8-9812-83cd5ff534cb' `
            -SubscriptionId '9522bd96-d34f-4910-9667-0517ab5dc595' `
            -ServicePrincipalId 'test-application' `
            -ServicePrincipalSecret $secret

        Should -Invoke -CommandName Connect-AzAccount -ModuleName AzHelpers -Times 1 -Exactly -ParameterFilter {
            $Tenant -eq 'b246c1af-87ab-41d8-9812-83cd5ff534cb' -and
            $Subscription -eq '9522bd96-d34f-4910-9667-0517ab5dc595' -and
            $ServicePrincipal
        }
    }

    It 'Should select the configured subscription when using a certificate' {
        Connect-M365DscAzure `
            -TenantId 'b246c1af-87ab-41d8-9812-83cd5ff534cb' `
            -SubscriptionId '9522bd96-d34f-4910-9667-0517ab5dc595' `
            -ServicePrincipalId 'test-application' `
            -CertificateThumbprint '0123456789ABCDEF0123456789ABCDEF01234567'

        Should -Invoke -CommandName Connect-AzAccount -ModuleName AzHelpers -Times 1 -Exactly -ParameterFilter {
            $Tenant -eq 'b246c1af-87ab-41d8-9812-83cd5ff534cb' -and
            $Subscription -eq '9522bd96-d34f-4910-9667-0517ab5dc595' -and
            $ApplicationId -eq 'test-application' -and
            $CertificateThumbprint -eq '0123456789ABCDEF0123456789ABCDEF01234567'
        }
    }
}




Describe 'Get-M365DscIdentity' {
    It 'Should translate Graph authentication errors without binding their type' {
        InModuleScope -ModuleName AzHelpers {
            $authenticationExceptionType = [AppDomain]::CurrentDomain.GetAssemblies() |
                ForEach-Object { $_.GetType('Microsoft.Graph.PowerShell.AuthenticationException', $false) } |
                Where-Object { $null -ne $_ } |
                Select-Object -First 1

            $authenticationException = [Activator]::CreateInstance(
                $authenticationExceptionType,
                @('Graph authentication failed', [System.Exception]::new('Not authenticated'))
            )
            Mock -CommandName Get-MgApplication -MockWith {
                throw $authenticationException
            }

            $errorRecord = $null
            try
            {
                Get-M365DscIdentity -Name 'TestApp'
            }
            catch
            {
                $errorRecord = $_
            }

            $errorRecord | Should -Not -BeNull
            $errorRecord.ErrorDetails.Message | Should -Be "You are not connected to the Microsoft Graph. Please run 'Connect-M365Dsc'."
        }
    }

    It 'Should preserve non-authentication Graph errors' {
        InModuleScope -ModuleName AzHelpers {
            Mock -CommandName Get-MgApplication -MockWith {
                throw [System.InvalidOperationException]::new('Graph API unavailable')
            }

            { Get-M365DscIdentity -Name 'TestApp' } | Should -Throw '*Graph API unavailable*'
        }
    }
}

Describe 'Test-M365DscExchangeOnlineLicense' -Tag Integration {
    BeforeEach {
        Mock -CommandName Get-MgContext -ModuleName AzHelpers -MockWith {
            [pscustomobject]@{ TenantId = 'b246c1af-87ab-41d8-9812-83cd5ff534cb' }
        }
        Mock -CommandName Get-MgServicePrincipal -ModuleName AzHelpers -MockWith {
            [pscustomobject]@{ AppId = '00000002-0000-0ff1-ce00-000000000000'; AccountEnabled = $true }
        }
        Mock -CommandName Get-MgSubscribedSku -ModuleName AzHelpers -MockWith {
            [pscustomobject]@{
                ServicePlans = @(
                    [pscustomobject]@{ ServicePlanName = 'EXCHANGE_S_FOUNDATION'; ProvisioningStatus = 'Success' }
                    [pscustomobject]@{ ServicePlanName = 'EXCHANGE_S_ENTERPRISE'; ProvisioningStatus = 'Success' }
                )
            }
        }
    }

    It 'Should report a licensed tenant' {
        Test-M365DscExchangeOnlineLicense | Should -BeTrue
    }

    It 'Should report an unlicensed tenant when the Exchange Online service principal is disabled' {
        # This is the state of a tenant whose Microsoft 365 subscription has lapsed.
        Mock -CommandName Get-MgServicePrincipal -ModuleName AzHelpers -MockWith {
            [pscustomobject]@{ AppId = '00000002-0000-0ff1-ce00-000000000000'; AccountEnabled = $false }
        }

        Test-M365DscExchangeOnlineLicense | Should -BeFalse
    }

    It "Should report an unlicensed tenant when only 'EXCHANGE_S_FOUNDATION' is provisioned" {
        # 'EXCHANGE_S_FOUNDATION' ships with almost every SKU and grants no Exchange Online mailbox.
        Mock -CommandName Get-MgSubscribedSku -ModuleName AzHelpers -MockWith {
            [pscustomobject]@{
                ServicePlans = @(
                    [pscustomobject]@{ ServicePlanName = 'EXCHANGE_S_FOUNDATION'; ProvisioningStatus = 'Success' }
                )
            }
        }

        Test-M365DscExchangeOnlineLicense | Should -BeFalse
    }
}

Describe 'Connect-M365Dsc' -Tag Integration {
    BeforeEach {
        Mock -CommandName Disconnect-M365Dsc -ModuleName AzHelpers
        Mock -CommandName Connect-M365DscAzure -ModuleName AzHelpers
        Mock -CommandName Connect-M365DscExchangeOnline -ModuleName AzHelpers
    }

    It 'Should connect to Exchange Online when the tenant is licensed for it' {
        Mock -CommandName Test-M365DscExchangeOnlineLicense -ModuleName AzHelpers -MockWith { $true }

        Connect-M365Dsc -TenantId 'b246c1af-87ab-41d8-9812-83cd5ff534cb' -TenantName 'contoso.onmicrosoft.com'

        Should -Invoke -CommandName Connect-M365DscExchangeOnline -ModuleName AzHelpers -Times 1 -Exactly
    }

    It 'Should fail when Exchange Online is expected but the tenant is not licensed for it' {
        Mock -CommandName Test-M365DscExchangeOnlineLicense -ModuleName AzHelpers -MockWith { $false }

        { Connect-M365Dsc -TenantId 'b246c1af-87ab-41d8-9812-83cd5ff534cb' -TenantName 'contoso.onmicrosoft.com' } |
            Should -Throw "*is not licensed for Exchange Online*"

        Should -Invoke -CommandName Connect-M365DscAzure -ModuleName AzHelpers -Times 1 -Exactly
        Should -Invoke -CommandName Connect-M365DscExchangeOnline -ModuleName AzHelpers -Times 0 -Exactly
    }

    It 'Should not test the license when Exchange Online is skipped by the configuration' {
        Mock -CommandName Test-M365DscExchangeOnlineLicense -ModuleName AzHelpers -MockWith { $true }

        Connect-M365Dsc -TenantId 'b246c1af-87ab-41d8-9812-83cd5ff534cb' -TenantName 'contoso.onmicrosoft.com' -SkipExchangeOnline

        Should -Invoke -CommandName Test-M365DscExchangeOnlineLicense -ModuleName AzHelpers -Times 0 -Exactly
        Should -Invoke -CommandName Connect-M365DscExchangeOnline -ModuleName AzHelpers -Times 0 -Exactly
    }
}

Describe 'Disconnect-M365Dsc' -Tag Integration {
    BeforeEach {
        Mock -CommandName Test-M365DscExchangeOnlineConnection -ModuleName AzHelpers -MockWith { $false }
        Mock -CommandName Disconnect-MgGraph -ModuleName AzHelpers
        Mock -CommandName Clear-AzContext -ModuleName AzHelpers
    }

    It 'Should clear the Azure context when Disconnect-AzAccount hits the MSAL assembly conflict' {
        # Verbatim error of Az.Accounts 5.3.2 running next to Microsoft.Graph.Authentication 2.35.1.
        Mock -CommandName Disconnect-AzAccount -ModuleName AzHelpers -MockWith {
            throw [System.MissingMethodException]::new("Method not found: 'Void Microsoft.Identity.Client.Extensions.Msal.MsalCacheHelper.RegisterCache(Microsoft.Identity.Client.ITokenCache)'.")
        }

        Disconnect-M365Dsc -WarningAction SilentlyContinue

        Should -Invoke -CommandName Clear-AzContext -ModuleName AzHelpers -Times 1 -Exactly -ParameterFilter {
            $Scope -eq 'Process' -and $Force
        }
    }

    It 'Should not swallow an unrelated Disconnect-AzAccount error' {
        Mock -CommandName Disconnect-AzAccount -ModuleName AzHelpers -MockWith {
            throw [System.InvalidOperationException]::new('The credentials could not be found.')
        }

        Disconnect-M365Dsc -ErrorAction SilentlyContinue -ErrorVariable disconnectError

        $disconnectError[0].Exception.Message | Should -BeLike '*The credentials could not be found.*'
        Should -Invoke -CommandName Clear-AzContext -ModuleName AzHelpers -Times 0 -Exactly
    }
}

Describe 'Add-M365DscIdentityPermission' -Tag Integration {    It 'Should skip the Exchange role groups when Exchange Online is not connected' {
        InModuleScope -ModuleName AzHelpers {
            Mock -CommandName Test-M365DscExchangeOnlineConnection -MockWith { $false }
            Mock -CommandName Get-AzContext -MockWith {
                [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $null } }
            }
            Mock -CommandName Get-M365DSCCompiledPermissionList2 -MockWith {
                @(
                    [pscustomobject]@{ ApiRoleId = 'roleId1'; ApiAppId = 'apiAppId'; ApiPermissionName = 'Test.Read.All' }
                    [pscustomobject]@{ ApiRoleId = 'roleId2'; ApiAppId = 'apiAppId'; ApiPermissionName = 'Test.Write.All' }
                )
            }
            Mock -CommandName Get-GraphPermission -MockWith {
                [pscustomobject]@{ ApiRoleId = 'roleId3'; ApiAppId = 'apiAppId'; ApiPermissionName = 'AppRoleAssignment.ReadWrite.All' }
            }
            Mock -CommandName Get-ServicePrincipalAppPermissions -MockWith {
                @(
                    [pscustomobject]@{ ApiRoleId = 'roleId1'; ApiAppId = 'apiAppId'; ApiPermissionName = 'Test.Read.All' }
                    [pscustomobject]@{ ApiRoleId = 'roleId2'; ApiAppId = 'apiAppId'; ApiPermissionName = 'Test.Write.All' }
                )
            }
            Mock -CommandName Set-ServicePrincipalAppPermissions
            Mock -CommandName Get-MgDirectoryRole -MockWith { [pscustomobject]@{ DisplayName = 'Global Reader' } }
            Mock -CommandName Get-MgServicePrincipal -MockWith { [pscustomobject]@{ Id = '00000000-0000-0000-0000-000000000002' } }
            Mock -CommandName Get-MgRoleManagementDirectoryRoleDefinition -MockWith { $null }

            $identity = [M365DscIdentity]::new('TestApp', 'objectId', 'appId', '00000000-0000-0000-0000-000000000001', $null, [M365DscIdentityType]::Application)

            # 'Get-RoleGroup' and 'Add-RoleGroupMember' only exist while Exchange Online is connected,
            # so reaching the Exchange role group block would raise a CommandNotFoundException.
            { Add-M365DscIdentityPermission -Identity $identity -AccessType Update } | Should -Not -Throw
        }
    }
}

Describe 'Resolve-M365DscAzureMfaChallenge' -Tag Integration {
    BeforeEach {
        Mock -CommandName Connect-AzAccount -ModuleName AzHelpers
        Mock -CommandName Get-AzContext -ModuleName AzHelpers -MockWith {
            [pscustomobject]@{
                Tenant       = [pscustomobject]@{ Id = 'b246c1af-87ab-41d8-9812-83cd5ff534cb' }
                Subscription = [pscustomobject]@{ Id = '9522bd96-d34f-4910-9667-0517ab5dc595' }
            }
        }
    }

    It 'Should replay the claims challenge of an MFA error' {
        # Verbatim text of the Remove-AzRoleAssignment failure this test guards against.
        $mfaErrorMessage = @'
Resource '00000000-0000-0000-0000-000000000001' was disallowed by Azure: You are receiving this error because you tried to create, update or delete Azure resources without authenticating through MFA.
User accounts must be authenticated through MFA to manage your resources. To resolve this error, go to https://aka.ms/MFAforAzure.  Run the cmdlet below to authenticate interactively; additional
parameters may be added as needed.  Connect-AzAccount -Tenant (Get-AzContext).Tenant.Id -ClaimsChallenge "eyJhY2Nlc3NfdG9rZW4iOnsiYWNycyI6eyJlc3NlbnRpYWwiOnRydWUsInZhbHVlcyI6WyJwMSJdfX19"
'@

        $errorRecord = [System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new($mfaErrorMessage), 'Disallowed', 'PermissionDenied', $null)

        Resolve-M365DscAzureMfaChallenge -ErrorRecord $errorRecord | Should -BeTrue

        Should -Invoke -CommandName Connect-AzAccount -ModuleName AzHelpers -Times 1 -Exactly -ParameterFilter {
            $Tenant -eq 'b246c1af-87ab-41d8-9812-83cd5ff534cb' -and
            $Subscription -eq '9522bd96-d34f-4910-9667-0517ab5dc595' -and
            $ClaimsChallenge -eq 'eyJhY2Nlc3NfdG9rZW4iOnsiYWNycyI6eyJlc3NlbnRpYWwiOnRydWUsInZhbHVlcyI6WyJwMSJdfX19'
        }
    }

    It 'Should not re-authenticate for an unrelated error' {
        $errorRecord = [System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new('The role assignment does not exist.'), 'NotFound', 'ObjectNotFound', $null)

        Resolve-M365DscAzureMfaChallenge -ErrorRecord $errorRecord | Should -BeFalse

        Should -Invoke -CommandName Connect-AzAccount -ModuleName AzHelpers -Times 0 -Exactly
    }
}

Describe 'Remove-M365DscIdentityPermission' -Tag Integration {
    It 'Should stop when the Azure role assignment lookup fails' {
        InModuleScope -ModuleName AzHelpers {
            Mock -CommandName Get-AzRoleAssignment -MockWith { throw 'Azure role assignment lookup failed' }

            $identity = [M365DscIdentity]::new('TestApp', 'objectId', 'appId', '00000000-0000-0000-0000-000000000001', 'exchangeId', [M365DscIdentityType]::Application)

            { Remove-M365DscIdentityPermission -Identity $identity -SkipGraphApiPermissions } |
                Should -Throw 'Azure role assignment lookup failed'
        }
    }

    It 'Should retry the Owner role removal after replaying the claims challenge' {
        InModuleScope -ModuleName AzHelpers {
            $mfaErrorMessage = 'Resource was disallowed by Azure: You are receiving this error because you tried to create, update or delete Azure resources without authenticating through MFA.  Connect-AzAccount -Tenant (Get-AzContext).Tenant.Id -ClaimsChallenge "eyJhY2Nlc3NfdG9rZW4iOnsiYWNycyI6eyJlc3NlbnRpYWwiOnRydWUsInZhbHVlcyI6WyJwMSJdfX19"'

            Mock -CommandName Get-AzRoleAssignment -MockWith { [pscustomobject]@{ RoleDefinitionName = 'Owner' } }
            Mock -CommandName Connect-AzAccount
            Mock -CommandName Get-AzContext -MockWith {
                [pscustomobject]@{
                    Tenant       = [pscustomobject]@{ Id = 'b246c1af-87ab-41d8-9812-83cd5ff534cb' }
                    Subscription = [pscustomobject]@{ Id = '9522bd96-d34f-4910-9667-0517ab5dc595' }
                }
            }

            $script:removeAttempt = 0
            Mock -CommandName Remove-AzRoleAssignment -MockWith {
                $script:removeAttempt++
                if ($script:removeAttempt -eq 1)
                {
                    throw $mfaErrorMessage
                }
            }

            # The function walks on into the Graph and Exchange Online blocks, which this test does not cover.
            Mock -CommandName Get-MgServicePrincipal -MockWith { throw 'end of the tested path' }

            $identity = [M365DscIdentity]::new('TestApp', 'objectId', 'appId', '00000000-0000-0000-0000-000000000001', 'exchangeId', [M365DscIdentityType]::Application)

            { Remove-M365DscIdentityPermission -Identity $identity -SkipGraphApiPermissions } |
                Should -Throw 'end of the tested path'

            Should -Invoke -CommandName Connect-AzAccount -Times 1 -Exactly -ParameterFilter {
                $ClaimsChallenge -eq 'eyJhY2Nlc3NfdG9rZW4iOnsiYWNycyI6eyJlc3NlbnRpYWwiOnRydWUsInZhbHVlcyI6WyJwMSJdfX19'
            }
            Should -Invoke -CommandName Remove-AzRoleAssignment -Times 2 -Exactly
        }
    }
}

Describe 'Exchange Online entitlement in the lab scripts' -Tag Integration {
    BeforeDiscovery {
        $connectingLabScripts = Get-ChildItem -Path $PSScriptRoot\..\..\lab -Filter *.ps1 -Recurse | Where-Object {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$null)
            $ast.FindAll({
                    param ($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Connect-M365Dsc'
                }, $true)
        } | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } }
    }

    It "'<Name>' passes the 'HasExchangeOnline' setting on to 'Connect-M365Dsc'" -ForEach $connectingLabScripts {
        # A script that connects without the switch fails on a tenant configured with
        # 'HasExchangeOnline: false', because Connect-M365Dsc then demands the entitlement.
        $content = Get-Content -Path $Path -Raw

        $content | Should -Match 'HasExchangeOnline'
        $content | Should -Match 'SkipExchangeOnline'
    }

    It "'10 Setup App Registrations.ps1' passes the Exchange Online setting to its connection test" {
        $path = "$PSScriptRoot\..\..\lab\Secrets\Kdbx\Register Applications.ps1"
        $content = Get-Content -Path $path -Raw
        $content | Should -Not -Match '\$environment\.Az(?:Tenant|Subscription)Id\s*='
        $content | Should -Match '(?s)Test-M365DscConnection -TenantId \$context\.Tenant\.Id -SubscriptionId \$context\.Subscription\.Id.*?-SkipExchangeOnline:\(\$environment\.HasExchangeOnline -eq \$false\)'
    }

}

Describe 'Azure DevOps project setup Git failures' {
    It 'Stops when either local-change push fails' {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\AutomatedLab\20 Configure AzDo Project.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match '(?s)git push\s+if\s*\(\$LASTEXITCODE -ne 0\)\s*\{\s*throw'
        $content | Should -Match '(?s)git -C \$repositoryRoot push\s+if\s*\(\$LASTEXITCODE -ne 0\)\s*\{\s*throw'
    }
}

Describe 'Pipeline environment selection parameters' -Tag Integration {
    It 'Uses committed pipeline parameters for the matrix without reading Azure.yml' {
        $repositoryRoot = (Resolve-Path -Path "$PSScriptRoot\..\..").Path
        $pipelinesPath = Join-Path -Path $repositoryRoot -ChildPath 'pipelines'
        $pipelineFiles = @(
            Get-ChildItem -Path $pipelinesPath -Filter *.yml |
                Where-Object Name -In 'build.yml', 'export.yml', 'push.yml', 'reapply.yml', 'test.yml'
            Get-Item -Path (Join-Path -Path $pipelinesPath -ChildPath 'Troubleshooting\winrmDiagnostics.yml')
        )

        $matrixScriptPath = Join-Path -Path $pipelinesPath -ChildPath 'scripts\GetBuildEnvironmentMatrix.ps1'
        $matrixScript = Get-Content -Path $matrixScriptPath -Raw
        $matrixScript | Should -Match '\$env:SELECTED_ENVIRONMENTS'
        $matrixScript | Should -Not -Match 'Azure\.yml'

        foreach ($pipelineFile in $pipelineFiles)
        {
            $pipeline = Get-Content -Path $pipelineFile.FullName -Raw | ConvertFrom-Yaml -ErrorAction Stop
            $environmentParameter = @($pipeline.parameters | Where-Object name -EQ 'environments')

            $environmentParameter | Should -HaveCount 1
            $environmentParameter[0].type | Should -Be 'stringList'
            @($environmentParameter[0].values) | Should -Not -BeNullOrEmpty
            @($environmentParameter[0].default) | Should -Not -BeNullOrEmpty
            foreach ($selectedEnvironment in $environmentParameter[0].default)
            {
                $environmentParameter[0].values | Should -Contain $selectedEnvironment
            }
        }

        $previousSelection = $env:SELECTED_ENVIRONMENTS
        try
        {
            $env:SELECTED_ENVIRONMENTS = 'Dev,Test'
            $output = & $matrixScriptPath 6>&1 | Out-String
            $matrixMatch = [regex]::Match($output, 'variable=buildEnvironmentMatrix;isOutput=true\](?<json>\{[^\r\n]+\})')

            $matrixMatch.Success | Should -BeTrue
            $matrix = ConvertFrom-Json -InputObject $matrixMatch.Groups['json'].Value -ErrorAction Stop
            $matrix.Environment0.BuildEnvironment | Should -Be 'Dev'
            $matrix.Environment1.BuildEnvironment | Should -Be 'Test'
        }
        finally
        {
            $env:SELECTED_ENVIRONMENTS = $previousSelection
        }
    }

    It 'Builds and applies the DSC configuration before validating deployment' {
        $pipelinePath = (Resolve-Path -Path "$PSScriptRoot\..\..\pipelines\test.yml").Path
        $pipeline = Get-Content -Path $pipelinePath -Raw | ConvertFrom-Yaml -ErrorAction Stop
        $stageTemplates = @($pipeline.stages | ForEach-Object { Split-Path -Path $_.template -Leaf })

        $stageTemplates | Should -Be @(
            'environmentMatrixTemplate.yml',
            'buildTemplate.yml',
            'startDscTemplate.yml',
            'testDscTemplate.yml'
        )

        $testStage = $pipeline.stages | Where-Object { $_.template -eq 'testDscTemplate.yml' }
        $testStage.parameters.validateDeployment | Should -BeTrue
        $testStage.parameters.dependsOnStage | Should -Be 'StartConfiguration'
    }

    It 'Initializes pinned DSC modules in the deployment job before applying the MOF' {
        $templatePath = (Resolve-Path -Path "$PSScriptRoot\..\..\pipelines\startDscTemplate.yml").Path
        $template = Get-Content -Path $templatePath -Raw | ConvertFrom-Yaml -ErrorAction Stop
        $steps = @($template.stages[0].jobs[0]['${{ each environment in parameters.environments }}'][0].steps)
        $initializeIndex = -1
        $deployIndex = -1

        for ($index = 0; $index -lt $steps.Count; $index++)
        {
            if ($steps[$index].name -eq 'initializeModules')
            {
                $initializeIndex = $index
            }
            if ($steps[$index].name -eq 'deploy')
            {
                $deployIndex = $index
            }
        }

        $initializeIndex | Should -BeGreaterOrEqual 0
        $deployIndex | Should -BeGreaterThan $initializeIndex
        $steps[$initializeIndex].inputs.filePath | Should -Be './build.ps1'
        $steps[$initializeIndex].inputs.arguments | Should -Be '-ResolveDependency -Tasks InitializeModuleFolder'
        $steps[$initializeIndex].inputs.pwsh | Should -BeTrue
    }

    It 'Displays accurate live pipeline progress and retries transient monitoring errors' {
        $scriptPath = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\41 Run Pipelines In Parallel.ps1").Path
        $content = Get-Content -Path $scriptPath -Raw

        $content | Should -Match '\$progressLines = foreach \(\$pipelineRun in \$pipelineRuns\)'
        $content | Should -Match '\$progressLines -join "`n"'
        $content | Should -Match 'Write-Host "`nPipelines \[\$completedRuns/\$totalRuns completed\]" -ForegroundColor Cyan'
        $content | Should -Not -Match "Write-Progress -Activity 'Pipelines'"
        $content | Should -Match 'Write-Host "  \$progressLine"'
        $content | Should -Not -Match "-join ' \| '"
        $content | Should -Match '\$pipelineRun\.MonitorFailures\+\+'
        $content | Should -Match "keeping its last known state"
        $content | Should -Match '\$pipelineRun\.State = ''skipped'''
        $content | Should -Not -Match 'monitor-failed|queue-failed'
    }

    It 'Runs the build runtime preflight after restoring modules in build and export pipelines' {
        $repositoryRoot = (Resolve-Path -Path "$PSScriptRoot\..\..").Path
        foreach ($templateName in 'buildTemplate.yml', 'exportDscTemplate.yml')
        {
            $templatePath = Join-Path -Path $repositoryRoot -ChildPath "pipelines\$templateName"
            $template = Get-Content -Path $templatePath -Raw | ConvertFrom-Yaml -ErrorAction Stop
            $steps = @($template.stages[0].jobs[0]['${{ each environment in parameters.environments }}'][0].steps)
            $restoreIndex = -1
            $preflightIndex = -1
            for ($index = 0; $index -lt $steps.Count; $index++)
            {
                if ($steps[$index].name -in 'clean', 'InitializeModuleFolder')
                {
                    $restoreIndex = $index
                }
                if ($steps[$index].name -eq 'runtimePreflight')
                {
                    $preflightIndex = $index
                }
            }

            $restoreIndex | Should -BeGreaterOrEqual 0
            $preflightIndex | Should -BeGreaterThan $restoreIndex
            $steps[$preflightIndex].inputs.filePath | Should -Be './pipelines/scripts/TestBuildRuntime.ps1'
            if ($templateName -eq 'exportDscTemplate.yml')
            {
                $steps[$preflightIndex].inputs.arguments | Should -Be '-IncludeExchangeOnlineManagement'
            }
        }
    }
}

Describe 'Transient PowerShell Gallery restore failures' -Tag Integration {
    BeforeAll {
        . (Join-Path -Path $PSScriptRoot -ChildPath '..\..\.build\PSResourceRetry.ps1')
    }

    BeforeEach {
        $script:saveResourceAttempts = 0
        $script:retryDelays = @()
        $script:retryStatusMessages = @()
    }

    It 'Retries 503 responses with backoff and visible attempt status' {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            if ($script:saveResourceAttempts -lt 3)
            {
                throw [System.Net.Http.HttpRequestException]::new('Response status code does not indicate success: 503 (Service Unavailable).')
            }
        }
        Mock Start-Sleep { $script:retryDelays += $Seconds }
        Mock Get-Random { 0 }
        Mock Write-Host { $script:retryStatusMessages += [string]$Object }

        Invoke-SavePSResourceWithRetry -Parameters @{ Name = 'TestModule' } -ModuleName 'TestModule' -RetryCount 2

        $script:saveResourceAttempts | Should -Be 3
        $script:retryDelays | Should -Be @(5, 10)
        ($script:retryStatusMessages -join "`n") | Should -Match "attempt 1/3"
        ($script:retryStatusMessages -join "`n") | Should -Match "Retrying 'TestModule' in 5 second\(s\); next attempt is 2/3"
    }

    It 'Does not retry permanent package errors' {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            throw [System.InvalidOperationException]::new('Module was not found (404).')
        }
        Mock Start-Sleep { $script:retryDelays += $Seconds }

        { Invoke-SavePSResourceWithRetry -Parameters @{ Name = 'TestModule' } -ModuleName 'TestModule' -RetryCount 2 } |
            Should -Throw '*Module was not found*'

        $script:saveResourceAttempts | Should -Be 1
        $script:retryDelays | Should -BeNullOrEmpty
    }

    It 'Retries the Gallery SSL establishment error without changing the pinned package' {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            if ($script:saveResourceAttempts -lt 3)
            {
                $inner = [System.Security.Authentication.AuthenticationException]::new('Authentication failed, see inner exception.')
                throw [System.Net.Http.HttpRequestException]::new('The SSL connection could not be established, see inner exception.', $inner)
            }
        }
        Mock Start-Sleep { $script:retryDelays += $Seconds }
        Mock Write-Warning {}

        Invoke-SavePSResourceWithRetry -Parameters @{
            Name = 'Microsoft.Graph.Applications'; Version = '2.41.1'; Path = $TestDrive
        } -ModuleName 'Microsoft.Graph.Applications' -RetryIntervalSeconds 30

        $script:saveResourceAttempts | Should -Be 3
        $script:retryDelays | Should -Be @(30,30)
        Should -Invoke Save-PSResource -Times 3 -Exactly -ParameterFilter {
            $Name -eq 'Microsoft.Graph.Applications' -and $Version -eq '2.41.1' -and $Path -eq $TestDrive
        }
        Should -Invoke Write-Warning -Times 2 -Exactly -ParameterFilter {
            $Message -like '*Transient PowerShell Gallery failure*SSL connection could not be established*'
        }
    }

    It 'Still fails after five persistent SSL failures' {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            throw [System.Net.Http.HttpRequestException]::new('The SSL connection could not be established, see inner exception.')
        }
        Mock Start-Sleep { $script:retryDelays += $Seconds }
        Mock Write-Warning {}

        { Invoke-SavePSResourceWithRetry -Parameters @{ Name = 'TestModule' } -ModuleName TestModule -RetryIntervalSeconds 30 } |
            Should -Throw '*after 5 attempts*SSL connection could not be established*'

        $script:saveResourceAttempts | Should -Be 5
        $script:retryDelays | Should -Be @(30,30,30,30)
    }

    It 'Does not retry explicit certificate failures nested inside SSL errors: <Reason>' -ForEach @(
        @{ Reason = 'The remote certificate is invalid according to the validation procedure: RemoteCertificateChainErrors.' }
        @{ Reason = 'The remote certificate is invalid according to the validation procedure: RemoteCertificateNameMismatch.' }
        @{ Reason = 'The server certificate has expired.' }
    ) {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            $inner = [System.Security.Authentication.AuthenticationException]::new($Reason)
            throw [System.Net.Http.HttpRequestException]::new('The SSL connection could not be established, see inner exception.', $inner)
        }
        Mock Start-Sleep { throw 'Certificate validation failures must not sleep.' }

        { Invoke-SavePSResourceWithRetry -Parameters @{ Name = 'TestModule' } -ModuleName TestModule -RetryIntervalSeconds 30 } |
            Should -Throw '*SSL connection could not be established*'

        $script:saveResourceAttempts | Should -Be 1
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'Fails with a clear error after transient retries are exhausted' {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            throw [System.Net.Http.HttpRequestException]::new('Response status code does not indicate success: 503 (Service Unavailable).')
        }
        Mock Start-Sleep { $script:retryDelays += $Seconds }
        Mock Get-Random { 0 }

        { Invoke-SavePSResourceWithRetry -Parameters @{ Name = 'TestModule' } -ModuleName 'TestModule' -RetryCount 1 } |
            Should -Throw '*after 2 attempts*'

        $script:saveResourceAttempts | Should -Be 2
        $script:retryDelays | Should -Be @(5)
    }

    It 'Retries Gallery 502 responses at exactly thirty-second intervals without changing package parameters' {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            if ($script:saveResourceAttempts -lt 3) { throw 'Response status code does not indicate success: 502 (Bad Gateway).' }
        }
        Mock Start-Sleep { $script:retryDelays += $Seconds }
        Mock Get-Random { throw 'Fixed delays must not use jitter.' }
        $parameters = @{ Name = 'DscConfig.M365'; Version = '0.8.0-preview0001'; Path = $TestDrive; Prerelease = $true }
        Invoke-SavePSResourceWithRetry -Parameters $parameters -ModuleName $parameters.Name -RetryIntervalSeconds 30
        $script:saveResourceAttempts | Should -Be 3
        $script:retryDelays | Should -Be @(30,30)
        Should -Invoke Save-PSResource -Times 3 -Exactly -ParameterFilter {
            $Name -eq 'DscConfig.M365' -and $Version -eq '0.8.0-preview0001' -and $Prerelease -eq $true -and $Path -eq $TestDrive
        }
    }

    It 'Stops after five failed attempts and four thirty-second waits' {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            throw '502 (Bad Gateway)'
        }
        Mock Start-Sleep { $script:retryDelays += $Seconds }
        { Invoke-SavePSResourceWithRetry -Parameters @{ Name = 'TestModule' } -ModuleName TestModule -RetryIntervalSeconds 30 } |
            Should -Throw '*after 5 attempts*'
        $script:saveResourceAttempts | Should -Be 5
        $script:retryDelays | Should -Be @(30,30,30,30)
    }

    It 'Does not retry permanent HTTP <Status> errors with a fixed interval' -ForEach @(
        @{ Status = 401 }, @{ Status = 404 }
    ) {
        Mock Save-PSResource { $script:saveResourceAttempts++; throw "HTTP $Status permanent failure" }
        Mock Start-Sleep { throw 'Permanent failures must not sleep.' }
        { Invoke-SavePSResourceWithRetry -Parameters @{ Name = 'TestModule' } -ModuleName TestModule -RetryIntervalSeconds 30 } |
            Should -Throw "*HTTP $Status*"
        $script:saveResourceAttempts | Should -Be 1
        Should -Invoke Start-Sleep -Times 0
    }

    It 'Retries nonterminating download errors rather than treating them as success' {
        Mock Save-PSResource {
            $script:saveResourceAttempts++
            if ($script:saveResourceAttempts -eq 1) { Write-Error '502 (Bad Gateway)' -ErrorAction Continue }
        }
        Mock Start-Sleep { $script:retryDelays += $Seconds }
        Invoke-SavePSResourceWithRetry -Parameters @{ Name = 'TestModule' } -ModuleName TestModule -RetryIntervalSeconds 30
        $script:saveResourceAttempts | Should -Be 2
        $script:retryDelays | Should -Be @(30)
    }
}

Describe 'Build agent identity in the lab scripts' -Tag Integration {
    It "'30 Create Agent VMs.ps1' creates the build agent identity as a managed identity" {
        # Without '-OnlyServicePrincipals' the function registers an application of the same
        # display name next to the managed identity created by 'New-AzUserAssignedIdentity'.
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\30 Create Agent VMs.ps1").Path
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)

        $calls = $ast.FindAll({
                param ($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'New-M365DscIdentity'
            }, $true)

        $calls | Should -HaveCount 1
        $calls.CommandElements.ParameterName | Should -Contain 'OnlyServicePrincipals'
    }
}

Describe 'Build agent software installation in the lab scripts' -Tag Integration {
    BeforeAll {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $script:ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)

        # Covers quoted paths and bare command names alike.
        $script:literals = $script:ast.FindAll({
                param ($node)
                $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
            }, $true).Value
    }

    It "'31 Agent Setup.ps1' does not download the agent from the retired Azure CDN" {
        # 'vstsagentpackage.azureedge.net' no longer resolves, so the download failed with
        # 'No such host is known'. Chocolatey pulls the agent from download.agent.dev.azure.com.
        $script:literals | Where-Object { $_ -match 'vstsagentpackage\.azureedge\.net' } | Should -BeNullOrEmpty
    }

    It "'31 Agent Setup.ps1' does not call the lab sources script at a hard-coded path" {
        # AutomatedLab writes 'AzureLabSources.ps1' below '$AL_DeployDebugFolder\AL', which expands
        # to '%APPDATA%\DeployDebug\AL' and not to the legacy 'C:\AL'.
        $script:literals | Where-Object { $_ -match 'AzureLabSources\.ps1' } | Should -BeNullOrEmpty
    }

    It "'31 Agent Setup.ps1' upgrades PowerShell when it is below the pinned version" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match "\`$requiredPowerShellVersion = \[version\]'7\.6\.10'"
        $content | Should -Match '(?s)\$installedPowerShellVersion -lt \$requiredPowerShellVersion.*?choco install powershell-core --version \$requiredPowerShellVersionString.*?--force'
    }

    It "'31 Agent Setup.ps1' reports the installed PowerShell and .NET runtime versions" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match '\$PSVersionTable\.PSVersion'
        $content | Should -Match '\[System\.Runtime\.InteropServices\.RuntimeInformation\]::FrameworkDescription'
        $content | Should -Match "\`$runtimeVersion = & \`$pwsh .*?-Command '\`$PSVersionTable\.PSVersion\.ToString\(\)'"
        $content | Should -Match "\`$runtimeFramework = & \`$pwsh .*?-Command '\[System\.Runtime\.InteropServices\.RuntimeInformation\]::FrameworkDescription'"
        $content | Should -Match "\`$runtimeHome = & \`$pwsh .*?-Command '\`$PSHOME'"
    }

    It "'31 Agent Setup.ps1' recreates the PowerShell.7 remoting endpoint after a runtime upgrade" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match '(?s)Unregister-PSSessionConfiguration -Name PowerShell\.7.*?Enable-PSRemoting -Force.*?Restart-Service -Name WinRM.*?New-PSSession -ComputerName localhost -ConfigurationName PowerShell\.7'
    }

    It "'31 Agent Setup.ps1' never writes tenant metadata or credentials to Azure.yml" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match 'Update-M365DscEnvironmentMetadata'
        $content | Should -Not -Match '(?i)azureConfigPath|(?:Set-Content|Out-File).*Azure\.yml|git add.*Azure\.yml|git push'
    }

    It "'31 Agent Setup.ps1' polls asynchronous Run Command completion" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match '(?s)asyncExecution\s+= \$true.*?Invoke-WorkerVmRunCommandRequest.*?-Method PUT.*?Invoke-WorkerVmRunCommandRequest.*?-Method GET.*?InstanceView\.ExecutionState'
        $content | Should -Match 'runCommandParameters\.properties\.protectedParameters'
        $content | Should -Match 'checking every 5 seconds'
        $content | Should -Match 'still \$reportedState'
        $content | Should -Match 'timeoutInSeconds\s+= \$TimeoutInSeconds'
        Get-Content "$PSScriptRoot\..\..\lab\Secrets\Kdbx\Worker Certificates.ps1" -Raw |
            Should -Match 'TimeoutInSeconds 600'
    }

    It "'31 Agent Setup.ps1' does not download PowerShellGet when the built-in module is available" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match 'Get-Module -Name PowerShellGet -ListAvailable'
        $content | Should -Not -Match 'Install-Module -Name PowerShellGet'
    }

    It "'31 Agent Setup.ps1' passes the pinned Microsoft365DSC version to the worker VM" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match 'M365DscVersion\s*=\s*\[string\]\$requiredModuleVersions\[''Microsoft365DSC''\]'
        $content | Should -Match 'Install-Module -Name Microsoft365DSC -RequiredVersion \$M365DscVersion'
    }

    It "'31 Agent Setup.ps1' delivers encrypted KDBX certificates through protected Run Command parameters" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match 'Worker Certificates\.ps1'
        $content | Should -Match 'protectedParameters'
        $content | Should -Not -Match 'Get-AzKeyVaultSecret|Az\.KeyVault'
    }

    It "'31 Agent Setup.ps1' defers VM restarts to an explicit RestartOnly operation" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match '\[switch\]\$RestartOnly'
        $content | Should -Match 'if \(\$RestartOnly\)'
        $content | Should -Match '\$PSCmdlet\.ShouldProcess.*Restart VM'
        $content | Should -Match 'Restart-AzVM'
        $content | Should -Not -Match 'Restarting VM.*after installing certificates'
    }

    It 'The bootstrap asks for restart approval after agent setup' {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Start Azure Lab.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match 'Restarting an Azure worker VM interrupts running Azure DevOps jobs'
        $content | Should -Match 'Type RESTART to restart all selected worker VMs now'
        $content | Should -Match 'RestartOnly\s*=\s*\$true'
        $content | Should -Match 'Worker VM restart skipped'
    }

    It "'10 Setup App Registrations.ps1' does not print credentials or commit them automatically" {
        $path = (Resolve-Path -Path "$PSScriptRoot\..\..\lab\Secrets\Kdbx\Register Applications.ps1").Path
        $content = Get-Content -Path $path -Raw

        $content | Should -Match 'Set-M365DscSecret'
        $content | Should -Not -Match 'AzApplicationSecret:'
        $content | Should -Not -Match 'git push|git commit'
    }
}

Describe 'Remove-M365DscIdentity' -Tag Integration {
    It 'Should not remove an application for an identity that has none' {
        InModuleScope -ModuleName AzHelpers {
            Mock -CommandName Test-M365DscExchangeOnlineConnection -MockWith { $false }
            Mock -CommandName Remove-MgApplication

            # A managed identity resolves to a service principal only, so its 'Id' stays empty.
            $identity = [M365DscIdentity]::new('M365DscLcmM3652DevIdentity', $null, 'appId', 'principalId', $null, [M365DscIdentityType]::ManagedIdentity)

            Remove-M365DscIdentity -Identity $identity

            Should -Invoke -CommandName Remove-MgApplication -Times 0 -Exactly
        }
    }

}

Describe 'Azure lab authentication reuse' {
        BeforeAll {
            Remove-Module -Name AzHelpers -Force
            Import-Module -Name $PSScriptRoot\..\..\lab\Azure\AzHelpers.psm1 -Force
        }

        AfterAll {
            Remove-Module -Name AzHelpers -Force
            Import-Module -Name $PSScriptRoot\..\..\lab\AutomatedLab\AzHelpers.psm1 -Force
        }

        BeforeEach {
            InModuleScope -ModuleName AzHelpers {
                $script:AuthTestContexts = @{}
                $script:AuthTestActiveContext = $null
                $script:AuthTestWamConfigured = $true
                Mock Get-AzConfig { [pscustomobject]@{ Value = $false } }
                Mock Update-AzConfig { $script:AuthTestWamConfigured = $true }
                Mock Enable-AzContextAutosave
                Mock Connect-AzAccount {
                    param($Tenant)
                    if (-not $script:AuthTestWamConfigured)
                    {
                        throw 'The login mode must be configured before authentication.'
                    }
                    $tenantId = if ($Tenant -eq 'prod.example') { 'tenant-prod' } else { 'tenant-dev' }
                    $script:AuthTestActiveContext = [pscustomobject]@{
                        Name         = 'initial-context'
                        Tenant       = [pscustomobject]@{ Id = $tenantId }
                        Subscription = [pscustomobject]@{ Id = 'subscription-one'; Name = 'Subscription one' }
                        Account      = [pscustomobject]@{ Id = 'operator@example.invalid'; Type = 'User' }
                    }
                    [pscustomobject]@{ Context = $script:AuthTestActiveContext }
                }
                Mock Get-AzContext {
                    param($ListAvailable)
                    if ($ListAvailable) { return @($script:AuthTestContexts.Values) }
                    return $script:AuthTestActiveContext
                }
                Mock Set-AzContext {
                    param($Context, $Name, $SubscriptionId, $Force)
                    if (($Context -or ($Name -and $script:AuthTestContexts.ContainsKey($Name))) -and -not $Force)
                    {
                        throw 'Updating a saved context would require an overwrite confirmation.'
                    }
                    if ($Context)
                    {
                        $script:AuthTestActiveContext = $Context
                    }
                    else
                    {
                        $script:AuthTestActiveContext.Subscription.Id = $SubscriptionId
                        if ($Name)
                        {
                            $script:AuthTestActiveContext.Name = $Name
                            $script:AuthTestContexts[$Name] = $script:AuthTestActiveContext
                        }
                    }
                    return $script:AuthTestActiveContext
                }
                Mock Get-AzSubscription {
                    [pscustomobject]@{ Id = 'subscription-one'; Name = 'Subscription one'; State = 'Enabled' }
                }
                Mock Get-AzTenant {
                    param($TenantId)
                    $domain = if ($TenantId -eq 'tenant-prod') { 'prod.example' } else { 'dev.example' }
                    [pscustomobject]@{ Id = $TenantId; Domains = @($domain) }
                }
                Mock Get-AzAccessToken {
                    [pscustomobject]@{ Token = ConvertTo-M365DscSecureString -Value 'test-token' }
                }
                Mock Connect-MgGraph
                Mock Get-MgContext {
                    [pscustomobject]@{ TenantId = $script:AuthTestActiveContext.Tenant.Id; ClientId = 'test-client' }
                }
                Mock Read-Host { throw 'Unexpected subscription prompt' }
            }
        }

        It 'Signs in once for repeated domain and tenant-ID calls, including Graph connections' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                $script:AuthTestActiveContext = $null
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                Connect-M365DscAzure -TenantId 'tenant-dev' -SubscriptionId 'subscription-one' -ErrorAction Stop

                Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter { $UseDeviceAuthentication }
                Should -Invoke Connect-MgGraph -Times 1 -Exactly
                Should -Invoke Set-AzContext -Times 3 -Exactly -ParameterFilter {
                    $Name -eq 'M365DscWorkshop-dev.example' -and $Scope -eq 'CurrentUser' -and $Force
                }
            }
        }

        It 'Uses the preparation script login mode before the first sign-in without changing global settings' {
            InModuleScope -ModuleName AzHelpers {
                $script:AuthTestWamConfigured = $false
                Mock Get-AzConfig { [pscustomobject]@{ Value = $true } }

                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null

                Should -Invoke Update-AzConfig -Times 1 -Exactly -ParameterFilter {
                    $EnableLoginByWam -eq $false -and $Scope -eq 'Process'
                }
                Should -Invoke Connect-AzAccount -Times 1 -Exactly
            }
        }

        It 'Keeps separate tenant sessions when switching Dev to Prod and back' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                Connect-M365DscEnvironmentContext -TenantName 'prod.example' | Out-Null
                $context = Connect-M365DscEnvironmentContext -TenantName 'dev.example'

                $context.Tenant.Id | Should -Be 'tenant-dev'
                Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter { $Tenant -eq 'dev.example' }
                Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter { $Tenant -eq 'prod.example' }
            }
        }

        It 'Reuses the selected subscription without asking again in a multi-subscription tenant' {
            InModuleScope -ModuleName AzHelpers {
                Mock Get-AzSubscription {
                    [pscustomobject]@{ Id = 'subscription-one'; State = 'Enabled' }
                    [pscustomobject]@{ Id = 'subscription-two'; State = 'Enabled' }
                }
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' -SubscriptionId 'subscription-two' | Out-Null
                $context = Connect-M365DscEnvironmentContext -TenantName 'dev.example'

                $context.Subscription.Id | Should -Be 'subscription-two'
                Should -Invoke Connect-AzAccount -Times 1 -Exactly
                Should -Invoke Read-Host -Times 0 -Exactly
            }
        }
        It 'Retries an invalid subscription selection and applies only the valid displayed number' {
            InModuleScope -ModuleName AzHelpers {
                Mock Get-AzSubscription {
                    [pscustomobject]@{ Id = 'subscription-one'; Name = 'One'; State = 'Enabled' }
                    [pscustomobject]@{ Id = 'subscription-two'; Name = 'Two'; State = 'Enabled' }
                }
                $script:AuthTestReplies = [Collections.Generic.Queue[string]]::new()
                $script:AuthTestReplies.Enqueue('3')
                $script:AuthTestReplies.Enqueue('2')
                Mock Read-Host { $script:AuthTestReplies.Dequeue() } -ParameterFilter { $Prompt -eq 'Subscription number' }
                Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Input retry:*' }
                $context = Connect-M365DscEnvironmentContext -TenantName 'dev.example'
                $context.Subscription.Id | Should -Be 'subscription-two'
                Should -Invoke Read-Host -Times 2 -Exactly -ParameterFilter { $Prompt -eq 'Subscription number' }
                Should -Invoke Set-AzContext -Times 1 -Exactly -ParameterFilter { $SubscriptionId -eq 'subscription-two' }
            }
        }
        It 'Cancels an invalid subscription choice without applying a default or saving a selected context' {
            InModuleScope -ModuleName AzHelpers {
                Mock Get-AzSubscription {
                    [pscustomobject]@{ Id = 'subscription-one'; Name = 'One'; State = 'Enabled' }
                    [pscustomobject]@{ Id = 'subscription-two'; Name = 'Two'; State = 'Enabled' }
                }
                Mock Read-Host { 'invalid' } -ParameterFilter { $Prompt -eq 'Subscription number' }
                Mock Read-Host { '2' } -ParameterFilter { $Prompt -like 'Input retry:*' }
                { Connect-M365DscEnvironmentContext -TenantName 'dev.example' } | Should -Throw '*Input cancelled*'
                Should -Invoke Set-AzContext -Times 0
            }
        }

        It 'Does not hide a cached-token network failure by starting another sign-in' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                Mock Get-AzAccessToken { throw 'Token endpoint unavailable' }

                { Connect-M365DscEnvironmentContext -TenantName 'dev.example' } |
                    Should -Throw '*Token endpoint unavailable*'

                Should -Invoke Connect-AzAccount -Times 1 -Exactly
            }
        }

        It 'Rejects a cached context whose tenant domain does not match the requested environment' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                Mock Get-AzTenant {
                    [pscustomobject]@{ Id = 'tenant-other'; Domains = @('other.example') }
                }

                { Connect-M365DscEnvironmentContext -TenantName 'dev.example' } |
                    Should -Throw '*does not belong to tenant domain*'

                Should -Invoke Connect-AzAccount -Times 1 -Exactly
            }
        }

        It 'Does not reuse a service-principal context for interactive administrator work' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                $script:AuthTestContexts['M365DscWorkshop-dev.example'].Account.Type = 'ServicePrincipal'

                $context = Connect-M365DscEnvironmentContext -TenantName 'dev.example'

                $context.Account.Type | Should -Be 'User'
                Should -Invoke Connect-AzAccount -Times 2 -Exactly
            }
        }

        It 'Reauthenticates only when token acquisition explicitly requires user interaction' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                $msalPath = Join-Path (Get-Module Az.Accounts).ModuleBase 'lib\netstandard2.0\Microsoft.Identity.Client.dll'
                Add-Type -Path $msalPath -ErrorAction Stop
                Mock Get-AzAccessToken {
                    throw [Microsoft.Identity.Client.MsalUiRequiredException]::new('interaction_required', 'Fresh authentication required')
                }

                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null

                Should -Invoke Connect-AzAccount -Times 2 -Exactly -ParameterFilter { $UseDeviceAuthentication }
            }
        }

        It 'Reconnects lab services without clearing the Azure sign-in or requesting credentials again' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                Mock Test-M365DscExchangeOnlineConnection { $false }
                Mock Disconnect-MgGraph
                Mock Disconnect-AzAccount
                Mock Test-M365DscExchangeOnlineLicense { $true }
                Mock Connect-M365DscExchangeOnline

                Connect-M365Dsc -TenantId 'tenant-dev' -TenantName 'dev.example' -SubscriptionId 'subscription-one' -ErrorAction Stop
                Connect-M365Dsc -TenantId 'tenant-dev' -TenantName 'dev.example' -SubscriptionId 'subscription-one' -ErrorAction Stop

                Should -Invoke Connect-AzAccount -Times 1 -Exactly
                Should -Invoke Disconnect-AzAccount -Times 0 -Exactly
                Should -Invoke Connect-MgGraph -Times 2 -Exactly
            }
        }

        It 'Preserves noninteractive Azure authentication with <CredentialType>' -ForEach @(
            @{ CredentialType = 'AppSecret' }
            @{ CredentialType = 'Certificate' }
        ) {
            InModuleScope -ModuleName AzHelpers -Parameters @{ CredentialType = $CredentialType } {
                param($CredentialType)
                $parameters = @{
                    TenantId           = 'tenant-dev'
                    SubscriptionId     = 'subscription-one'
                    ServicePrincipalId = 'test-application'
                    ErrorAction        = 'Stop'
                }
                if ($CredentialType -eq 'AppSecret')
                {
                    $parameters.ServicePrincipalSecret = ConvertTo-M365DscSecureString -Value 'test-secret'
                }
                else
                {
                    $parameters.CertificateThumbprint = 'test-thumbprint'
                }

                Connect-M365DscAzure @parameters

                Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter {
                    $Tenant -eq 'tenant-dev' -and $Subscription -eq 'subscription-one' -and -not $UseDeviceAuthentication
                }
                Should -Invoke Enable-AzContextAutosave -Times 0 -Exactly
            }
        }

        It 'Preserves noninteractive managed-identity authentication' {
            InModuleScope -ModuleName AzHelpers {
                $previousClientId = $env:AZURE_CLIENT_ID
                try
                {
                    $env:AZURE_CLIENT_ID = 'test-managed-identity'

                    Connect-M365DscEnvironmentContext -TenantName 'dev.example' -ManagedIdentity | Out-Null

                    Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter {
                        $Identity -and $AccountId -eq 'test-managed-identity' -and -not $UseDeviceAuthentication
                    }
                    Should -Invoke Enable-AzContextAutosave -Times 0 -Exactly
                }
                finally { $env:AZURE_CLIENT_ID = $previousClientId }
            }
        }

        It 'Replays MFA claims using device code for the current tenant and subscription' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                $errorRecord = [Management.Automation.ErrorRecord]::new(
                    [InvalidOperationException]::new('Authentication required -ClaimsChallenge "test-claims"'),
                    'MfaRequired', [Management.Automation.ErrorCategory]::AuthenticationError, $null)

                Resolve-M365DscAzureMfaChallenge -ErrorRecord $errorRecord | Should -BeTrue

                Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter {
                    $Tenant -eq 'tenant-dev' -and $Subscription -eq 'subscription-one' -and
                    $ClaimsChallenge -eq 'test-claims' -and $UseDeviceAuthentication
                }
            }
        }

        It 'Retains the Azure session when disconnecting lab services but keeps explicit sign-out available' {
            InModuleScope -ModuleName AzHelpers {
                Mock Test-M365DscExchangeOnlineConnection { $true }
                Mock Disconnect-ExchangeOnline
                Mock Disconnect-MgGraph
                Mock Disconnect-AzAccount

                Disconnect-M365Dsc -KeepAzureContext

                Should -Invoke Disconnect-AzAccount -Times 0 -Exactly
                Should -Invoke Disconnect-MgGraph -Times 1 -Exactly
                Should -Invoke Disconnect-ExchangeOnline -Times 1 -Exactly

                Disconnect-M365Dsc

                Should -Invoke Disconnect-AzAccount -Times 1 -Exactly
            }
        }

        It 'Connects delegated Exchange Online with the Azure token instead of an interactive login' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                Mock Connect-ExchangeOnline
                Mock Get-ConnectionInformation {
                    [pscustomobject]@{ TenantID = 'tenant-dev'; UserPrincipalName = 'operator@example.invalid' }
                }

                Connect-M365DscExchangeOnline -TenantId 'tenant-dev' -TenantName 'dev.example' -ErrorAction Stop

                Should -Invoke Get-AzAccessToken -Times 1 -Exactly -ParameterFilter {
                    $TenantId -eq 'tenant-dev' -and $ResourceUrl -eq 'https://outlook.office365.com'
                }
                Should -Invoke Connect-ExchangeOnline -Times 1 -Exactly -ParameterFilter {
                    $AccessToken -eq 'test-token' -and $UserPrincipalName -eq 'operator@example.invalid'
                }
                Should -Invoke Connect-AzAccount -Times 1 -Exactly
            }
        }

        It 'Does not acquire an Exchange token or connect with an Azure context from another tenant' {
            InModuleScope -ModuleName AzHelpers {
                Connect-M365DscEnvironmentContext -TenantName 'dev.example' | Out-Null
                Mock Connect-ExchangeOnline

                { Connect-M365DscExchangeOnline -TenantId 'tenant-prod' -TenantName 'prod.example' -ErrorAction Stop } |
                    Should -Throw '*requires a user Azure context*'

                Should -Invoke Get-AzAccessToken -Times 0 -Exactly
                Should -Invoke Connect-ExchangeOnline -Times 0 -Exactly
            }
        }






    }
