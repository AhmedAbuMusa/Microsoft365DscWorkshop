BeforeAll {
    function Read-ProvisioningAst([string]$Path) {
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        if ($errors) { throw ($errors.Message -join '; ') }
        return $ast
    }
}

Describe 'Attended export certificate verification' {
        BeforeAll {
            $workerCertificateScript = (Resolve-Path "$PSScriptRoot\..\..\lab\Secrets\Kdbx\Worker Certificates.ps1").Path
            function Get-M365DscStoredCertificate { param($EnvironmentName, $IdentityName) }
            function Test-M365DscCertificateAuthentication { param($TenantId, $ApplicationId, $StoredCertificate) }
        }
        BeforeEach {
            $identity = @{ Name = 'M365DscExportApplication'; ApplicationId = 'export-app'; CertificateThumbprint = 'ABC123' }
            $environment = @{ AzTenantName = 'tenant.example'; AzTenantId = 'tenant-id'; Identities = @($identity) }
            $workload = @{ AzTenantName = 'tenant.example'; AzTenantId = 'tenant-id'; Identities = @($identity.Clone()) }
            $vm = @{ Name = 'worker' }
            $state = @{ Status = 'M365DSC_EXPORT_CERTIFICATE=Present'; AfterInstall = 'M365DSC_EXPORT_CERTIFICATE=Present'; ProbeCalls = 0; InstallCalls = 0 }
            $invoke = {
                param($VM, $TimeoutInSeconds, [switch]$PassThru, $ScriptBlock, $Parameters)
                if ($PassThru) { $state.ProbeCalls++; return $state.Status }
                $state.InstallCalls++
                $state.Status = $state.AfterInstall
            }.GetNewClosure()
            Mock Import-Module {} -ParameterFilter { $Name -like '*Store.psm1' }
            Mock Get-M365DscStoredCertificate {
                @{ Thumbprint = 'ABC123'; Pfx = [byte[]]@(1, 2, 3); Password = (ConvertTo-SecureString 'test' -AsPlainText -Force) }
            }
            Mock Test-M365DscCertificateAuthentication {}
            Mock Write-Host {}
            Mock Write-Warning {}
            Mock Read-Host { 'n' }
        }
        It 'checks authentication and leaves a healthy worker unchanged' {
            & $workerCertificateScript -VM $vm -Environment $environment -EnvironmentName Dev `
                -InvokeCommand $invoke -VerifyExportOnly -WorkloadEnvironment $workload
            $state.ProbeCalls | Should -Be 1
            $state.InstallCalls | Should -Be 0
            Should -Invoke Test-M365DscCertificateAuthentication -Times 1 -Exactly
            Should -Invoke Read-Host -Times 0
        }
        It 'installs a missing certificate only after approval' {
            $state.Status = 'M365DSC_EXPORT_CERTIFICATE=Missing'
            Mock Read-Host { 'yes' }
            & $workerCertificateScript -VM $vm -Environment $environment -EnvironmentName Dev `
                -InvokeCommand $invoke -VerifyExportOnly -WorkloadEnvironment $workload
            $state.InstallCalls | Should -Be 1
            $state.ProbeCalls | Should -Be 2
            Should -Invoke Read-Host -Times 1 -Exactly
        }
        It 'does not install when the operator declines' {
            $state.Status = 'M365DSC_EXPORT_CERTIFICATE=Missing'
            { & $workerCertificateScript -VM $vm -Environment $environment -EnvironmentName Dev `
                -InvokeCommand $invoke -VerifyExportOnly -WorkloadEnvironment $workload } | Should -Throw '*not approved*'
            $state.InstallCalls | Should -Be 0
        }
        It 'fails if the certificate is still missing after an approved installation' {
            $state.Status = 'M365DSC_EXPORT_CERTIFICATE=Missing'
            $state.AfterInstall = 'M365DSC_EXPORT_CERTIFICATE=Missing'
            Mock Read-Host { 'yes' }
            { & $workerCertificateScript -VM $vm -Environment $environment -EnvironmentName Dev `
                -InvokeCommand $invoke -VerifyExportOnly -WorkloadEnvironment $workload } | Should -Throw '*installation could not be verified*'
            $state.InstallCalls | Should -Be 1
        }
        It 'rejects a workload identity mismatch before authentication or worker access' {
            $workload.Identities[0].CertificateThumbprint = 'OTHER'
            { & $workerCertificateScript -VM $vm -Environment $environment -EnvironmentName Dev `
                -InvokeCommand $invoke -VerifyExportOnly -WorkloadEnvironment $workload } | Should -Throw '*does not match KDBX*'
            $state.ProbeCalls | Should -Be 0
            $state.InstallCalls | Should -Be 0
            Should -Invoke Test-M365DscCertificateAuthentication -Times 0
        }
        It 'fails closed if worker status or application authentication cannot be verified' {
            $state.Status = 'unexpected output'
            { & $workerCertificateScript -VM $vm -Environment $environment -EnvironmentName Dev `
                -InvokeCommand $invoke -VerifyExportOnly -WorkloadEnvironment $workload } | Should -Throw '*Could not determine*'
            $state.InstallCalls | Should -Be 0
            Mock Test-M365DscCertificateAuthentication { throw 'Authentication failed' }
            { & $workerCertificateScript -VM $vm -Environment $environment -EnvironmentName Dev `
                -InvokeCommand $invoke -VerifyExportOnly -WorkloadEnvironment $workload } | Should -Throw '*Authentication failed*'
            $state.InstallCalls | Should -Be 0
        }
}
Describe 'Agent setup KDBX deployment binding' {
    BeforeAll {
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1"
        $openStore = $ast.Find({
            param($Node)
            $Node -is [Management.Automation.Language.IfStatementAst] -and
                $Node.Extent.Text.StartsWith('if ($ExistingStoreOnly)')
        }, $true)
        $openStoreBlock = [scriptblock]::Create($openStore.Extent.Text)
        function Open-M365DscSecretStore {
            param([switch]$ExistingOnly, [securestring]$Password)
            if ($Password) { $script:openedAgentStorePassword = [Net.NetworkCredential]::new('', $Password).Password }
        }
        function Get-M365DscDeploymentId {}
    }
    BeforeEach {
        $ExistingStoreOnly = $true
        $ExpectedDeploymentId = 'expected-deployment'
        $ProtectedStorePassword = ConvertFrom-SecureString (ConvertTo-SecureString 'Synthetic-Kdbx-Passphrase' -AsPlainText -Force)
        $script:openedAgentStorePassword = $null
        Mock Open-M365DscSecretStore {
            if ($Password) { $script:openedAgentStorePassword = [Net.NetworkCredential]::new('', $Password).Password }
        }
    }
    It 'accepts the existing database for the current deployment' {
        Mock Get-M365DscDeploymentId { 'expected-deployment' }
        { & $openStoreBlock } | Should -Not -Throw
        Should -Invoke Open-M365DscSecretStore -Times 1 -Exactly -ParameterFilter { -not $ExistingOnly -and $Password }
        $script:openedAgentStorePassword | Should -Be 'Synthetic-Kdbx-Passphrase'
    }
    It 'rejects a database from another deployment' {
        Mock Get-M365DscDeploymentId { 'another-deployment' }
        { & $openStoreBlock } | Should -Throw '*does not match the bootstrap deployment*'
        Should -Invoke Open-M365DscSecretStore -Times 1 -Exactly -ParameterFilter { -not $ExistingOnly -and $Password }
    }
}
Describe 'Isolated KDBX application registration' {
    BeforeAll {
        . "$PSScriptRoot\..\..\lab\Azure\CertificateLifecycle.ps1"
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\Secrets\Kdbx\Register Applications.ps1"
        $loop = $ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.ForEachStatementAst] }
        $register = [scriptblock]::Create($loop.Extent.Text)
        function Connect-M365DscEnvironmentContext {}
        function Connect-M365Dsc {}
        function Test-M365DscConnection {}
        function New-M365DscIdentity { param($Name, [switch]$GenereateCertificate, [switch]$PassThru) }
        function Test-M365DscSecret { param($Name) }
        function Get-M365DscSecret { param($Name) }
        function Set-M365DscSecret { param($Name, $Value, $Attachment) }
        function Remove-M365DscPendingCertificate { param($EnvironmentName, $IdentityName) }
        function ConvertTo-M365DscSecureString {
            param([string]$Value)
            $secure = [securestring]::new()
            foreach ($character in $Value.ToCharArray()) { $secure.AppendChar($character) }
            return $secure
        }
        function Add-M365DscIdentityPermission { param($Identity, $AccessType, [switch]$SkipAzurePermissions, [switch]$AddToGlobalAdminRole) }
        function Get-AzRoleAssignment { [CmdletBinding()]param($ObjectId, $RoleDefinitionName, $Scope) }
        function New-AzRoleAssignment { [CmdletBinding()]param($ObjectId, $RoleDefinitionName, $Scope) }
        function Get-M365DscStoredCertificate {}
        function Save-M365DscKdbxEnvironmentConfiguration { param($Path, $EnvironmentName, $Metadata) }
        function Disconnect-M365Dsc {}
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=SyntheticRegistration', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $certificate = $request.CreateSelfSigned([DateTimeOffset]::Now.AddMinutes(-1), [DateTimeOffset]::Now.AddDays(1))
        $registrationCertificate = $certificate
    }
    AfterAll { $certificate.Dispose(); $rsa.Dispose() }
    BeforeEach {
        $datum = @{ Global = @{ Azure = @{ Environments = @{
            Dev = @{ AzTenantName = 'synthetic.onmicrosoft.com'; HasExchangeOnline = $false; HasSharePointOnline = $false }
        } } } }
        $names = @('Dev')
        $roles = 'M365DscSetupApplication','M365DscLcmApplication','M365DscExportApplication'
        $deploymentId = 'synthetic-deployment'
        $root = 'C:\SyntheticSource'
        Mock Connect-M365DscEnvironmentContext { @{ Tenant = @{ Id = 'synthetic-tenant' }; Subscription = @{ Id = 'synthetic-subscription' } } }
        Mock Connect-M365Dsc {}
        Mock Test-M365DscConnection { $true }
        Mock New-M365DscIdentity {
            @{ AppId = 'synthetic-app'; AppPrincipalId = 'synthetic-principal'; CertificateThumbprint = $certificate.Thumbprint }
        }
        Mock Test-M365DscSecret { $false }
        Mock Set-M365DscSecret {}
        Mock Add-M365DscIdentityPermission {}
        Mock Get-AzRoleAssignment {}
        Mock New-AzRoleAssignment {}
        Mock Get-Item { $certificate } -ParameterFilter { $LiteralPath -like 'Cert:*' }
        Mock Get-M365DscStoredCertificate {
            @{ Thumbprint = $certificate.Thumbprint; Pfx = [byte[]]@(1,2,3); Password = ConvertTo-M365DscSecureString 'synthetic-pfx'; NotBefore = $certificate.NotBefore; NotAfter = $certificate.NotAfter }
        }
        Mock Test-M365DscCertificateAuthentication {}
        Mock Remove-M365DscPendingCertificate {}
        Mock Save-M365DscKdbxEnvironmentConfiguration {}
        Mock Disconnect-M365Dsc {}
    }
    It 'Stores each role certificate before environment metadata and grants only subscription Reader on Azure' {
        & $register
        Should -Invoke Set-M365DscSecret -Times 3 -Exactly -ParameterFilter {
            $Name -like 'Certificate/Dev/*' -and $Attachment.Length -gt 0 -and $Value -is [securestring]
        }
        Should -Invoke New-M365DscIdentity -Times 6 -Exactly -ParameterFilter { $Name -like '*-synthetic-deployment' }
        Should -Invoke Add-M365DscIdentityPermission -Times 1 -Exactly -ParameterFilter {
            $AccessType -eq 'Read' -and $SkipAzurePermissions -and -not $AddToGlobalAdminRole
        }
        Should -Invoke New-AzRoleAssignment -Times 3 -Exactly -ParameterFilter {
            $RoleDefinitionName -eq 'Reader' -and $Scope -eq '/subscriptions/synthetic-subscription'
        }
        Should -Invoke Save-M365DscKdbxEnvironmentConfiguration -Times 1 -Exactly -ParameterFilter {
            $Path -eq 'C:\SyntheticSource\source\Global\Azure.yml' -and
            $EnvironmentName -eq 'Dev' -and $Metadata.Identities.Count -eq 3
        }
    }
    It 'Does not report completed environment metadata when encrypted certificate persistence fails' {
        Mock Set-M365DscSecret { throw 'Synthetic encrypted-store failure' } -ParameterFilter { $Name -like 'Certificate/*' }
        { & $register } | Should -Throw '*encrypted-store failure*'
        Should -Invoke Save-M365DscKdbxEnvironmentConfiguration -Times 0
        Should -Invoke Disconnect-M365Dsc -Times 1 -Exactly
    }
    It 'Rejects an unrelated application binding without changing its saved recovery records' {
        Mock Test-M365DscSecret { $true }
        Mock Get-M365DscSecret { ConvertTo-M365DscSecureString 'unrelated-app' }
        { & $register } | Should -Throw '*binding mismatch*'
        Should -Invoke Set-M365DscSecret -Times 0
        Should -Invoke New-M365DscIdentity -Times 0 -ParameterFilter { $GenereateCertificate }
    }
    It 'Reattaches and verifies retained certificates before creating new application bindings' {
        Mock New-M365DscIdentity {
            @{ Id = 'app-object'; AppId = 'synthetic-app'; AppPrincipalId = 'synthetic-principal' }
        }
        Mock Test-M365DscSecret { $Name -like 'Certificate/*' }
        Mock Get-M365DscStoredCertificate {
            @{
                Thumbprint = $registrationCertificate.Thumbprint
                Pfx = $registrationCertificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx, 'synthetic-pfx')
                Password = ConvertTo-M365DscSecureString 'synthetic-pfx'
            }
        }
        Mock Add-M365DscApplicationCertificate {}
        Mock Get-Item { @{ HasPrivateKey = $true } } -ParameterFilter { $LiteralPath -like 'Cert:*' }
        Mock Set-M365DscRegistrationCertificate {
            @{ Thumbprint = $registrationCertificate.Thumbprint; Pfx = [byte[]]@(1,2,3); Password = ConvertTo-M365DscSecureString 'synthetic-pfx' }
        }
        & $register
        Should -Invoke Add-M365DscApplicationCertificate -Times 3 -Exactly -ParameterFilter { $ApplicationObjectId -eq 'app-object' }
        Should -Invoke Test-M365DscCertificateAuthentication -Times 3 -Exactly
        Should -Invoke Set-M365DscSecret -Times 3 -Exactly -ParameterFilter { $Name -like 'Application/Dev/*' }
    }
    It 'Leaves the new application unbound when retained certificate authentication fails' {
        Mock New-M365DscIdentity {
            @{ Id = 'app-object'; AppId = 'synthetic-app'; AppPrincipalId = 'synthetic-principal' }
        }
        Mock Test-M365DscSecret { $Name -like 'Certificate/*' }
        Mock Get-M365DscStoredCertificate {
            @{
                Pfx = $registrationCertificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx, 'synthetic-pfx')
                Password = ConvertTo-M365DscSecureString 'synthetic-pfx'
            }
        }
        Mock Add-M365DscApplicationCertificate {}
        Mock Test-M365DscCertificateAuthentication { throw 'Synthetic authentication failure' }
        { & $register } | Should -Throw '*Synthetic authentication failure*'
        Should -Invoke Set-M365DscSecret -Times 0 -ParameterFilter { $Name -like 'Application/*' }
    }
}

Describe 'Provisioning KDBX credential and metadata hydration' {
    BeforeAll {
        $preflights = @{}
        foreach ($lab in 'Azure', 'AutomatedLab') {
            $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\$lab\30 Create Agent VMs.ps1"
            $start = $ast.EndBlock.Statements | Where-Object {
                $_ -is [Management.Automation.Language.AssignmentStatementAst] -and
                $_.Left.Extent.Text -eq '$datum' -and $_.Extent.Text -like '*New-DatumStructure*'
            } | Select-Object -First 1
            $end = $ast.EndBlock.Statements | Where-Object {
                $_ -is [Management.Automation.Language.ForEachStatementAst]
            } | Select-Object -First 1
            $preflights[$lab] = [scriptblock]::Create(
                $ast.Extent.Text.Substring($start.Extent.StartOffset, $end.Extent.EndOffset - $start.Extent.StartOffset))
        }
        function New-DatumStructure { [CmdletBinding()]param($DefinitionFile) }
        function Get-M365DscProjectConfiguration { param($Datum) $Datum }
        function Get-M365DscProjectSecrets { param($Datum, $CredentialType) }
        function Update-M365DscEnvironmentMetadata {
            param($Datum, $ProjectName, $EnvironmentName, [switch]$IncludeCredentials, $CredentialIdentityName)
        }
        function Write-M365DscEnvironmentContext { param($EnvironmentName, $TenantName, $TenantId, $SubscriptionId, $Operation) }
        function Connect-M365Dsc {
            [CmdletBinding()]param($TenantId, $TenantName, $SubscriptionId, $ServicePrincipalId, $CertificateThumbprint, $SkipExchangeOnline)
        }
        function Test-M365DscConnection { [CmdletBinding()]param($TenantId, $SubscriptionId, $SkipExchangeOnline) }
    }
    BeforeEach {
        $EnvironmentName = @('Dev')
        $BuildAgentPassword = $null
        $publicDatum = @{ Global = @{
            ProjectSettings = @{ ProjectName = 'synthetic'; BuildAgents = @{ UserName = 'yaml-worker' } }
            Azure = @{ Environments = [ordered]@{
                Dev = @{ AzTenantName = 'dev.example'; HasExchangeOnline = $false; Identities = @(@{ Name = 'M365DscSetupApplication' }) }
                Test = @{ AzTenantName = 'test.example'; HasExchangeOnline = $true; Identities = @(@{ Name = 'M365DscSetupApplication' }) }
            } }
        } }
        Mock Write-Host {}
        Mock Write-M365DscEnvironmentContext {}
        Mock New-DatumStructure { $publicDatum }
        Mock Get-M365DscProjectSecrets {
            $Datum.Global.ProjectSettings.BuildAgents.Password = 'encrypted-worker-password'
            $Datum
        }
        Mock Update-M365DscEnvironmentMetadata {
            foreach ($name in $EnvironmentName) {
                $target = $Datum.Global.Azure.Environments[$name]
                $target.AzTenantId = "tenant-$name"
                $target.AzSubscriptionId = "subscription-$name"
                $target.Identities = @(@{
                    Name = 'M365DscSetupApplication'; ApplicationId = "app-$name"; CertificateThumbprint = "thumbprint-$name"
                })
            }
            $Datum
        }
        Mock Connect-M365Dsc {}
        Mock Test-M365DscConnection { $true }
    }
    It 'Hydrates only the selected <Lab> environment and worker password before connection' -TestCases @(
        @{ Lab = 'Azure' }, @{ Lab = 'AutomatedLab' }
    ) {
        param($Lab)
        & $preflights[$Lab]
        Should -Invoke Get-M365DscProjectSecrets -Times 1 -Exactly -ParameterFilter { $CredentialType -eq 'build-agent-password' }
        Should -Invoke Update-M365DscEnvironmentMetadata -Times 1 -Exactly -ParameterFilter {
            @($EnvironmentName).Count -eq 1 -and @($EnvironmentName)[0] -eq 'Dev'
        }
        Should -Invoke Connect-M365Dsc -Times 1 -Exactly -ParameterFilter {
            $TenantId -eq 'tenant-Dev' -and $SubscriptionId -eq 'subscription-Dev' -and $SkipExchangeOnline
        }
        if ($Lab -eq 'AutomatedLab') {
            Should -Invoke Connect-M365Dsc -Times 1 -Exactly -ParameterFilter {
                $ServicePrincipalId -eq 'app-Dev' -and $CertificateThumbprint -eq 'thumbprint-Dev'
            }
        }
        $publicDatum.Global.ProjectSettings.BuildAgents.Password | Should -Be 'encrypted-worker-password'
        $publicDatum.Global.ProjectSettings.BuildAgents.UserName | Should -Be 'yaml-worker'
        $publicDatum.Global.Azure.Environments.Test.AzTenantId | Should -BeNullOrEmpty
        $publicDatum.Global.Azure.Environments.Test.HasExchangeOnline | Should -BeTrue
    }
    It 'Stops <Lab> before Azure access if encrypted metadata cannot be hydrated' -TestCases @(
        @{ Lab = 'Azure' }, @{ Lab = 'AutomatedLab' }
    ) {
        param($Lab)
        Mock Update-M365DscEnvironmentMetadata { throw 'Synthetic encrypted metadata mismatch' }
        { & $preflights[$Lab] } | Should -Throw '*encrypted metadata mismatch*'
        Should -Invoke Connect-M365Dsc -Times 0
        Should -Invoke Test-M365DscConnection -Times 0
    }
}

Describe 'Subscription resource provider readiness' {
    BeforeAll {
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\Azure\AzHelpers.psm1"
        $function = $ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Initialize-M365DscResourceProvider'
        }
        . ([scriptblock]::Create($function.Extent.Text))
        function Get-AzContext { [CmdletBinding()]param() }
        function Get-AzResourceProvider { [CmdletBinding()]param($ProviderNamespace) }
        function Register-AzResourceProvider { [CmdletBinding()]param($ProviderNamespace) }
    }
    BeforeEach {
        $context = @{ Subscription = @{ Id = 'synthetic-subscription' } }
        Mock Get-AzContext { $context }
        Mock Get-AzResourceProvider { @{ RegistrationState = 'Registered' } }
        Mock Register-AzResourceProvider {}
        Mock Start-Sleep {}
        Mock Write-Host {}
    }
    It 'Leaves registered providers unchanged and checks them in the expected subscription context' {
        Initialize-M365DscResourceProvider -SubscriptionId 'synthetic-subscription' `
            -ProviderNamespace 'Microsoft.Compute', 'Microsoft.Network', 'Microsoft.ManagedIdentity'
        Should -Invoke Get-AzContext -Times 1 -Exactly
        Should -Invoke Get-AzResourceProvider -Times 3 -Exactly
        Should -Invoke Register-AzResourceProvider -Times 0
        Should -Invoke Start-Sleep -Times 0
    }
    It 'Registers a missing provider once and waits for Azure to report Registered' {
        $states = [Collections.Generic.Queue[string]]::new()
        foreach ($state in 'NotRegistered', 'Registering', 'Registered') { $states.Enqueue($state) }
        Mock Get-AzResourceProvider { @{ RegistrationState = $states.Dequeue() } }
        Initialize-M365DscResourceProvider -SubscriptionId 'synthetic-subscription' -ProviderNamespace 'Microsoft.Network'
        Should -Invoke Register-AzResourceProvider -Times 1 -Exactly -ParameterFilter {
            $ProviderNamespace -eq 'Microsoft.Network'
        }
        Should -Invoke Get-AzResourceProvider -Times 3 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 5 }
    }
    It 'Waits for an in-progress registration without submitting a duplicate request' {
        $states = [Collections.Generic.Queue[string]]::new()
        foreach ($state in 'Registering', 'Registered') { $states.Enqueue($state) }
        Mock Get-AzResourceProvider { @{ RegistrationState = $states.Dequeue() } }
        Initialize-M365DscResourceProvider -ProviderNamespace 'Microsoft.Compute'
        Should -Invoke Register-AzResourceProvider -Times 0
        Should -Invoke Get-AzResourceProvider -Times 2 -Exactly
    }
    It 'Refreshes a registered provider when a deployment error or feature registration requires it' {
        Initialize-M365DscResourceProvider -SubscriptionId 'synthetic-subscription' -ProviderNamespace 'Microsoft.Network' -ForceRegistration
        Should -Invoke Register-AzResourceProvider -Times 1 -Exactly -ParameterFilter { $ProviderNamespace -eq 'Microsoft.Network' }
        Should -Invoke Get-AzResourceProvider -Times 2 -Exactly
    }
    It 'Reports a bounded registration timeout instead of proceeding with resource provisioning' {
        Mock Get-AzResourceProvider { @{ RegistrationState = 'Registering' } }
        { Initialize-M365DscResourceProvider -ProviderNamespace 'Microsoft.Network' } |
            Should -Throw "*Microsoft.Network*synthetic-subscription*60 probes*"
        Should -Invoke Get-AzResourceProvider -Times 61 -Exactly
        Should -Invoke Start-Sleep -Times 59 -Exactly
    }
    It 'Propagates registration permission failures without retrying indefinitely' {
        Mock Get-AzResourceProvider { @{ RegistrationState = 'NotRegistered' } }
        Mock Register-AzResourceProvider { throw 'Synthetic authorization denial' }
        { Initialize-M365DscResourceProvider -ProviderNamespace 'Microsoft.ManagedIdentity' } |
            Should -Throw '*authorization denial*'
        Should -Invoke Start-Sleep -Times 0
    }
    It 'Rejects an unexpected subscription before requesting or changing registrations' {
        { Initialize-M365DscResourceProvider -SubscriptionId 'different-subscription' -ProviderNamespace 'Microsoft.Network' } |
            Should -Throw '*does not match*'
        Should -Invoke Get-AzResourceProvider -Times 0
        Should -Invoke Register-AzResourceProvider -Times 0
    }
    It 'Stops when Azure does not return a registration state' {
        Mock Get-AzResourceProvider { $null }
        { Initialize-M365DscResourceProvider -ProviderNamespace 'Microsoft.Network' } |
            Should -Throw '*did not return a registration state*'
        Should -Invoke Register-AzResourceProvider -Times 0
    }
}

