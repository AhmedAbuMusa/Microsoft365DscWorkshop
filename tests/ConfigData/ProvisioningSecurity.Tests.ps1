BeforeDiscovery {
    Import-Module "$PSScriptRoot\..\..\lab\Azure\WorkerSecurity.psm1" -Force
}

BeforeAll {
    & (Get-Module WorkerSecurity) {
        function script:Get-AzContext { [CmdletBinding()]param() }
        function script:Initialize-M365DscProviderFeature { [CmdletBinding()]param($SubscriptionId,$ProviderNamespace,$FeatureName) }
        function script:Get-AzComputeResourceSku { [CmdletBinding()]param($Location) }
        function script:Stop-AzVM { [CmdletBinding()]param($ResourceGroupName,$Name,[switch]$Force) }
        function script:Start-AzVM { [CmdletBinding()]param($ResourceGroupName,$Name) }
        function script:Test-AzResourceGroupDeployment { [CmdletBinding()]param($ResourceGroupName,$TemplateFile,$TemplateParameterObject) }
        function script:New-AzResourceGroupDeployment { [CmdletBinding()]param($Name,$ResourceGroupName,$TemplateFile,$TemplateParameterObject) }
        function script:Get-AzAccessToken { [CmdletBinding()]param($ResourceUrl) }
    }
}

