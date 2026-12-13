BeforeAll {
    $script:scenarioPath = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) `
        'lab\Azure\46 Create Delta Report Reference Scenario.ps1'
    $script:previousLocalAppData = $env:LOCALAPPDATA

    function Connect-MgGraph { param($TenantId, $Scopes, [switch]$UseDeviceCode, $ContextScope, [switch]$NoWelcome) }
    function Disconnect-MgGraph {}
    function Get-MgContext {}
    function Invoke-MgGraphRequest { param($Method, $Uri, $Body, $ContentType) }
    function ConvertFrom-Yaml { param([Parameter(ValueFromPipeline)]$Yaml) }
}

AfterAll {
    $env:LOCALAPPDATA = $script:previousLocalAppData
}

Describe 'Delta report reference scenario' {
    BeforeEach {
        $env:LOCALAPPDATA = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $tenantId = '11111111-1111-1111-1111-111111111111'
        $groupId = '22222222-2222-2222-2222-222222222222'
        $applicationId = '33333333-3333-3333-3333-333333333333'
        $clientId = '44444444-4444-4444-4444-444444444444'
        $servicePrincipalId = '55555555-5555-5555-5555-555555555555'
        $policyId = '66666666-6666-6666-6666-666666666666'
        $state = @{
            connected = $false
            currentTenantId = $null
            connectedTenants = [Collections.Generic.List[string]]::new()
            requests = [Collections.Generic.List[object]]::new()
            policyBody = $null
        }

        Mock Import-Module {}
        Mock Write-Host {}
        Mock Read-Host { 'CREATE' }
        Mock Connect-MgGraph {
            $state.connected = $true
            $state.currentTenantId = $TenantId
            $state.connectedTenants.Add($TenantId)
        }
        Mock Disconnect-MgGraph { $state.connected = $false }
        Mock Get-MgContext {
            if ($state.connected) {
                @{ TenantId = $state.currentTenantId; AuthType = 'Delegated'; Account = 'lab-admin' }
            }
        }
        Mock Invoke-MgGraphRequest {
            if ($Method -eq 'POST') {
                $data = $Body | ConvertFrom-Json -AsHashtable
                $state.requests.Add(@{ Uri = $Uri; Body = $data })
                switch -Regex ($Uri) {
                    '/groups$' { return @{ id = $groupId } }
                    '/applications$' { return @{ id = $applicationId; appId = $clientId } }
                    '/servicePrincipals$' { return @{ id = $servicePrincipalId; appId = $clientId } }
                    '/policies$' {
                        $state.policyBody = $data
                        return @{ id = $policyId }
                    }
                    default { throw 'Unexpected POST' }
                }
            }
            if ($Uri -match '/policies/[0-9a-f-]+$') { return $state.policyBody }
            return @{ value = @() }
        }
    }

    It 'creates a report-only policy with the actual group and application references in <Environment>' -ForEach @(
        @{ Environment = 'Dev'; ClientType = 'all' }
        @{ Environment = 'Test'; ClientType = 'browser' }
        @{ Environment = 'Prod'; ClientType = 'mobileAppsAndDesktopClients' }
    ) {
        & $script:scenarioPath -EnvironmentName $Environment -TenantId $tenantId -Confirm:$false

        $state.requests.Count | Should -Be 4
        $group = $state.requests[0].Body
        $group.securityEnabled | Should -BeTrue
        $group.mailEnabled | Should -BeFalse
        $group.ContainsKey('members@odata.bind') | Should -BeFalse
        $application = $state.requests[1].Body
        $application.ContainsKey('passwordCredentials') | Should -BeFalse
        $application.ContainsKey('requiredResourceAccess') | Should -BeFalse
        $state.requests[2].Body.appId | Should -Be $clientId
        $policy = $state.requests[3].Body
        $policy.state | Should -Be 'enabledForReportingButNotEnforced'
        @($policy.conditions.users.includeGroups) | Should -Be @($groupId)
        @($policy.conditions.applications.includeApplications) | Should -Be @($clientId)
        @($policy.conditions.clientAppTypes) | Should -Be @($ClientType)
        $journal = Get-ChildItem -Path $env:LOCALAPPDATA -Filter '*.json' -Recurse | Get-Content -Raw | ConvertFrom-Json
        $journal.Objects.ConditionalAccessPolicy | Should -Be $policyId
        $journal.Pending | Should -BeNullOrEmpty
    }

    It 'does not connect or create objects during WhatIf' {
        & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -WhatIf
        Should -Invoke Connect-MgGraph -Times 0
        Should -Invoke Invoke-MgGraphRequest -Times 0
    }

    It 'displays Graph device-code instructions rather than suppressing them' {
        Mock Connect-MgGraph {
            $state.connected = $true
            $state.currentTenantId = $TenantId
            'Device-code sign-in instructions'
        }
        Mock Out-Host {}

        & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -Confirm:$false

        Should -Invoke Out-Host -Times 1 -Exactly `
            -ParameterFilter { $InputObject -eq 'Device-code sign-in instructions' }
    }

    It 'prompts for omitted environment and tenant without an invalid-input retry' {
        $answers = [Collections.Generic.Queue[string]]::new()
        $answers.Enqueue('Dev')
        $answers.Enqueue($tenantId)
        $answers.Enqueue('CREATE')
        Mock Read-Host { $answers.Dequeue() }

        & $script:scenarioPath -Confirm:$false

        Should -Invoke Read-Host -Times 3 -Exactly
        $state.requests.Count | Should -Be 4
    }

    It 'stops before creating objects when the authenticated tenant differs' {
        Mock Get-MgContext {
            if ($state.connected) {
                @{ TenantId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'; AuthType = 'Delegated' }
            }
        }
        { & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -Confirm:$false } |
            Should -Throw '*not delegated to the requested tenant*'
        Should -Invoke Invoke-MgGraphRequest -Times 0
    }

    It 'stops before creating objects when a same-named object exists' {
        Mock Invoke-MgGraphRequest {
            return @{ value = @(@{ displayName = 'M365DSC-DeltaReferenceValidation' }) }
        }
        { & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -Confirm:$false } |
            Should -Throw '*already exists*'
        Should -Invoke Invoke-MgGraphRequest -Times 0 -ParameterFilter { $Method -eq 'POST' }
    }

    It 'records an uncertain partial operation and does not retry it' {
        Mock Invoke-MgGraphRequest { throw 'Simulated application creation failure' } `
            -ParameterFilter { $Method -eq 'POST' -and $Uri -match '/applications$' }
        { & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -Confirm:$false } |
            Should -Throw '*Simulated application creation failure*'
        $journal = Get-ChildItem -Path $env:LOCALAPPDATA -Filter '*.json' -Recurse | Get-Content -Raw | ConvertFrom-Json
        $journal.Objects.Group | Should -Be $groupId
        $journal.Pending | Should -Be 'Application'
        Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly `
            -ParameterFilter { $Method -eq 'POST' -and $Uri -match '/applications$' }
    }

    It 'retries a rejected policy request when the service principal has not propagated' -ForEach @(
        @{ GraphError = 'AppPrincipalObjectNotFound' }
        @{ GraphError = 'ServicePrincipalNotFound' }
    ) {
        $state.policyAttempts = 0
        Mock Start-Sleep {}
        Mock Invoke-MgGraphRequest {
            $state.policyAttempts++
            if ($state.policyAttempts -eq 1) { throw $GraphError }
            $state.policyBody = $Body | ConvertFrom-Json -AsHashtable
            @{ id = $policyId }
        } -ParameterFilter { $Method -eq 'POST' -and $Uri -match '/policies$' }

        & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -Confirm:$false

        $state.policyAttempts | Should -Be 2
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 10 }
    }

    It 'does not retry unrelated policy failures' {
        Mock Start-Sleep {}
        Mock Invoke-MgGraphRequest { throw 'Synthetic policy validation error' } `
            -ParameterFilter { $Method -eq 'POST' -and $Uri -match '/policies$' }
        { & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -Confirm:$false } |
            Should -Throw '*Synthetic policy validation error*'
        Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly `
            -ParameterFilter { $Method -eq 'POST' -and $Uri -match '/policies$' }
        Should -Invoke Start-Sleep -Times 0
    }

    It 'stops before creating a policy if the service principal references a different application' {
        Mock Invoke-MgGraphRequest {
            @{ id = $servicePrincipalId; appId = '77777777-7777-7777-7777-777777777777' }
        } -ParameterFilter { $Method -eq 'POST' -and $Uri -match '/servicePrincipals$' }
        { & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -Confirm:$false } |
            Should -Throw '*service principal does not match*'
        Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly `
            -ParameterFilter { $Method -eq 'POST' -and $Uri -match '/policies$' }
    }

    It 'reports failure if the created policy is not report-only' {
        Mock Invoke-MgGraphRequest {
            $state.policyBody.state = 'enabled'
            $state.policyBody
        } -ParameterFilter { $Method -eq 'GET' -and $Uri -match '/policies/[0-9a-f-]+$' }
        { & $script:scenarioPath -EnvironmentName Dev -TenantId $tenantId -Confirm:$false } |
            Should -Throw '*did not match the requested scenario*'
    }

    Context 'all configured tenants' {
        BeforeEach {
            $domains = @{
                Environments = @{
                    Dev = @{ AzTenantName = 'dev.example.test' }
                    Test = @{ AzTenantName = 'test.example.test' }
                    Prod = @{ AzTenantName = 'prod.example.test' }
                }
            }
            $tenantIds = @{
                'dev.example.test' = '11111111-1111-1111-1111-111111111111'
                'test.example.test' = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
                'prod.example.test' = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
            }
            Mock ConvertFrom-Yaml { $domains }
            Mock Invoke-RestMethod {
                $domain = ([uri]$Uri).AbsolutePath.Split('/')[1]
                @{ issuer = "https://login.microsoftonline.com/$($tenantIds[$domain])/v2.0" }
            }
        }

        It 'resolves all domains and processes the correct tenant for each environment' {
            & $script:scenarioPath -AllConfiguredTenants -Confirm:$false

            $state.connectedTenants | Should -Be @($tenantIds['dev.example.test'], $tenantIds['test.example.test'], $tenantIds['prod.example.test'])
            $state.requests.Count | Should -Be 12
            @($state.requests | Where-Object { $_.Uri -match '/policies$' } | ForEach-Object { $_.Body.conditions.clientAppTypes[0] }) |
                Should -Be @('all', 'browser', 'mobileAppsAndDesktopClients')
            Should -Invoke Invoke-RestMethod -Times 3 -Exactly
        }

        It 'skips an environment with a complete journal and processes the others' {
            $journalDirectory = Join-Path $env:LOCALAPPDATA 'Microsoft365DSC\DeltaReferenceScenario'
            New-Item -ItemType Directory -Path $journalDirectory -Force | Out-Null
            @{
                TenantId = $tenantIds['dev.example.test']
                Objects = @{
                    Group = $groupId
                    Application = $applicationId
                    ServicePrincipal = $servicePrincipalId
                    ConditionalAccessPolicy = $policyId
                }
            } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $journalDirectory 'scenario-Dev-complete.json')

            & $script:scenarioPath -AllConfiguredTenants -Confirm:$false

            $state.connectedTenants | Should -Be @($tenantIds['test.example.test'], $tenantIds['prod.example.test'])
            $state.requests.Count | Should -Be 8
        }

        It 'previews all tenants without connecting to Graph or creating objects' {
            & $script:scenarioPath -AllConfiguredTenants -WhatIf
            Should -Invoke Invoke-RestMethod -Times 3 -Exactly
            Should -Invoke Connect-MgGraph -Times 0
            Should -Invoke Invoke-MgGraphRequest -Times 0
        }

        It 'rejects duplicate tenant IDs before creating objects' {
            $tenantIds['test.example.test'] = $tenantIds['dev.example.test']
            { & $script:scenarioPath -AllConfiguredTenants -Confirm:$false } |
                Should -Throw '*same tenant*'
            Should -Invoke Connect-MgGraph -Times 0
        }

        It 'rejects invalid metadata before creating objects' {
            Mock Invoke-RestMethod { @{ issuer = 'https://other.example.test/invalid/v2.0' } }
            { & $script:scenarioPath -AllConfiguredTenants -Confirm:$false } |
                Should -Throw '*invalid tenant issuer*'
            Should -Invoke Connect-MgGraph -Times 0
        }

        It 'does not continue to later tenants after a creation failure' {
            Mock Invoke-MgGraphRequest { throw 'Simulated failure' } `
                -ParameterFilter { $Method -eq 'POST' -and $Uri -match '/applications$' }
            { & $script:scenarioPath -AllConfiguredTenants -Confirm:$false } |
                Should -Throw '*Simulated failure*'
            $state.connectedTenants | Should -Be @($tenantIds['dev.example.test'])
        }
    }
}