Describe 'Deployment registration exception recovery' {
    BeforeAll {
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\Azure\AzHelpers.psm1"
        $function = $ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Invoke-M365DscResourceGroupDeployment'
        }
        . ([scriptblock]::Create($function.Extent.Text))
        function Get-AzContext { [CmdletBinding()]param() }
        function Get-AzProviderFeature { [CmdletBinding()]param($ProviderNamespace, $FeatureName) }
        function Register-AzProviderFeature { [CmdletBinding()]param($ProviderNamespace, $FeatureName) }
        function Initialize-M365DscResourceProvider { [CmdletBinding()]param($SubscriptionId, $ProviderNamespace, [switch]$ForceRegistration) }
        function New-AzResourceGroupDeployment { [CmdletBinding()]param($Name, $ResourceGroupName, $TemplateFile, $TemplateParameterObject, $Tag, [switch]$AsJob) }
        function Get-AzResourceGroupDeploymentOperation { [CmdletBinding()]param($ResourceGroupName, $DeploymentName) }
        function Wait-Job { [CmdletBinding()]param($Job, $Timeout) }
        function Receive-Job { [CmdletBinding()]param($Job) }
        function Remove-Job { [CmdletBinding()]param($Job, [switch]$Force) }
    }
    BeforeEach {
        $parameters = @{
            Name = 'build-agent-Prod'; ResourceGroupName = 'synthetic-rg'; TemplateFile = 'synthetic.bicep'
            TemplateParameterObject = @{ vmName = 'synthetic-vm'; adminPassword = 'synthetic-test-value' }
            Tag = @{ Environment = 'Prod' }
        }
        $featureError = 'Subscription /subscriptions/synthetic-subscription/resourceGroups//providers/Microsoft.Network/subscriptions/ is not registered for feature Microsoft.Network/AllowBringYourOwnPublicIpAddress required to carry out the requested operation. (Code: SubscriptionNotRegisteredForFeature)'
        Mock Get-AzContext { @{ Subscription = @{ Id = 'synthetic-subscription' } } }
        Mock Get-AzProviderFeature { @{ RegistrationState = 'Registered' } }
        Mock Register-AzProviderFeature {}
        Mock Initialize-M365DscResourceProvider {}
        Mock New-AzResourceGroupDeployment { @{ ProvisioningState = 'Succeeded' } }
        Mock Start-Sleep {}
        Mock Write-Host {}
        Mock Write-Warning {}
    }
    It 'Returns a successful deployment without changing registrations' {
        (Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters).ProvisioningState |
            Should -Be 'Succeeded'
        Should -Invoke Get-AzProviderFeature -Times 0
        Should -Invoke Initialize-M365DscResourceProvider -Times 0
        Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
    }
    It 'Reports Azure operation states while a deployment job runs and returns its result' {
        $job = @{ State = 'Running' }
        $waits = [Collections.Generic.List[int]]::new()
        Mock New-AzResourceGroupDeployment { $job }
        Mock Wait-Job {
            $waits.Add(1)
            if ($waits.Count -eq 2) { $job.State = 'Completed'; return $job }
        }
        Mock Get-AzResourceGroupDeploymentOperation {
            @{ ProvisioningState = 'Running'; TargetResource = 'Microsoft.Network/virtualNetworkGateways/test-vpn' }
            @{ ProvisioningState = 'Succeeded'; TargetResource = 'Microsoft.Network/virtualNetworks/test-vnet' }
        }
        Mock Receive-Job { @{ ProvisioningState = 'Succeeded' } }
        Mock Remove-Job {}

        (Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters -ShowProgress).ProvisioningState |
            Should -Be 'Succeeded'
        Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly -ParameterFilter { $AsJob }
        Should -Invoke Get-AzResourceGroupDeploymentOperation -Times 1 -Exactly -ParameterFilter {
            $ResourceGroupName -eq 'synthetic-rg' -and $DeploymentName -eq 'build-agent-Prod'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -like '*Running: Microsoft.Network/virtualNetworkGateways/test-vpn*' }
        Should -Invoke Remove-Job -Times 1 -Exactly
    }
    It 'Continues monitoring after operation status queries fail and surfaces the warning' {
        $job = @{ State = 'Running' }
        $waits = [Collections.Generic.List[int]]::new()
        Mock New-AzResourceGroupDeployment { $job }
        Mock Wait-Job {
            $waits.Add(1)
            if ($waits.Count -eq 3) { $job.State = 'Completed'; return $job }
        }
        Mock Get-AzResourceGroupDeploymentOperation { throw 'Synthetic status query failure' }
        Mock Receive-Job { @{ ProvisioningState = 'Succeeded' } }
        Mock Remove-Job {}

        (Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters -ShowProgress).ProvisioningState |
            Should -Be 'Succeeded'
        Should -Invoke Get-AzResourceGroupDeploymentOperation -Times 2 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Synthetic status query failure*retried*' }
        Should -Invoke Remove-Job -Times 1 -Exactly
    }
    It 'Propagates deployment job failures and cleans up the job' {
        $job = @{ State = 'Failed' }
        Mock New-AzResourceGroupDeployment { $job }
        Mock Wait-Job { $job }
        Mock Receive-Job { throw 'Synthetic Azure deployment failure' }
        Mock Remove-Job {}

        { Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters -ShowProgress } |
            Should -Throw '*Synthetic Azure deployment failure*'
        Should -Invoke Remove-Job -Times 1 -Exactly
    }
    It 'Recovers a registration error returned by a deployment job and retries with progress' {
        $jobs = [Collections.Generic.List[object]]::new()
        Mock New-AzResourceGroupDeployment {
            $job = @{ State = 'Completed' }
            $jobs.Add($job)
            $job
        }
        Mock Wait-Job { $Job }
        Mock Receive-Job {
            if ($jobs.Count -eq 1) { throw $featureError }
            @{ ProvisioningState = 'Succeeded' }
        }
        Mock Remove-Job {}

        (Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters -ShowProgress).ProvisioningState |
            Should -Be 'Succeeded'
        Should -Invoke Initialize-M365DscResourceProvider -Times 1 -Exactly -ParameterFilter {
            $ProviderNamespace -eq 'Microsoft.Network' -and $ForceRegistration
        }
        Should -Invoke New-AzResourceGroupDeployment -Times 2 -Exactly -ParameterFilter { $AsJob }
        Should -Invoke Remove-Job -Times 2 -Exactly
    }
    It 'Rejects a completed deployment job without a deployment result' {
        $job = @{ State = 'Completed' }
        Mock New-AzResourceGroupDeployment { $job }
        Mock Wait-Job { $job }
        Mock Receive-Job {}
        Mock Remove-Job {}

        { Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters -ShowProgress } |
            Should -Throw '*without one deployment result*'
        Should -Invoke Remove-Job -Times 1 -Exactly
    }
    It 'Registers the exact feature reported in error details, awaits readiness, refreshes its provider and retries the same deployment' {
        $states = [Collections.Generic.Queue[string]]::new()
        foreach ($state in 'NotRegistered', 'Registering', 'Registered') { $states.Enqueue($state) }
        Mock Get-AzProviderFeature { @{ RegistrationState = $states.Dequeue() } }
        $attempts = [Collections.Generic.List[string]]::new()
        Mock New-AzResourceGroupDeployment {
            $attempts.Add($Name)
            $ResourceGroupName | Should -Be $parameters.ResourceGroupName
            $TemplateParameterObject | Should -Be $parameters.TemplateParameterObject
            $TemplateFile | Should -Be $parameters.TemplateFile
            $Tag | Should -Be $parameters.Tag
            if ($attempts.Count -eq 1) {
                $record = [Management.Automation.ErrorRecord]::new(
                    [InvalidOperationException]::new('Deployment failed'), 'DeploymentFailed',
                    [Management.Automation.ErrorCategory]::InvalidOperation, $null)
                $record.ErrorDetails = [Management.Automation.ErrorDetails]::new($featureError)
                throw $record
            }
            @{ ProvisioningState = 'Succeeded' }
        }
        Mock Initialize-M365DscResourceProvider {
            $states.Count | Should -Be 0
            $attempts.Count | Should -Be 1
        }
        (Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters).ProvisioningState |
            Should -Be 'Succeeded'
        Should -Invoke Register-AzProviderFeature -Times 1 -Exactly -ParameterFilter {
            $ProviderNamespace -eq 'Microsoft.Network' -and $FeatureName -eq 'AllowBringYourOwnPublicIpAddress'
        }
        Should -Invoke Initialize-M365DscResourceProvider -Times 1 -Exactly -ParameterFilter {
            $SubscriptionId -eq 'synthetic-subscription' -and $ProviderNamespace -eq 'Microsoft.Network' -and $ForceRegistration
        }
        Should -Invoke New-AzResourceGroupDeployment -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly
    }
    It 'Awaits in-progress features without registering again' -TestCases @(
        @{ State = 'Registering' }, @{ State = 'Pending' }, @{ State = 'Registered' }
    ) {
        param($State)
        $states = [Collections.Generic.Queue[string]]::new()
        $states.Enqueue($State)
        $states.Enqueue('Registered')
        Mock Get-AzProviderFeature { @{ RegistrationState = $states.Dequeue() } }
        $attempts = [Collections.Generic.List[int]]::new()
        Mock New-AzResourceGroupDeployment {
            $attempts.Add(1)
            if ($attempts.Count -eq 1) { throw $featureError }
            @{ ProvisioningState = 'Succeeded' }
        }
        Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters
        Should -Invoke Register-AzProviderFeature -Times 0
        Should -Invoke Initialize-M365DscResourceProvider -Times 1 -Exactly
    }
    It 'Stops with approval guidance after a bounded pending-feature timeout without retrying deployment' {
        Mock New-AzResourceGroupDeployment { throw $featureError }
        Mock Get-AzProviderFeature { @{ RegistrationState = 'Pending' } }
        { Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters } |
            Should -Throw '*60 probes*Pending*Azure Support*'
        Should -Invoke Get-AzProviderFeature -Times 61 -Exactly
        Should -Invoke Start-Sleep -Times 59 -Exactly
        Should -Invoke Register-AzProviderFeature -Times 0
        Should -Invoke Initialize-M365DscResourceProvider -Times 0
        Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
    }
    It 'Propagates feature registration authorization errors without a deployment retry' {
        Mock New-AzResourceGroupDeployment { throw $featureError }
        Mock Get-AzProviderFeature { @{ RegistrationState = 'NotRegistered' } }
        Mock Register-AzProviderFeature { throw 'Synthetic AuthorizationFailed' }
        { Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters } |
            Should -Throw '*AuthorizationFailed*'
        Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
        Should -Invoke Initialize-M365DscResourceProvider -Times 0
    }
    It 'Refreshes only the namespace reported by a provider registration error and retries once' {
        $attempts = [Collections.Generic.List[int]]::new()
        Mock New-AzResourceGroupDeployment {
            $attempts.Add(1)
            if ($attempts.Count -eq 1) { throw "MissingSubscriptionRegistration: The subscription is not registered to use namespace 'Microsoft.Network'." }
            @{ ProvisioningState = 'Succeeded' }
        }
        Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters
        Should -Invoke Initialize-M365DscResourceProvider -Times 1 -Exactly -ParameterFilter {
            $SubscriptionId -eq 'synthetic-subscription' -and $ProviderNamespace -eq 'Microsoft.Network' -and $ForceRegistration
        }
        Should -Invoke Get-AzProviderFeature -Times 0
        Should -Invoke New-AzResourceGroupDeployment -Times 2 -Exactly
    }
    It 'Does not keep retrying when the same feature error remains after recovery' {
        Mock New-AzResourceGroupDeployment { throw $featureError }
        { Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters } |
            Should -Throw '*SubscriptionNotRegisteredForFeature*'
        Should -Invoke Initialize-M365DscResourceProvider -Times 1 -Exactly
        Should -Invoke New-AzResourceGroupDeployment -Times 2 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*still failed*Azure Support*' }
    }
    It 'Preserves unrelated or unidentifiable errors without registration changes' -TestCases @(
        @{ Message = 'AuthorizationFailed: permission denied' },
        @{ Message = 'SubscriptionNotRegisteredForFeature: no feature identified' },
        @{ Message = 'InvalidTemplate: invalid namespace Microsoft.Network' }
    ) {
        param($Message)
        Mock New-AzResourceGroupDeployment { throw $Message }
        { Invoke-M365DscResourceGroupDeployment -SubscriptionId 'synthetic-subscription' -DeploymentParameters $parameters } |
            Should -Throw "*$Message*"
        Should -Invoke Get-AzProviderFeature -Times 0
        Should -Invoke Initialize-M365DscResourceProvider -Times 0
        Should -Invoke New-AzResourceGroupDeployment -Times 1 -Exactly
    }
    It 'Rejects a different active subscription before attempting deployment or registration' {
        { Invoke-M365DscResourceGroupDeployment -SubscriptionId 'other-subscription' -DeploymentParameters $parameters } |
            Should -Throw '*does not match*'
        Should -Invoke New-AzResourceGroupDeployment -Times 0
        Should -Invoke Get-AzProviderFeature -Times 0
    }
}