Describe 'Worker security maintenance and validation' {
    InModuleScope WorkerSecurity {
        BeforeEach {
            $script:resourceId = '/subscriptions/sub/resourceGroups/lab/providers/Microsoft.Compute/virtualMachines/worker'
            $script:encrypted = $true
            $script:powerState = 'PowerState/running'
            $script:patches = [Collections.Generic.List[hashtable]]::new()
            $script:events = [Collections.Generic.List[string]]::new()
            $script:extensionState = 'Succeeded'
            $script:eventCount = 2
            $script:policyState = 'Compliant'
            $script:auditQueries = @('Security!*[System[band(Keywords,13510798882111488)]]')
            Mock Get-AzContext { @{ Subscription = @{ Id = 'sub' } } }
            Mock Initialize-M365DscProviderFeature { $script:events.Add('feature') }
            Mock Get-Command { @{Name='bicep'} } -ParameterFilter { $Name -eq 'bicep' }
            Mock Get-AzComputeResourceSku {
                @{ Name = 'supported'; ResourceType = 'virtualMachines'; Capabilities = @(@{Name='EncryptionAtHostSupported';Value='True'}) }
            }
            Mock Stop-AzVM { $script:events.Add('stop') }
            Mock Start-AzVM { $script:events.Add('start') }
            Mock Start-Sleep {}
            Mock Test-AzResourceGroupDeployment {}
            Mock New-AzResourceGroupDeployment {
                $script:events.Add('deploy')
                @{ ProvisioningState = 'Succeeded' }
            }
            Mock Write-Host {}
            Mock Get-AzAccessToken { @{ Token = ConvertTo-SecureString 'synthetic-token' -AsPlainText -Force } }
            Mock Invoke-RestMethod { @{ tables = @(@{ rows = @(, @($script:eventCount)) }) } }
            Mock Invoke-WorkerSecurityRequest {
                param($Path,$Method,$Body)
                if ($Method -eq 'PATCH') {
                    $script:patches.Add($Body)
                    $script:events.Add('patch')
                    $script:encrypted = $true
                    return @{}
                }
                switch -Wildcard ($Path) {
                    '*/instanceView?*' { return @{statuses=@(@{code=$script:powerState})} }
                    '*/extensions?*' {
                        return @{value=@(
                            @{properties=@{publisher='Microsoft.GuestConfiguration';type='ConfigurationforWindows';provisioningState=$script:extensionState}},
                            @{properties=@{publisher='Microsoft.Azure.Monitor';type='AzureMonitorWindowsAgent';provisioningState='Succeeded'}}
                        )}
                    }
                    '*/policyStates/latest/queryResults?*' {
                        return @{value=@(@{policyAssignmentId="$script:resourceId/providers/Microsoft.Authorization/policyAssignments/lab-guest-configuration";complianceState=$script:policyState})}
                    }
                    '*/dataCollectionRuleAssociations?*' {
                        return @{value=@(@{name='lab-security-audit';properties=@{dataCollectionRuleId='/rules/security'}})}
                    }
                    '/rules/security?*' {
                        return @{properties=@{
                            dataSources=@{windowsEventLogs=@(@{xPathQueries=$script:auditQueries;streams=@('Microsoft-Event')})}
                            destinations=@{logAnalytics=@(@{name='securityWorkspace';workspaceResourceId='/workspaces/security'})}
                            dataFlows=@(@{streams=@('Microsoft-Event');destinations=@('securityWorkspace')})
                        }}
                    }
                    '/workspaces/security?*' { return @{properties=@{customerId='workspace-guid'}} }
                    default {
                        return @{
                            location='westus2'
                            identity=@{type='SystemAssigned, UserAssigned';userAssignedIdentities=@{'/identities/keep'=@{}}}
                            properties=@{
                                hardwareProfile=@{vmSize='supported'}
                                storageProfile=@{osDisk=@{osType='Windows'}}
                                securityProfile=@{encryptionAtHost=$script:encrypted;securityType='TrustedLaunch'}
                                provisioningState='Succeeded'
                            }
                        }
                    }
                }
            }
        }

        It 'Refuses a cross-subscription resource before accessing it' {
            { Set-M365DscWorkerSecurity -VmResourceId ($script:resourceId.Replace('/sub/','/other/')) } | Should -Throw '*active Azure subscription*'
            Should -Invoke Invoke-WorkerSecurityRequest -Times 0
        }

        It 'Refuses unsupported sizes without deallocation or deployment' {
            Mock Get-AzComputeResourceSku { @{Name='supported';ResourceType='virtualMachines';Capabilities=@()} }
            { Set-M365DscWorkerSecurity -VmResourceId $script:resourceId } | Should -Throw '*does not advertise*'
            Should -Invoke Stop-AzVM -Times 0
            Should -Invoke New-AzResourceGroupDeployment -Times 0
        }

        It 'Requires explicit maintenance permission before stopping an existing VM' {
            $script:encrypted = $false
            { Set-M365DscWorkerSecurity -VmResourceId $script:resourceId } | Should -Throw '*approved maintenance window*'
            Should -Invoke Stop-AzVM -Times 0
            Should -Invoke Initialize-M365DscProviderFeature -Times 0
            $script:patches.Count | Should -Be 0
        }

        It 'Preserves identities and security settings while performing approved encryption maintenance' {
            $script:encrypted = $false
            Set-M365DscWorkerSecurity -VmResourceId $script:resourceId -AllowDeallocate
            @($script:events) | Should -Be @('feature','stop','patch','start','deploy')
            Should -Invoke Initialize-M365DscProviderFeature -Times 1 -Exactly -ParameterFilter {
                $SubscriptionId -eq 'sub' -and $ProviderNamespace -eq 'Microsoft.Compute' -and $FeatureName -eq 'EncryptionAtHost'
            }
            $script:patches[0].identity.userAssignedIdentities.Keys | Should -Contain '/identities/keep'
            $script:patches[0].properties.securityProfile.securityType | Should -Be TrustedLaunch
            $script:patches[0].properties.securityProfile.encryptionAtHost | Should -BeTrue
        }

        It 'Does not restart or patch after a failed deallocation request' {
            $script:encrypted = $false
            Mock Stop-AzVM { throw 'Deallocation denied' }
            { Set-M365DscWorkerSecurity -VmResourceId $script:resourceId -AllowDeallocate } | Should -Throw '*Deallocation denied*'
            Should -Invoke Start-AzVM -Times 0
            $script:patches.Count | Should -Be 0
        }

        It 'Stops before downtime or VM updates when feature registration fails' {
            $script:encrypted = $false
            Mock Initialize-M365DscProviderFeature { throw 'EncryptionAtHost registration is Pending' }
            { Set-M365DscWorkerSecurity -VmResourceId $script:resourceId -AllowDeallocate } |
                Should -Throw '*EncryptionAtHost registration is Pending*'
            Should -Invoke Stop-AzVM -Times 0
            Should -Invoke Start-AzVM -Times 0
            Should -Invoke New-AzResourceGroupDeployment -Times 0
            $script:patches.Count | Should -Be 0
        }

        It 'Does not change feature registrations when encryption is already enabled' {
            Set-M365DscWorkerSecurity -VmResourceId $script:resourceId
            Should -Invoke Initialize-M365DscProviderFeature -Times 0
            @($script:events) | Should -Be @('patch','deploy')
        }

        It 'Rejects invalid templates before interrupting a running VM' {
            $script:encrypted = $false
            Mock Test-AzResourceGroupDeployment { @{Message='Invalid policy assignment'} }
            { Set-M365DscWorkerSecurity -VmResourceId $script:resourceId -AllowDeallocate } | Should -Throw '*template validation failed*'
            Should -Invoke Stop-AzVM -Times 0
            $script:patches.Count | Should -Be 0
        }

        It 'Restarts an originally running VM when its security update fails' {
            $script:encrypted = $false
            Mock Invoke-WorkerSecurityRequest { throw 'Synthetic update failure' } -ParameterFilter { $Method -eq 'PATCH' }
            { Set-M365DscWorkerSecurity -VmResourceId $script:resourceId -AllowDeallocate } | Should -Throw '*Synthetic update failure*'
            Should -Invoke Start-AzVM -Times 1 -Exactly
            Should -Invoke New-AzResourceGroupDeployment -Times 0
        }

        It 'Does not start a previously deallocated VM implicitly' {
            $script:powerState = 'PowerState/deallocated'
            $script:encrypted = $false
            { Set-M365DscWorkerSecurity -VmResourceId $script:resourceId } | Should -Throw '*Start the VM*'
            Should -Invoke Start-AzVM -Times 0
            Should -Invoke New-AzResourceGroupDeployment -Times 0
        }

        It 'Supports a no-change preview even with maintenance permission' {
            $script:encrypted = $false
            Set-M365DscWorkerSecurity -VmResourceId $script:resourceId -AllowDeallocate -WhatIf
            Should -Invoke Initialize-M365DscProviderFeature -Times 0
            Should -Invoke Stop-AzVM -Times 0
            $script:patches.Count | Should -Be 0
            Should -Invoke New-AzResourceGroupDeployment -Times 0
        }

        It 'Returns timestamped evidence only after extensions, policy, DCR and ingestion pass' {
            $evidence = Test-M365DscWorkerSecurity -VmResourceId $script:resourceId
            $evidence.SecurityEventsLastHour | Should -Be 2
            $evidence.GuestConfigurationPolicy | Should -Be Compliant
            $evidence.ValidatedAtUtc | Should -Not -BeNullOrEmpty
            Should -Invoke Initialize-M365DscProviderFeature -Times 0
        }

        It 'Does not mistake extension existence for healthy provisioning' {
            $script:extensionState = 'Failed'
            { Test-M365DscWorkerSecurity -VmResourceId $script:resourceId } | Should -Throw '*has not reached Succeeded*'
            Should -Invoke Invoke-RestMethod -Times 0
        }

        It 'Does not report compliance before policy evaluation passes' {
            $script:policyState = 'NonCompliant'
            { Test-M365DscWorkerSecurity -VmResourceId $script:resourceId } | Should -Throw '*not yet confirmed*'
        }

        It 'Rejects logging rules that omit the required security audit selection' {
            $script:auditQueries = @('System!*')
            { Test-M365DscWorkerSecurity -VmResourceId $script:resourceId } | Should -Throw '*both Audit Success and Audit Failure*'
        }

        It 'Does not mistake a configured DCR for confirmed log ingestion' {
            $script:eventCount = 0
            { Test-M365DscWorkerSecurity -VmResourceId $script:resourceId } | Should -Throw '*No recent security-event ingestion*'
        }
    }
}