Describe 'Worker VM provisioning backend isolation' {
    BeforeAll {
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\Azure\30 Create Agent VMs.ps1"
        $loop = $ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.ForEachStatementAst] -and
            $_.Extent.Text -like '*Provisioning worker VMs*'
        }
        $provision = [scriptblock]::Create($loop.Extent.Text)
        function Write-M365DscEnvironmentContext { param($EnvironmentName, $TenantName, $TenantId, $SubscriptionId, $Operation) }
        function Connect-M365Dsc { [CmdletBinding()]param($TenantId, $TenantName, $SubscriptionId, $SkipExchangeOnline) }
        function Set-AzContext { [CmdletBinding()]param($TenantId, $SubscriptionId) }
        function Initialize-M365DscResourceProvider { [CmdletBinding()]param($SubscriptionId, $ProviderNamespace) }
        function Get-M365DscAgentVmName { param($ProjectName, $EnvironmentName) 'synthetic-vm' }
        function Get-M365DscAgentIdentityName { param($ProjectName, $EnvironmentName) 'synthetic-identity' }
        function Get-M365DscAgentResourceGroupName { param($ProjectName, $EnvironmentName) 'synthetic-rg' }
        function Get-M365DscAgentVm { param($ProjectName, $EnvironmentName) }
        function Get-M365DscSecretBackend { param($Datum) $Datum.Global.ProjectSettings.SecretStorage }
        function Get-AzVM { [CmdletBinding()]param($ResourceGroupName, $Name, [switch]$Status) }
        function Start-AzVM { [CmdletBinding()]param($ResourceGroupName, $Name) }
        function Get-AzSnapshot { [CmdletBinding()]param($ResourceGroupName) }
        function New-AzSnapshotConfig { [CmdletBinding()]param($SourceResourceId, $Location, $CreateOption, $SkuName, $Tag) }
        function New-AzSnapshot { [CmdletBinding()]param($ResourceGroupName, $SnapshotName, $Snapshot) }
        function Update-AzTag { [CmdletBinding()]param($ResourceId, $Tag, $Operation) }
        function bicep {}
        function Get-AzResourceGroup { [CmdletBinding()]param($Name) }
        function New-AzResourceGroup { [CmdletBinding()]param($Name, $Location, $Tag) }
        function Invoke-M365DscResourceGroupDeployment { [CmdletBinding()]param($SubscriptionId, $DeploymentParameters) }
    }
    BeforeEach {
        $datum = @{ Global = @{
            ProjectSettings = @{ ProjectName = 'synthetic'; SecretStorage = 'Kdbx'; BuildAgents = @{ AzureLocation = 'westeurope' } }
            Azure = @{ Environments = @{ Dev = @{
                AzTenantName = 'synthetic.onmicrosoft.com'; AzTenantId = 'synthetic-tenant'
                AzSubscriptionId = 'synthetic-subscription'; HasExchangeOnline = $false
            } } }
        } }
        $environments = @('Dev')
        $vmResourceGroupNames = @{}
        $existingVm = @{
            Name = 'synthetic-vm'; ResourceGroupName = 'synthetic-rg'; Location = 'westeurope'
            Statuses = @(@{ Code = 'PowerState/running' })
            StorageProfile = @{ OsDisk = @{ ManagedDisk = @{
                Id = '/subscriptions/synthetic-subscription/resourceGroups/synthetic-rg/providers/Microsoft.Compute/disks/synthetic-vm-osdisk'
            } }; DataDisks = @() }
        }
        Mock Write-Host {}
        Mock Write-M365DscEnvironmentContext {}
        Mock Connect-M365Dsc {}
        Mock Set-AzContext {}
        Mock Initialize-M365DscResourceProvider {}
        Mock Get-M365DscAgentVm { $existingVm }
        Mock Get-AzVM { $existingVm }
        Mock Start-AzVM {}
        Mock Get-AzSnapshot { @() }
        Mock New-AzSnapshotConfig { @{ SourceResourceId = $SourceResourceId } }
        Mock New-AzSnapshot { @{ Name = $SnapshotName } }
        Mock Update-AzTag {}
    }
    It 'Reuses the existing KDBX VM and reaches disk snapshot creation without any Key Vault name' {
        & $provision
        $vmResourceGroupNames.Dev | Should -Be 'synthetic-rg'
        Should -Invoke New-AzSnapshot -Times 1 -Exactly -ParameterFilter {
            $ResourceGroupName -eq 'synthetic-rg' -and $SnapshotName -eq 'synthetic-vm-AfterInstall'
        }
        Should -Invoke Update-AzTag -Times 0
    }
    It 'Checks the required providers in each selected subscription before looking up or provisioning VMs' {
        $datum.Global.Azure.Environments.Test = $datum.Global.Azure.Environments.Dev.Clone()
        $datum.Global.Azure.Environments.Test.AzSubscriptionId = 'synthetic-second-subscription'
        $environments = @('Dev', 'Test')
        $checked = [Collections.Generic.List[string]]::new()
        Mock Initialize-M365DscResourceProvider {
            $ProviderNamespace | Should -Be @('Microsoft.Compute', 'Microsoft.Network', 'Microsoft.ManagedIdentity')
            $checked.Add($SubscriptionId)
        }
        Mock Get-M365DscAgentVm {
            $checked | Should -Contain $datum.Global.Azure.Environments[$EnvironmentName].AzSubscriptionId
            $existingVm
        }
        & $provision
        $checked.ToArray() | Should -Be @('synthetic-subscription', 'synthetic-second-subscription')
    }
    It 'Stops before looking up or creating VM resources if required providers are not ready' {
        Mock Initialize-M365DscResourceProvider { throw 'Synthetic provider registration failed' }
        { & $provision } | Should -Throw '*provider registration failed*'
        Should -Invoke Get-M365DscAgentVm -Times 0
        Should -Invoke Get-AzVM -Times 0
        Should -Invoke New-AzSnapshot -Times 0
    }
    It 'Uses registration recovery for new VM deployments and continues only after success' {
        Mock Get-M365DscAgentVm { $null }
        Mock Get-AzResourceGroup { @{ ResourceGroupName = 'synthetic-rg' } }
        Mock Invoke-M365DscResourceGroupDeployment { @{ ProvisioningState = 'Succeeded' } }
        & $provision
        Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 1 -Exactly -ParameterFilter {
            $SubscriptionId -eq 'synthetic-subscription' -and
            $DeploymentParameters.Name -eq 'build-agent-Dev' -and
            $DeploymentParameters.ResourceGroupName -eq 'synthetic-rg' -and
            $DeploymentParameters.TemplateFile -like '*buildAgent.bicep' -and
            $DeploymentParameters.TemplateParameterObject.vmName -eq 'synthetic-vm'
        }
        Should -Invoke New-AzSnapshot -Times 1 -Exactly
        Should -Invoke Update-AzTag -Times 1 -Exactly -ParameterFilter {
            $ResourceId -eq $existingVm.StorageProfile.OsDisk.ManagedDisk.Id -and $Operation -eq 'Merge' -and
            $Tag.Project -eq 'synthetic' -and $Tag.Environment -eq 'Dev' -and $Tag.ManagedBy -eq 'Bicep'
        }
        Should -Invoke New-AzSnapshotConfig -Times 1 -Exactly -ParameterFilter {
            $Tag.Project -eq 'synthetic' -and $Tag.Environment -eq 'Dev' -and $Tag.ManagedBy -eq 'Bicep'
        }
        Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 1 -Exactly -ParameterFilter {
            $DeploymentParameters.TemplateParameterObject.tags.Project -eq 'synthetic' -and
            $DeploymentParameters.TemplateParameterObject.tags.Environment -eq 'Dev' -and
            $DeploymentParameters.TemplateParameterObject.tags.ManagedBy -eq 'Bicep'
        }
    }
    It 'Retries OS disk tagging for an existing Bicep worker in its owned group' {
        $existingVm.Tags = @{ Project = 'synthetic'; Environment = 'Dev'; ManagedBy = 'Bicep' }
        Mock Get-AzResourceGroup { @{ Tags = @{ Project = 'synthetic'; Environment = 'Dev'; ManagedBy = 'Bicep' } } }
        & $provision
        Should -Invoke Update-AzTag -Times 1 -Exactly
    }
    It 'Tags a newly created resource group with the same ownership as its resources' {
        Mock Get-M365DscAgentVm { $null }
        Mock Get-AzResourceGroup { $null }
        Mock New-AzResourceGroup {}
        Mock Invoke-M365DscResourceGroupDeployment { @{ ProvisioningState = 'Succeeded' } }
        & $provision
        Should -Invoke New-AzResourceGroup -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'synthetic-rg' -and $Tag.Project -eq 'synthetic' -and
            $Tag.Environment -eq 'Dev' -and $Tag.ManagedBy -eq 'Bicep'
        }
    }
    It 'Does not claim disks belonging to adopted workers or unowned resource groups' {
        $existingVm.Tags = @{ Project = 'synthetic'; Environment = 'Dev'; ManagedBy = 'Bicep' }
        Mock Get-AzResourceGroup { @{ Tags = @{ Project = 'other'; Environment = 'Dev'; ManagedBy = 'Bicep' } } }
        & $provision
        Should -Invoke Update-AzTag -Times 0
    }
    It 'Rejects an unexpected OS disk instead of claiming it' {
        Mock Get-M365DscAgentVm { $null }
        Mock Get-AzResourceGroup { @{ ResourceGroupName = 'synthetic-rg' } }
        Mock Invoke-M365DscResourceGroupDeployment { @{ ProvisioningState = 'Succeeded' } }
        $existingVm.StorageProfile.OsDisk.ManagedDisk.Id = '/subscriptions/other/disks/unrelated'
        { & $provision } | Should -Throw '*expected Bicep OS disk*'
        Should -Invoke Update-AzTag -Times 0
        Should -Invoke New-AzSnapshot -Times 0
    }
    It 'Stops provisioning if disk tagging fails' {
        Mock Get-M365DscAgentVm { $null }
        Mock Get-AzResourceGroup { @{ ResourceGroupName = 'synthetic-rg' } }
        Mock Invoke-M365DscResourceGroupDeployment { @{ ProvisioningState = 'Succeeded' } }
        Mock Update-AzTag { throw 'Synthetic tag failure' }
        { & $provision } | Should -Throw '*Synthetic tag failure*'
        Should -Invoke New-AzSnapshot -Times 0
    }
}

Describe 'Worker managed identity tenant isolation' {
    BeforeAll {
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\Azure\30 Create Agent VMs.ps1"
        $loop = $ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.ForEachStatementAst] -and
            $_.Extent.Text -like '*Assigning VM managed identities and permissions*'
        }
        $assignIdentities = [scriptblock]::Create($loop.Extent.Text)
        function Write-M365DscEnvironmentContext { param($EnvironmentName, $TenantName, $TenantId, $SubscriptionId, $KeyVaultName, $Operation) }
        function Connect-M365Dsc { [CmdletBinding()]param($TenantId, $TenantName, $SubscriptionId, $SkipExchangeOnline) }
        function Set-AzContext { [CmdletBinding()]param($TenantId, $SubscriptionId) }
        function Get-AzContext { [CmdletBinding()]param() }
        function Get-M365DscAgentVmName { param($ProjectName, $EnvironmentName) "vm-$EnvironmentName" }
        function Get-M365DscAgentIdentityName { param($ProjectName, $EnvironmentName) "identity-$EnvironmentName" }
        function Get-AzVM { [CmdletBinding()]param($ResourceGroupName, $Name, [switch]$Status) }
        function Get-AzResource { [CmdletBinding()]param($ResourceGroupName, $ResourceType) }
        function New-AzResource { [CmdletBinding()]param($ResourceName, $ResourceGroupName, $ResourceType, $ApiVersion, $Location, $PropertyObject, $Tag, [switch]$Force) }
        function Get-AzUserAssignedIdentity { [CmdletBinding()]param($ResourceGroupName) }
        function New-AzUserAssignedIdentity { [CmdletBinding()]param($Name, $ResourceGroupName, $Location) }
        function Update-AzVM { [CmdletBinding()]param($ResourceGroupName, $VM, $IdentityType, $IdentityId) }
        function New-M365DscIdentity { param($Name, [switch]$OnlyServicePrincipals, [switch]$PassThru) }
        function Add-M365DscIdentityPermission { param($Identity, $AccessType) }
        function Invoke-AzVMRunCommand { [CmdletBinding()]param($ResourceGroupName, $VMName, $CommandId, $ScriptString) }
    }
    BeforeEach {
        $environments = @('Dev', 'Test')
        $EnvironmentName = $null
        $datum = @{ Global = @{
            ProjectSettings = @{ ProjectName = 'synthetic' }
            Azure = @{ Environments = @{
                Dev = @{ AzTenantId = 'tenant-dev'; AzTenantName = 'dev.example'; AzSubscriptionId = 'subscription-dev'; HasExchangeOnline = $false }
                Test = @{ AzTenantId = 'tenant-test'; AzTenantName = 'test.example'; AzSubscriptionId = 'subscription-test'; HasExchangeOnline = $false }
            } }
        } }
        $vmResourceGroupNames = @{ Dev = 'rg-Dev'; Test = 'rg-Test' }
        $activeContext = @{ Tenant = @{ Id = 'tenant-dev' }; Subscription = @{ Id = 'subscription-dev' } }
        $identities = @{
            Dev = @{ Name = 'identity-Dev'; ResourceId = '/subscriptions/subscription-dev/resourceGroups/rg-Dev/providers/Microsoft.ManagedIdentity/userAssignedIdentities/identity-Dev' }
            Test = @{ Name = 'identity-Test'; ResourceId = '/subscriptions/subscription-test/resourceGroups/rg-Test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/identity-Test' }
        }
        Mock Write-Host {}
        Mock Write-M365DscEnvironmentContext {}
        Mock Connect-M365Dsc {}
        Mock Set-AzContext {
            $activeContext.Tenant.Id = $TenantId
            $activeContext.Subscription.Id = $SubscriptionId
        }
        Mock Get-AzContext { $activeContext }
        Mock Get-AzVM {
            @{ Name = $Name; Location = 'westeurope'; Identity = @{
                Type = 'SystemAssigned'; UserAssignedIdentities = @{ '/subscriptions/other/identities/preserved' = @{} }
            } }
        }
        Mock Get-AzResource {
            $environmentName = $ResourceGroupName.Replace('rg-', '')
            $activeContext.Tenant.Id | Should -Be $datum.Global.Azure.Environments[$environmentName].AzTenantId
            $activeContext.Subscription.Id | Should -Be $datum.Global.Azure.Environments[$environmentName].AzSubscriptionId
            $identities[$environmentName]
        }
        Mock New-AzResource { $identities[$ResourceGroupName.Replace('rg-', '')] }
        Mock Get-AzUserAssignedIdentity { throw 'Unexpected AutoRest identity authentication path' }
        Mock New-AzUserAssignedIdentity { throw 'Unexpected AutoRest identity authentication path' }
        Mock Update-AzVM {}
        Mock New-M365DscIdentity { @{ Name = $Name } }
        Mock Add-M365DscIdentityPermission {}
        Mock Invoke-AzVMRunCommand { @{ Status = 'Succeeded' } }
    }
    It 'Switches Dev to Test and reuses each subscription identity without the stale AutoRest token path' {
        & $assignIdentities
        Should -Invoke Get-AzResource -Times 2 -Exactly -ParameterFilter {
            $ResourceType -eq 'Microsoft.ManagedIdentity/userAssignedIdentities'
        }
        Should -Invoke Update-AzVM -Times 1 -Exactly -ParameterFilter {
            $ResourceGroupName -eq 'rg-Test' -and $IdentityType -eq 'SystemAssignedUserAssigned' -and
            $IdentityId -contains $identities.Test.ResourceId -and
            $IdentityId -contains '/subscriptions/other/identities/preserved'
        }
        Should -Invoke New-AzResource -Times 0
        Should -Invoke Get-AzUserAssignedIdentity -Times 0
        Should -Invoke New-AzUserAssignedIdentity -Times 0
        Should -Invoke Invoke-AzVMRunCommand -Times 2 -Exactly
    }
    It 'Creates a missing identity through ARM in the selected Test context before assignment' {
        $environments = @('Test')
        Mock Get-AzResource { $null }
        Mock New-AzResource {
            $activeContext.Tenant.Id | Should -Be 'tenant-test'
            $activeContext.Subscription.Id | Should -Be 'subscription-test'
            $identities.Test
        }
        & $assignIdentities
        Should -Invoke New-AzResource -Times 1 -Exactly -ParameterFilter {
            $ResourceName -eq 'identity-Test' -and $ResourceGroupName -eq 'rg-Test' -and
            $ResourceType -eq 'Microsoft.ManagedIdentity/userAssignedIdentities' -and
            $ApiVersion -eq '2023-01-31' -and $Location -eq 'westeurope' -and $Force -and
            $PropertyObject.Count -eq 0 -and $Tag.Project -eq 'synthetic' -and
            $Tag.Environment -eq 'Test' -and $Tag.ManagedBy -eq 'Bicep'
        }
        Should -Invoke Update-AzVM -Times 1 -Exactly -ParameterFilter { $IdentityId -contains $identities.Test.ResourceId }
    }
    It 'Stops before resource access if tenant or subscription switching failed' -TestCases @(
        @{ TenantId = 'tenant-dev'; SubscriptionId = 'subscription-test' },
        @{ TenantId = 'tenant-test'; SubscriptionId = 'subscription-dev' }
    ) {
        param($TenantId, $SubscriptionId)
        $environments = @('Test')
        Mock Set-AzContext {}
        $activeContext.Tenant.Id = $TenantId
        $activeContext.Subscription.Id = $SubscriptionId
        { & $assignIdentities } | Should -Throw '*Azure context does not match*'
        Should -Invoke Get-AzVM -Times 0
        Should -Invoke Get-AzResource -Times 0
        Should -Invoke New-AzResource -Times 0
        Should -Invoke Update-AzVM -Times 0
    }
    It 'Rejects an identity from the wrong subscription before assigning it or granting permissions' {
        $environments = @('Test')
        Mock Get-AzResource { @{ Name = 'identity-Test'; ResourceId = $identities.Test.ResourceId.Replace('subscription-test', 'subscription-dev') } }
        { & $assignIdentities } | Should -Throw '*expected resource ID*'
        Should -Invoke Update-AzVM -Times 0
        Should -Invoke Add-M365DscIdentityPermission -Times 0
    }
    It 'Preserves an existing identity assignment without updating the VM again' {
        $environments = @('Test')
        Mock Get-AzVM {
            @{ Name = 'vm-Test'; Identity = @{ UserAssignedIdentities = @{ $identities.Test.ResourceId.ToUpperInvariant() = @{} } } }
        }
        & $assignIdentities
        Should -Invoke Update-AzVM -Times 0
        Should -Invoke Add-M365DscIdentityPermission -Times 1 -Exactly
    }
    It 'Propagates identity lookup authorization failures without creating or assigning a replacement' {
        Mock Get-AzResource { throw 'Synthetic AuthorizationFailed' }
        { & $assignIdentities } | Should -Throw '*AuthorizationFailed*'
        Should -Invoke New-AzResource -Times 0
        Should -Invoke Update-AzVM -Times 0
    }
}