Describe 'Certificate credential lifecycle safeguards' {
    BeforeAll {
        . "$PSScriptRoot\..\..\lab\Azure\CertificateLifecycle.ps1"
        function Get-MgApplication { [CmdletBinding()]param($ApplicationId,$Property) }
        function Update-MgApplication { [CmdletBinding()]param($ApplicationId,$BodyParameter) }
        function Test-M365DscSecret { param($Name) }
        function Get-M365DscStoredCertificate { param($EnvironmentName,$IdentityName,$RecordPrefix,[switch]$AllowExpired) }
        function Set-M365DscSecret { param($Name,$Value,$Attachment) }
        function Remove-M365DscPendingCertificate { param($EnvironmentName,$IdentityName) }
        function New-M365DscIdentity { param($Name,[switch]$GenereateCertificate,[switch]$PassThru) }
        function ConvertTo-M365DscSecureString {
            param([string]$Value)
            $secure = [securestring]::new()
            foreach ($character in $Value.ToCharArray()) { $secure.AppendChar($character) }
            $secure.MakeReadOnly()
            return $secure
        }
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=SyntheticRotation', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $certificate = $request.CreateSelfSigned([DateTimeOffset]::Now.AddMinutes(-1), [DateTimeOffset]::Now.AddDays(365).AddMinutes(-1))
    }
    AfterAll { $certificate.Dispose(); $rsa.Dispose() }
    BeforeEach {
        $events = [Collections.Generic.List[string]]::new()
        $arguments = @{ EnvironmentName='Dev';IdentityName='Automation';ApplicationName='synthetic';ApplicationId='app';TenantId='tenant' }
        Mock Write-Warning {}
        Mock Get-MgApplication {
            @{KeyCredentials=@(@{KeyId='preserve-old';Key=[byte[]]@(1,2);Type='AsymmetricX509Cert';Usage='Verify'})}
        }
        Mock Update-MgApplication {}
        Mock Test-M365DscSecret { $Name -like 'Certificate/*' -or $Name -like 'PendingCertificate/*' }
        Mock Get-M365DscStoredCertificate {
            $password = ConvertTo-SecureString 'synthetic-only' -AsPlainText -Force
            if ($RecordPrefix -eq 'PendingCertificate') {
                return @{Thumbprint='new';NotBefore=[DateTime]::Now.AddDays(-1);NotAfter=[DateTime]::Now.AddDays(364);Pfx=[byte[]]@(1,2);Password=$password}
            }
            @{Thumbprint='old';NotBefore=[DateTime]::Now.AddDays(-100);NotAfter=[DateTime]::Now.AddDays(600);Pfx=[byte[]]@(1,2);Password=$password}
        }
        Mock Set-M365DscSecret { $events.Add("save:$Name") }
        Mock Remove-M365DscPendingCertificate { $events.Add('clear-pending') }
        Mock New-M365DscIdentity { throw 'An existing staged candidate should be reused.' }
        Mock Test-M365DscCertificateAuthentication { $events.Add('authenticate') }
    }

    It 'Preserves existing Entra certificates when adding a compliant replacement' {
        Add-M365DscApplicationCertificate -ApplicationObjectId object-id -Certificate $certificate
        Should -Invoke Update-MgApplication -Times 1 -Exactly -ParameterFilter {
            $ApplicationId -eq 'object-id' -and $BodyParameter.keyCredentials.Count -eq 2 -and
            $BodyParameter.keyCredentials[0].keyId -eq 'preserve-old' -and
            ($BodyParameter.keyCredentials[1].endDateTime - $BodyParameter.keyCredentials[1].startDateTime).TotalDays -le 380
        }
    }

    It 'Refuses to overwrite a collection when Graph does not return the existing public key' {
        Mock Get-MgApplication { @{KeyCredentials=@(@{KeyId='unavailable'})} }
        { Add-M365DscApplicationCertificate -ApplicationObjectId object-id -Certificate $certificate } | Should -Throw '*Cannot preserve existing certificate*'
        Should -Invoke Update-MgApplication -Times 0
    }

    It 'Requires planned rotation for certificates with validity above 380 days' {
        { Set-M365DscRegistrationCertificate @arguments } | Should -Throw '*validity period above 380 days*'
        Should -Invoke Set-M365DscSecret -Times 0
    }

    It 'Accepts exactly 380 days but rejects 381 days when adding a replacement' {
        foreach ($days in 380,381) {
            $start = [DateTimeOffset]::Now.AddMinutes(-1)
            $boundary = $request.CreateSelfSigned($start, $start.AddDays($days))
            try {
                if ($days -eq 380) { Add-M365DscApplicationCertificate -ApplicationObjectId boundary-id -Certificate $boundary }
                else {
                    { Add-M365DscApplicationCertificate -ApplicationObjectId boundary-id -Certificate $boundary } | Should -Throw '*no greater than 380 days*'
                }
            }
            finally { $boundary.Dispose() }
        }
        Should -Invoke Update-MgApplication -Times 1 -Exactly
    }

    It 'Archives the old PFX and validates the staged replacement before promoting it' {
        $stored = Set-M365DscRegistrationCertificate @arguments -RotateCredentials
        try {
            @($events) | Should -Be @('save:CertificateHistory/Dev/Automation/old','authenticate','save:Certificate/Dev/Automation','clear-pending')
            $stored.Thumbprint | Should -Be new
            Should -Invoke New-M365DscIdentity -Times 0
        }

        Describe 'Certificate application-only token validation' {
            BeforeAll {
                . "$PSScriptRoot\..\..\lab\Azure\CertificateLifecycle.ps1"
            }
            It 'Signs a short-lived client assertion with the staged private key without returning a token' {
                $rsa = [Security.Cryptography.RSA]::Create(2048)
                $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
                    'CN=SyntheticTokenValidation', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
                    [Security.Cryptography.RSASignaturePadding]::Pkcs1)
                $start = [DateTimeOffset]::Now.AddMinutes(-1)
                $cert = $request.CreateSelfSigned($start,$start.AddDays(365))
                $password = ConvertTo-SecureString 'synthetic-only-pfx' -AsPlainText -Force
                $stored = @{ Pfx = $cert.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx,$password); Password = $password }
                Mock Invoke-RestMethod {
                    param($Uri,$Body)
                    $parts = $Body.client_assertion.Split('.')
                    $parts.Count | Should -Be 3
                    $decode = {
                        param([string]$Text)
                        $base64 = $Text.Replace('-','+').Replace('_','/')
                        [Convert]::FromBase64String($base64.PadRight([int]([Math]::Ceiling($base64.Length / 4.0) * 4),'='))
                    }
                    $claims = [Text.Encoding]::UTF8.GetString((& $decode $parts[1])) | ConvertFrom-Json
                    $claims.aud | Should -Be $Uri
                    $claims.iss | Should -Be synthetic-app
                    $claims.sub | Should -Be synthetic-app
                    ($claims.exp - $claims.nbf) | Should -BeLessOrEqual 360
                    $rsa.VerifyData([Text.Encoding]::UTF8.GetBytes("$($parts[0]).$($parts[1])"), (& $decode $parts[2]),
                        [Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1) | Should -BeTrue
                    @{access_token='synthetic-only-not-returned'}
                }
                try {
                    Test-M365DscCertificateAuthentication -TenantId synthetic-tenant -ApplicationId synthetic-app -StoredCertificate $stored | Should -BeNullOrEmpty
                    Should -Invoke Invoke-RestMethod -Times 1 -Exactly
                }
                finally {
                    $password.Dispose()
                    [Array]::Clear($stored.Pfx,0,$stored.Pfx.Length)
                    $cert.Dispose()
                    $rsa.Dispose()
                }
            }
        }
        finally { $stored.Password.Dispose() }
    }

    It 'Does not promote or discard the staged certificate on authentication failure' {
        Mock Test-M365DscCertificateAuthentication { throw 'Replacement authentication failed' }
        { Set-M365DscRegistrationCertificate @arguments -RotateCredentials } | Should -Throw '*authentication failed*'
        Should -Invoke Set-M365DscSecret -Times 0 -ParameterFilter { $Name -eq 'Certificate/Dev/Automation' }
        Should -Invoke Remove-M365DscPendingCertificate -Times 0
    }

    It 'Does not authenticate or promote a noncompliant staged certificate' {
        Mock Get-M365DscStoredCertificate {
            @{Thumbprint='old';NotBefore=[DateTime]::Now.AddDays(-1);NotAfter=[DateTime]::Now.AddDays(700);Pfx=[byte[]]@(1);Password=(ConvertTo-SecureString 'synthetic' -AsPlainText -Force)}
        }
        { Set-M365DscRegistrationCertificate @arguments -RotateCredentials } | Should -Throw '*Pending certificate*380-day*'
        Should -Invoke Test-M365DscCertificateAuthentication -Times 0
    }
}