Describe 'Agent setup identity tenant isolation' {
    BeforeAll {
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1"
        $loop = $ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.ForEachStatementAst] -and
            $_.Extent.Text -like '*Configuring the Azure DevOps agent*'
        }
        $stop = $loop.Body.Statements | Where-Object {
            $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$vmStatus'
        }
        $prepareAgent = [scriptblock]::Create($loop.Extent.Text.Substring(0, $stop.Extent.StartOffset - $loop.Extent.StartOffset) + '}')
        function Write-M365DscEnvironmentContext { param($EnvironmentName, $TenantName, $TenantId, $SubscriptionId, $KeyVaultName, $Operation) }
        function Connect-M365Dsc { [CmdletBinding()]param($TenantId, $TenantName, $SubscriptionId, $SkipExchangeOnline) }
        function Set-AzContext { [CmdletBinding()]param($TenantId, $SubscriptionId) }
        function Get-AzContext { [CmdletBinding()]param() }
        function Get-M365DscAgentVmName { param($ProjectName, $EnvironmentName) "vm-$EnvironmentName" }
        function Get-M365DscAgentIdentityName { param($ProjectName, $EnvironmentName) "identity-$EnvironmentName" }
        function Get-M365DscAgentVm { param($ProjectName, $EnvironmentName) @{ ResourceGroupName = "rg-$EnvironmentName" } }
        function Get-AzVM { [CmdletBinding()]param($ResourceGroupName, $Name) }
        function Get-AzResource { [CmdletBinding()]param($ResourceGroupName, $ResourceType, $ResourceId, $ApiVersion, [switch]$ExpandProperties) }
        function Get-AzUserAssignedIdentity { [CmdletBinding()]param($ResourceGroupName) }
    }
    BeforeEach {
        $EnvironmentName = $null
        $secretBackend = 'Kdbx'
        $datum = @{ Global = @{
            ProjectSettings = @{ ProjectName = 'synthetic' }
            Azure = @{ Environments = [ordered]@{
                Dev = @{ AzTenantId = 'tenant-dev'; AzTenantName = 'dev.example'; AzSubscriptionId = 'subscription-dev'; HasExchangeOnline = $false }
                Test = @{ AzTenantId = 'tenant-test'; AzTenantName = 'test.example'; AzSubscriptionId = 'subscription-test'; HasExchangeOnline = $false }
            } }
        } }
        $activeContext = @{ Tenant = @{ Id = 'tenant-prod' }; Subscription = @{ Id = 'subscription-prod' } }
        $identities = @{}
        foreach ($name in 'Dev', 'Test') {
            $identities[$name] = @{
                Name = "identity-$name"
                ResourceId = "/subscriptions/subscription-$($name.ToLowerInvariant())/resourceGroups/rg-$name/providers/Microsoft.ManagedIdentity/userAssignedIdentities/identity-$name"
                Properties = @{ clientId = "client-$name"; principalId = "principal-$name" }
            }
        }
        Mock Write-Host {}
        Mock Write-M365DscEnvironmentContext {}
        Mock Connect-M365Dsc {}
        Mock Set-AzContext {
            $activeContext.Tenant.Id = $TenantId
            $activeContext.Subscription.Id = $SubscriptionId
        }
        Mock Get-AzContext { $activeContext }
        Mock Get-AzVM {
            $name = $ResourceGroupName.Replace('rg-', '')
            @{ ResourceGroupName = $ResourceGroupName; Identity = @{ UserAssignedIdentities = @{ $identities[$name].ResourceId = @{} } } }
        }
        Mock Get-AzResource {
            if ($ResourceId) {
                $name = ($ResourceId -split '/')[-1].Replace('identity-', '')
                $ApiVersion | Should -Be '2023-01-31'
                $ExpandProperties | Should -BeTrue
            }
            else {
                if ($ApiVersion -or $ExpandProperties) { throw 'InvalidApiVersionParameter: resource lists use the Microsoft.Resources API.' }
                $name = $ResourceGroupName.Replace('rg-', '')
            }
            $activeContext.Tenant.Id | Should -Be $datum.Global.Azure.Environments[$name].AzTenantId
            $activeContext.Subscription.Id | Should -Be $datum.Global.Azure.Environments[$name].AzSubscriptionId
            if ($ResourceId) { $identities[$name] }
            else { @{ Name = $identities[$name].Name; ResourceId = $identities[$name].ResourceId } }
        }
        Mock Get-AzUserAssignedIdentity { throw 'Unexpected stale AutoRest token path' }
    }
    It 'Switches from the previous Prod context and reads Dev and Test identities using expanded ARM properties' {
        & $prepareAgent
        Should -Invoke Get-AzResource -Times 2 -Exactly -ParameterFilter {
            $ResourceType -eq 'Microsoft.ManagedIdentity/userAssignedIdentities' -and -not $ApiVersion -and -not $ExpandProperties
        }
        Should -Invoke Get-AzResource -Times 2 -Exactly -ParameterFilter {
            $ResourceId -in @($identities.Dev.ResourceId, $identities.Test.ResourceId) -and $ApiVersion -eq '2023-01-31' -and $ExpandProperties
        }
        Should -Invoke Get-AzUserAssignedIdentity -Times 0
    }
    It 'Stops before resource lookup when the active tenant or subscription is wrong' -TestCases @(
        @{ Tenant = 'tenant-prod'; Subscription = 'subscription-dev' },
        @{ Tenant = 'tenant-dev'; Subscription = 'subscription-prod' }
    ) {
        param($Tenant, $Subscription)
        Mock Set-AzContext {}
        $activeContext.Tenant.Id = $Tenant
        $activeContext.Subscription.Id = $Subscription
        { & $prepareAgent } | Should -Throw '*Azure context does not match*'
        Should -Invoke Get-AzResource -Times 0
    }
    It 'Rejects an identity in a different subscription before configuring the worker' {
        $identities.Dev.ResourceId = $identities.Dev.ResourceId.Replace('subscription-dev', 'subscription-prod')
        { & $prepareAgent } | Should -Throw '*expected resource ID*'
        Should -Invoke Get-AzResource -Times 0 -ParameterFilter { $ResourceId }
    }
    It 'Rejects missing ARM authentication properties rather than configuring an empty worker identity' -TestCases @(
        @{ Property = 'clientId' }, @{ Property = 'principalId' }
    ) {
        param($Property)
        $identities.Dev.Properties.Remove($Property)
        { & $prepareAgent } | Should -Throw '*client ID and principal ID*'
    }
    It 'Rejects an identity not assigned to the selected VM' {
        Mock Get-AzVM { @{ Identity = @{ UserAssignedIdentities = @{} } } }
        { & $prepareAgent } | Should -Throw '*not assigned to VM*'
    }
    It 'Propagates a failed identity detail read without granting permissions' {
        Mock Get-AzResource { throw 'Synthetic identity detail access denied' } -ParameterFilter { $ResourceId }
        { & $prepareAgent } | Should -Throw '*identity detail access denied*'
    }
}

Describe 'KDBX application cleanup binding isolation' {
    BeforeAll {
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\AutomatedLab\98 Cleanup App Registrations.ps1"
        $loop = $ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.ForEachStatementAst] -and $node.Variable.VariablePath.UserPath -eq 'identity'
        }, $true) | Select-Object -First 1
        $cleanupApplications = [scriptblock]::Create($loop.Extent.Text)
        function Get-M365DscIdentity { param($Name) }
        function Remove-M365DscIdentityPermission { param($Identity, [switch]$SkipGraphApiPermissions) }
        function Remove-M365DscIdentity { param($Identity) }
    }
    BeforeEach {
        $deploymentId = 'synthetic-deployment'
        $envName = 'Dev'
        $environment = @{ Identities = @(@{ Name = 'M365DscSetupApplication'; ApplicationId = 'encrypted-app-id' }) }
        Mock Write-Host {}
        Mock Get-M365DscIdentity { @{ AppId = 'encrypted-app-id' } }
        Mock Remove-M365DscIdentityPermission {}
        Mock Remove-M365DscIdentity {}
    }
    It 'Removes the deployment-scoped application bound in encrypted metadata rather than the legacy role name' {
        & $cleanupApplications
        Should -Invoke Get-M365DscIdentity -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'M365DscSetupApplication-synthetic-deployment'
        }
        Should -Invoke Remove-M365DscIdentity -Times 1 -Exactly -ParameterFilter {
            $Identity.AppId -eq 'encrypted-app-id'
        }
    }
    It 'Refuses to remove an application whose ID differs from the encrypted binding' {
        Mock Get-M365DscIdentity { @{ AppId = 'unrelated-app-id' } }
        { & $cleanupApplications } | Should -Throw '*does not match its encrypted KDBX binding*'
        Should -Invoke Remove-M365DscIdentityPermission -Times 0
        Should -Invoke Remove-M365DscIdentity -Times 0
    }
}

Describe 'KDBX protected worker delivery cleanup' {
    BeforeAll {
        $ast = Read-ProvisioningAst "$PSScriptRoot\..\..\lab\Azure\31 Agent Setup.ps1"
        $functions = $ast.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -in 'Invoke-WorkerVmScript', 'Invoke-WorkerVmRunCommandRequest'
        }
        foreach ($function in $functions) { . ([scriptblock]::Create($function.Extent.Text)) }
        function Get-AzContext { [CmdletBinding()]param() }
        function Invoke-AzRestMethod { [CmdletBinding()]param($Path, $Method, $Payload) }
    }
    BeforeEach {
        $secretBackend = 'Kdbx'
        $vm = @{
            Name = 'synthetic-vm'; ResourceGroupName = 'synthetic-rg'; Location = 'westeurope'
            Id = '/subscriptions/subscription-dev/resourceGroups/synthetic-rg/providers/Microsoft.Compute/virtualMachines/synthetic-vm'
        }
        $context = @{ Subscription = @{ Id = 'subscription-dev' } }
        Mock Get-AzContext { $context }
        Mock Invoke-AzRestMethod {
            if ($Method -eq 'GET') {
                @{ StatusCode = 200; Content = '{"properties":{"instanceView":{"executionState":"Succeeded","exitCode":0}}}' }
            }
            else { @{ StatusCode = 200 } }
        }
        Mock Start-Sleep {}
    }
    It 'Sends credential values only as protected parameters and removes successful command resources' {
        Invoke-WorkerVmScript -VM $vm -ScriptBlock { param($PfxPassword) } -Parameters @{ PfxPassword = 'synthetic-password' }
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter {
            if ($Method -ne 'PUT') { return $false }
            $body = $Payload | ConvertFrom-Json
            $Method -eq 'PUT' -and $body.properties.protectedParameters[0].Name -eq 'PfxPassword' -and
            $body.properties.protectedParameters[0].Value -eq 'synthetic-password' -and
            $body.properties.source.script -notlike '*synthetic-password*' -and
            $body.properties.asyncExecution -and $body.properties.timeoutInSeconds -eq 1800
        }
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'DELETE' }
    }
    It 'Removes credential-bearing command resources on polling failure without hiding the failure' {
        Mock Invoke-AzRestMethod { throw 'Synthetic polling failure' } -ParameterFilter { $Method -eq 'GET' }
        { Invoke-WorkerVmScript -VM $vm -ScriptBlock {} -Parameters @{ PersonalAccessToken = 'synthetic-token' } } |
            Should -Throw '*polling failure*'
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'DELETE' }
    }
    It 'Binds create, poll and cleanup to the selected VM subscription after a tenant switch' {
        Invoke-WorkerVmScript -VM $vm -ScriptBlock {}
        $context.Subscription.Id = 'subscription-test'
        $vm.Id = $vm.Id.Replace('subscription-dev', 'subscription-test')
        Invoke-WorkerVmScript -VM $vm -ScriptBlock {}
        Should -Invoke Invoke-AzRestMethod -Times 3 -Exactly -ParameterFilter { $Path -like '/subscriptions/subscription-test/*' }
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'GET' -and $Path -like '/subscriptions/subscription-test/*api-version=2024-03-01&$expand=instanceView'
        }
    }
    It 'Rejects a VM from a different subscription before submitting protected values' {
        $context.Subscription.Id = 'subscription-test'
        { Invoke-WorkerVmScript -VM $vm -ScriptBlock {} } | Should -Throw '*does not match*'
        Should -Invoke Invoke-AzRestMethod -Times 0
    }
    It 'Reports non-success HTTP responses and still cleans up protected parameters' {
        Mock Invoke-AzRestMethod { @{ StatusCode = 403 } } -ParameterFilter { $Method -eq 'GET' }
        { Invoke-WorkerVmScript -VM $vm -ScriptBlock {} } | Should -Throw '*HTTP*403*GET*'
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'DELETE' }
    }
    It 'Preserves execution failures and cleans up protected parameters' {
        Mock Invoke-AzRestMethod {
            @{ StatusCode = 200; Content = '{"properties":{"instanceView":{"executionState":"Failed","exitCode":1,"error":"synthetic failure"}}}' }
        } -ParameterFilter { $Method -eq 'GET' }
        { Invoke-WorkerVmScript -VM $vm -ScriptBlock {} } | Should -Throw "*exit code: '1'*synthetic failure*"
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'DELETE' }
    }
}
