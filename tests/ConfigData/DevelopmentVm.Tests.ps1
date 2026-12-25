BeforeAll {
    $root = (Resolve-Path "$PSScriptRoot\..\..").Path
    $env:PSModulePath = "$(Join-Path $root 'output\RequiredModules')$([IO.Path]::PathSeparator)$env:PSModulePath"
    $versions = Import-PowerShellDataFile "$root\RequiredModules.psd1"
    foreach ($module in 'powershell-yaml','Az.Accounts','Az.Resources','Az.Compute')
    {
        Import-Module $module -RequiredVersion $versions[$module] -ErrorAction Stop
    }
    . "$root\lab\Azure\DevelopmentVm.ps1"
    $realKeygen = (Get-Command Invoke-M365DscDevelopmentKeygen).ScriptBlock
    $configurationRoot = Join-Path $TestDrive 'configuration'
    $null = New-Item -ItemType Directory -Path "$configurationRoot\source\Global" -Force
    $tags = @{
        Project = 'Workshop'; Environment = 'Zulu'; ManagedBy = 'M365DscWorkshop'
        Purpose = 'DevelopmentWorkstation'; DeploymentId = 'test-deployment'
    }
    $publicKey = 'ssh-ed25519 ' + [Convert]::ToBase64String(
        [byte[]](@(0,0,0,11) + [Text.Encoding]::ASCII.GetBytes('ssh-ed25519') + @(0,0,0,32) + @(1..32)))
    function Expand-TestDevelopmentSshCommand {
        param([string]$Command)
        $encoded = [regex]::Match($Command, "FromBase64String\('([^']+)'\)").Groups[1].Value
        $stream = [IO.MemoryStream]::new([Convert]::FromBase64String($encoded))
        $gzip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Decompress)
        $reader = [IO.StreamReader]::new($gzip, [Text.Encoding]::UTF8)
        try { $reader.ReadToEnd() }
        finally { $reader.Dispose(); $gzip.Dispose(); $stream.Dispose() }
    }
}

Describe 'Private development configuration and input' {
    BeforeEach {
        @'
Environments:
  Zulu:
    AzTenantName: first.onmicrosoft.com
  Alpha:
    AzTenantName: second.onmicrosoft.com
'@ | Set-Content "$configurationRoot\source\Global\Azure.yml"
        @'
ProjectName: Workshop
BuildAgents:
  AzureLocation: West US 2
'@ | Set-Content "$configurationRoot\source\Global\ProjectSettings.yml"
    }

    It 'Uses the literal first YAML tenant rather than alphabetic or hashtable enumeration order' {
        $config = Get-M365DscDevelopmentConfiguration -Root $configurationRoot
        $config.Environment | Should -Be Zulu
        $config.TenantName | Should -Be first.onmicrosoft.com
        $config.Group | Should -Not -Be 'Workshop-Zulu-rg'
        $config.Group | Should -Not -Be $config.DiskGroup
    }

    It 'Honors documented operator overrides without modifying either public configuration file' {
        @'
ProjectName: Workshop
DevelopmentVm:
  Location: eastus2
  VmSize: Standard_D8s_v5
  VnetAddressPrefix: 10.251.0.0/16
  VpnClientAddressPrefix: 172.30.0.0/24
'@ | Set-Content "$configurationRoot\source\Global\ProjectSettings.yml"
        $before = Get-FileHash "$configurationRoot\source\Global\Azure.yml"
        $config = Get-M365DscDevelopmentConfiguration -Root $configurationRoot
        $config.Location | Should -Be eastus2
        $config.VmSize | Should -Be Standard_D8s_v5
        $config.PrivateIp | Should -Be '10.251.0.4'
        (Get-FileHash "$configurationRoot\source\Global\Azure.yml").Hash | Should -Be $before.Hash
    }

    It 'Rejects unsafe or overlapping network settings: <Vnet> and <Vpn>' -ForEach @(
        @{ Vnet = '10.40.0.0/16'; Vpn = '172.29.240.0/24' }
        @{ Vnet = '10.250.0.0/16'; Vpn = '10.40.1.0/24' }
        @{ Vnet = '10.250.0.0/16'; Vpn = '10.250.2.0/24' }
        @{ Vnet = '8.8.0.0/16'; Vpn = '172.29.240.0/24' }
        @{ Vnet = '10.250.1.0/16'; Vpn = '172.29.240.0/24' }
        @{ Vnet = '10.250.0.0/16'; Vpn = '172.29.240.1/24' }
        @{ Vnet = '10.999.0.0/16'; Vpn = '172.29.240.0/24' }
        @{ Vnet = '10.250/16'; Vpn = '172.29.240.0/24' }
        @{ Vnet = '10.250.0.0/16'; Vpn = '172.029.240.0/24' }
    ) {
        "ProjectName: Workshop`nDevelopmentVm:`n  Location: westus2`n  VnetAddressPrefix: $Vnet`n  VpnClientAddressPrefix: $Vpn" |
            Set-Content "$configurationRoot\source\Global\ProjectSettings.yml"
        { Get-M365DscDevelopmentConfiguration -Root $configurationRoot } | Should -Throw
    }

}

Describe 'Development lifecycle script orchestration' {
        BeforeAll {
            $runnerRoot = Join-Path $TestDrive 'runner'
            $null = New-Item -ItemType Directory -Path "$runnerRoot\lab\Azure", "$runnerRoot\lab\templates", "$runnerRoot\source\Global" -Force
            Copy-Item "$root\lab\Azure\32 Manage Development VM.ps1", "$root\lab\Azure\DevelopmentVm.ps1" -Destination "$runnerRoot\lab\Azure"
            Copy-Item "$root\lab\templates\Configure Development Ssh.ps1" -Destination "$runnerRoot\lab\templates"
            Copy-Item "$root\lab\InteractiveInput.ps1" -Destination "$runnerRoot\lab"
            Copy-Item "$root\RequiredModules.psd1" -Destination $runnerRoot
            @'
Environments:
  Zulu:
    AzTenantName: first.onmicrosoft.com
  Alpha:
    AzTenantName: second.onmicrosoft.com
'@ | Set-Content "$runnerRoot\source\Global\Azure.yml"
            "ProjectName: Workshop`nDevelopmentVm:`n  Location: westus2" | Set-Content "$runnerRoot\source\Global\ProjectSettings.yml"
            $runner = "$runnerRoot\lab\Azure\32 Manage Development VM.ps1"
            function Open-M365DscSecretStore { [CmdletBinding()]param([switch]$ExistingOnly); throw 'Unmocked secret store' }
            function Get-M365DscDeploymentId { throw 'Unmocked deployment identity' }
            function Test-M365DscSecret { param([string]$Name); throw 'Unmocked secret lookup' }
            function Get-M365DscSecret { param([string]$Name); throw 'Unmocked secret read' }
            function Set-M365DscSecretJson { param([string]$Name, [object]$Value); throw 'Unmocked secret write' }
            function Connect-M365DscEnvironmentContext { param([string]$TenantName, [string]$SubscriptionId); throw 'Unmocked sign-in' }
            function Initialize-M365DscResourceProvider { [CmdletBinding()]param([string]$SubscriptionId, [string[]]$ProviderNamespace); throw 'Unmocked provider registration' }
            function Invoke-M365DscResourceGroupDeployment { param([hashtable]$DeploymentParameters, [string]$SubscriptionId, [switch]$ShowProgress); throw 'Unmocked Azure deployment' }
        }

        BeforeEach {
            $state = @{
                DevExists = $false
                RecoveryExists = $true
                Parameters = $null
                CommittedTarget = $null
                PowerState = 'PowerState/deallocated'
            }
            $context = @{
                Tenant = @{ Id = '11111111-1111-1111-1111-111111111111' }
                Subscription = @{ Id = '22222222-2222-2222-2222-222222222222' }
                Environment = @{ Name = 'AzureCloud' }
            }
            $savedTags = $tags.Clone(); $savedTags.RecoveryDisk = 'true'
            $savedDisk = @{
                Name = 'saved-os'; Id = '/subscriptions/test/resourceGroups/Workshop-development-disks-rg/providers/Microsoft.Compute/disks/saved-os'
                ResourceGroupName = 'Workshop-development-disks-rg'; Tags = $savedTags; Location = 'westus2'
                OsType = 'Windows'; HyperVGeneration = 'V2'; ProvisioningState = 'Succeeded'
            }
            $machine = @{
                Name = 'workshop-development-vm'; Id = '/test/development-vm'; Tags = $tags
                NetworkProfile = @{ NetworkInterfaces = @(@{ Id = '/test/development-nic' }) }
                StorageProfile = @{ OsDisk = @{ ManagedDisk = @{ Id = '/test/osdisk' } }; DataDisks = @() }
            }
            Mock Write-Host {}
            Mock Write-Warning {}
            Mock Import-Module {}
            Mock Get-Command { @{ Source = 'mock-bicep' } } -ParameterFilter { $Name -eq 'bicep' }
            Mock Open-M365DscSecretStore {}
            Mock Get-M365DscDeploymentId { 'test-deployment' }
            Mock Test-M365DscSecret { $Name -like 'Environment/*' -or $Name -like '*/AdminPassword' }
            Mock Get-M365DscSecret {
                $value = if ($Name -like '*/AdminPassword') { 'Fake-test-password-aA1!' }
                else {
                    @{ AzTenantName = 'first.onmicrosoft.com'; AzTenantId = $context.Tenant.Id; AzSubscriptionId = $context.Subscription.Id } |
                        ConvertTo-Json -Compress
                }
                ConvertTo-SecureString $value -AsPlainText -Force
            }
            Mock Set-M365DscSecretJson { $state.CommittedTarget = $Value }
            Mock Connect-M365DscEnvironmentContext { $context }
            Mock Initialize-M365DscResourceProvider {}
            Mock Get-AzResourceGroup {
                if ($state.DevExists) { @{ Name = 'Workshop-development-rg'; ResourceGroupName = 'Workshop-development-rg'; Tags = $tags } }
                if ($state.RecoveryExists) { @{ Name = 'Workshop-development-disks-rg'; ResourceGroupName = 'Workshop-development-disks-rg'; Tags = $tags } }
            }
            Mock New-AzResourceGroup { $state.DevExists = $true }
            Mock Get-AzVM {
                if ($Status) { return @{ Statuses = @(@{ Code = $state.PowerState }) } }
                if ($Name) { return $machine }
            }
            Mock Get-AzResource {
                if ($ResourceId) {
                    return @{ Properties = @{ ipConfigurations = @(@{ properties = @{ privateIPAddress = '10.251.0.9' } }) } }
                }
                if ($ResourceGroupName -eq 'Workshop-development-rg') {
                    @{ Name = $machine.Name; ResourceId = $machine.Id; ResourceType = 'Microsoft.Compute/virtualMachines'; Tags = $tags }
                }
            }
            Mock Get-AzLocation { @{ Location = 'westus2'; DisplayName = 'West US 2' } }
            Mock Get-AzDisk { $savedDisk }
            Mock Invoke-M365DscResourceGroupDeployment {
                $state.Parameters = $DeploymentParameters
                @{ ProvisioningState = 'Succeeded' }
            }
            Mock Update-AzDisk {}
            Mock Start-AzVM { $state.PowerState = 'PowerState/running' }
            Mock Stop-AzVM { $state.PowerState = 'PowerState/deallocated' }
            Mock Remove-AzResourceGroup { $state.DevExists = $false }
            Mock Remove-AzDisk {}
            Mock Read-Host { 'PROVISION' }
        }

        It 'Provisions only the first environment with an independent password and shows the live NIC address' {
            & $runner -Action Provision -SshPublicKey $publicKey
            $state.Parameters.ResourceGroupName | Should -Be 'Workshop-development-rg'
            $state.Parameters.TemplateParameterObject.sourceDiskId | Should -Be ''
            $state.Parameters.TemplateParameterObject.tenantId | Should -Be $context.Tenant.Id
            $state.CommittedTarget.Environment | Should -Be Zulu
            Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 1 -ParameterFilter { $ShowProgress }
            Should -Invoke Get-M365DscSecret -Times 1 -ParameterFilter { $Name -eq 'DevelopmentVm/Workshop/AdminPassword' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { $Object -like '*ssh developer@10.251.0.9*' }
            Should -Invoke Update-AzDisk -Times 1 -ParameterFilter {
                $ResourceGroupName -eq 'Workshop-development-rg' -and
                $DiskUpdate.NetworkAccessPolicy -eq 'DenyAll' -and $DiskUpdate.PublicNetworkAccess -eq 'Disabled'
            }
        }

        It 'Restores using a copy source without reading or replacing the saved administrator password' {
            & $runner -Action Restore -SshPublicKey $publicKey -SavedDiskName saved-os
            $state.Parameters.TemplateParameterObject.sourceDiskId | Should -Be $savedDisk.Id
            Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 1 -ParameterFilter { $ShowProgress }
            Should -Invoke Get-M365DscSecret -Times 0 -ParameterFilter { $Name -like '*/AdminPassword' }
            Should -Invoke Remove-AzDisk -Times 0
            Should -Invoke Remove-AzResourceGroup -Times 0
        }

        It 'Creates only its own target metadata when normal tenant app metadata does not yet exist' {
            Mock Test-M365DscSecret { $Name -like '*/AdminPassword' }
            & $runner -Action Provision -SshPublicKey $publicKey
            Should -Invoke Set-M365DscSecretJson -Times 1 -ParameterFilter { $Name -eq 'DevelopmentVm/Workshop/Target' }
            Should -Invoke Get-M365DscSecret -Times 0 -ParameterFilter { $Name -like 'Environment/*' }
        }

        It 'Selects local Windows SSH setup without requesting a pasted key' {
            $savedSshConnection = $env:SSH_CONNECTION
            $savedSshClient = $env:SSH_CLIENT
            try {
                $env:SSH_CONNECTION = $null
                $env:SSH_CLIENT = $null
                $state.Inputs = [Collections.Generic.Queue[string]]::new()
                foreach ($inputValue in '1','LOCAL','PROVISION') { $state.Inputs.Enqueue($inputValue) }
                Mock Read-Host { $state.Inputs.Dequeue() }
                Mock Initialize-M365DscWindowsDevelopmentKey { $publicKey }
                Mock Set-M365DscDevelopmentSshConfig {}
                & $runner -Action Provision
                (Expand-TestDevelopmentSshCommand $state.Parameters.TemplateParameterObject.sshCommand) | Should -Match ([regex]::Escape($publicKey))
                Should -Invoke Initialize-M365DscWindowsDevelopmentKey -Times 1
                Should -Invoke Set-M365DscDevelopmentSshConfig -Times 2
            }
            finally {
                $env:SSH_CONNECTION = $savedSshConnection
                $env:SSH_CLIENT = $savedSshClient
            }
        }

        It 'Refuses Windows-client key generation in a remote SSH session' {
            $saved = $env:SSH_CONNECTION
            try {
                $env:SSH_CONNECTION = '192.0.2.1 22 192.0.2.2 50000'
                Mock Read-Host { '1' }
                Mock Initialize-M365DscWindowsDevelopmentKey { throw 'Must not generate key' }
                { & $runner -Action Provision } | Should -Throw '*remote Windows machine*'
                Should -Invoke Initialize-M365DscWindowsDevelopmentKey -Times 0
                Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 0
            }
            finally { $env:SSH_CONNECTION = $saved }
        }

        It 'Shows Mac setup guidance without provisioning or requesting a key' {
            Mock Read-Host { '2' }
            & $runner -Action Provision
            Should -Invoke Write-Host -Times 1 -ParameterFilter { $Object -like '*Start-DevelopmentVm.ps1*' -and $Object -like '*-Action Provision*' }
            Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 0
        }

        It 'Shows the Mac PowerShell repair command for an existing owned VM' {
            $state.DevExists = $true
            Mock Get-AzVM { $machine }
            Mock Read-Host { '2' }
            Mock Repair-M365DscDevelopmentSshExtension {}
            & $runner -Action Repair
            Should -Invoke Write-Host -Times 1 -ParameterFilter { $Object -like '*Start-DevelopmentVm.ps1*' -and $Object -like '*-Action Repair*' }
            Should -Invoke Repair-M365DscDevelopmentSshExtension -Times 0
        }

        It 'Configures an existing client without provisioning or changing VM access' {
            $state.DevExists = $true
            Mock Get-AzVM { $machine }
            & $runner -Action SshSetup -SshPublicKey $publicKey
            Should -Invoke Write-Warning -Times 1 -ParameterFilter { $Message -like '*does not add or verify*' }
            Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 0
            Should -Invoke Start-AzVM -Times 0
        }

        It 'Rejects SSH setup for a missing development VM' {
            { & $runner -Action SshSetup -SshPublicKey $publicKey } | Should -Throw '*No existing development VM*'
            Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 0
        }

        It 'Repairs an existing owned VM after explicit approval without redeploying or deleting resources' {
            $state.DevExists = $true
            Mock Get-AzVM { $machine }
            Mock Read-Host { 'REPAIR Workshop-development-rg' }
            Mock Repair-M365DscDevelopmentSshExtension {}
            & $runner -Action Repair -SshPublicKey $publicKey
            Should -Invoke Repair-M365DscDevelopmentSshExtension -Times 1 -Exactly -ParameterFilter {
                $PublicKey -eq $publicKey -and $Vm.Id -eq $machine.Id
            }
            Should -Invoke Update-AzDisk -Times 1
            Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 0
            Should -Invoke Remove-AzResourceGroup -Times 0
        }

        It 'Refuses to repair an unowned VM before requesting confirmation' {
            $state.DevExists = $true
            $machine.Tags = @{}
            Mock Get-AzVM { $machine }
            Mock Repair-M365DscDevelopmentSshExtension {}
            { & $runner -Action Repair -SshPublicKey $publicKey } | Should -Throw '*ownership*'
            Should -Invoke Repair-M365DscDevelopmentSshExtension -Times 0
        }

        It 'Refuses to deploy over an existing development VM' {
            $state.DevExists = $true
            Mock Get-AzVM { $machine }
            { & $runner -Action Provision -SshPublicKey $publicKey } | Should -Throw '*already exists*'
            Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 0
        }

        It 'Starts or deallocates without redeploying networking or accessing a recovery disk' -ForEach @(
            @{ Action = 'Start' }; @{ Action = 'Stop' }
        ) {
            $state.DevExists = $true
            & $runner -Action $Action
            Should -Invoke Invoke-M365DscResourceGroupDeployment -Times 0
            Should -Invoke Get-AzDisk -Times 0
            Should -Invoke Get-AzVM -ParameterFilter { $Status } -Times 1
        }

        It 'Rejects changed tenant metadata before authentication or cloud changes' {
            Mock Get-M365DscSecret {
                ConvertTo-SecureString '{"AzTenantName":"other.onmicrosoft.com"}' -AsPlainText -Force
            }
            { & $runner -Action Start } | Should -Throw '*metadata conflict*'
            Should -Invoke Connect-M365DscEnvironmentContext -Times 0
            Should -Invoke Start-AzVM -Times 0
        }

        It 'Deletes only the individually confirmed saved disk and removes its group only when empty' {
            Mock Read-Host { 'DELETE saved-os' }
            & $runner -Action DeleteSavedDisk -SavedDiskName saved-os
            Should -Invoke Remove-AzDisk -Times 1 -ParameterFilter { $DiskName -eq 'saved-os' -and $ResourceGroupName -eq 'Workshop-development-disks-rg' }
            Should -Invoke Remove-AzResourceGroup -Times 1 -ParameterFilter { $Name -eq 'Workshop-development-disks-rg' }
            Should -Invoke Remove-AzResourceGroup -Times 0 -ParameterFilter { $Name -eq 'Workshop-development-rg' }
        }
    }

    Describe 'Compiled private development infrastructure contract' {
        BeforeAll {
            $bicep = Get-Command bicep -ErrorAction SilentlyContinue
            $compiler = if ($bicep) { $bicep.Source } else { Join-Path $env:LOCALAPPDATA 'Programs\Bicep CLI\bicep.exe' }
            $compiledPath = Join-Path $TestDrive 'development-vm.json'
            & $compiler build "$root\lab\templates\developmentVm.bicep" --outfile $compiledPath
            if ($LASTEXITCODE -ne 0) { throw 'Development Bicep compilation failed.' }
            $template = Get-Content -LiteralPath $compiledPath -Raw | ConvertFrom-Json -AsHashtable
        }

        It 'Exposes neither a VM public endpoint nor a managed identity, role assignment or DevOps agent' {
            $nic = $template.resources | Where-Object type -EQ 'Microsoft.Network/networkInterfaces'
            foreach ($ip in $nic.properties.ipConfigurations) { $ip.properties.ContainsKey('publicIPAddress') | Should -BeFalse }
            $machine = $template.resources | Where-Object type -EQ 'Microsoft.Compute/virtualMachines'
            $machine.ContainsKey('identity') | Should -BeFalse
            @($template.resources | Where-Object { $_.type -match 'roleAssignments|ManagedIdentity' }) | Should -HaveCount 0
            $extensions = @($template.resources | Where-Object type -EQ 'Microsoft.Compute/virtualMachines/extensions')
            $extensions | Should -HaveCount 1
            $extensions[0].properties.type | Should -Be CustomScriptExtension
        }

        It 'Allows only VPN-sourced SSH and private RDP before denying other inbound traffic' {
            $nsg = $template.resources | Where-Object type -EQ 'Microsoft.Network/networkSecurityGroups'
            $allow = @($nsg.properties.securityRules | Where-Object { $_.properties.access -eq 'Allow' })
            @($allow.properties.destinationPortRange | Sort-Object) | Should -Be @('22','3389')
            foreach ($rule in $allow)
            {
                $rule.properties.sourceAddressPrefix | Should -Be "[parameters('vpnClientAddressPrefix')]"
                $rule.properties.direction | Should -Be Inbound
            }
            $deny = $nsg.properties.securityRules | Where-Object { $_.properties.access -eq 'Deny' }
            $deny.properties.sourceAddressPrefix | Should -Be '*'
            $deny.properties.destinationPortRange | Should -Be '*'
            $deny.properties.priority | Should -BeGreaterThan ($allow.properties.priority | Measure-Object -Maximum).Maximum
        }

        It 'Uses Entra OpenVPN and keeps the administrative password out of outputs' {
            $gateway = $template.resources | Where-Object type -EQ 'Microsoft.Network/virtualNetworkGateways'
            $gateway.properties.vpnClientConfiguration.vpnAuthenticationTypes | Should -Be @('AAD')
            $gateway.properties.vpnClientConfiguration.vpnClientProtocols | Should -Be @('OpenVPN')
            $template.parameters.adminPassword.type | Should -Be secureString
            $template.parameters.sshCommand.type | Should -Be secureString
            ($template.outputs | ConvertTo-Json -Depth 10) | Should -Not -Match 'adminPassword'
        }

        It 'Copies the saved disk into an independent resource instead of attaching the recovery source' {
            $disk = $template.resources | Where-Object type -EQ 'Microsoft.Compute/disks'
            $disk.properties.creationData.createOption | Should -Be Copy
            $disk.properties.creationData.sourceResourceId | Should -Be "[parameters('sourceDiskId')]"
            $disk.properties.networkAccessPolicy | Should -Be DenyAll
            $disk.properties.publicNetworkAccess | Should -Be Disabled
        }
    }

    Describe 'Development SSH host key initialization' {
        BeforeAll {
            $sshPath = "$root\lab\templates\Configure Development Ssh.ps1"
            $ast = [Management.Automation.Language.Parser]::ParseFile($sshPath, [ref]$null, [ref]$null)
            $definition = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Initialize-DevelopmentSshHostKeys'
            }, $true)
            . ([scriptblock]::Create($definition.Extent.Text))
        }

        It 'Initializes missing host keys before validating sshd configuration' {
            Mock Start-Process { @{ ExitCode = 0 } }
            Initialize-DevelopmentSshHostKeys
            Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
                $FilePath -like '*\OpenSSH\ssh-keygen.exe' -and $ArgumentList -contains '-A' -and $Wait
            }
            $script = Get-Content -LiteralPath $sshPath -Raw
            $initialization = [regex]::Match($script, '(?m)^Initialize-DevelopmentSshHostKeys\r?$')
            $initialization.Success | Should -BeTrue
            $initialization.Index | Should -BeLessThan $script.IndexOf('sshd.exe" -t')
        }

        It 'Stops when host key initialization fails' {
            Mock Start-Process { @{ ExitCode = 1 } }
            { Initialize-DevelopmentSshHostKeys } | Should -Throw '*host key initialization failed*'
        }
    }

    Describe 'Development SSH extension command' {
        It 'Produces a bounded compressed command that preserves the actual script and inputs' {
            $command = New-M365DscDevelopmentSshCommand -Root $root -PublicKey $publicKey -VpnClientAddressPrefix '172.29.240.0/24'
            $command.Length | Should -BeLessOrEqual 7500
            $script = Expand-TestDevelopmentSshCommand $command
            $script | Should -Match ([regex]::Escape($publicKey))
            $script | Should -Match '172\.29\.240\.0/24'
            $script | Should -Match 'Initialize-DevelopmentSshHostKeys'
            $script | Should -Not -Match '__SSH_PUBLIC_KEY__|__VPN_CLIENT_CIDR__'
        }

        It 'Runs the compressed command through Windows cmd and PowerShell' -Skip:(-not $IsWindows) {
            $fixture = Join-Path $TestDrive 'compressed-command'
            $directory = Join-Path $fixture 'lab\templates'
            $null = New-Item -ItemType Directory -Path $directory -Force
            $marker = Join-Path $fixture 'marker.txt'
            $payloadPath = Join-Path $fixture 'payload.ps1'
            $escapedMarker = $marker.Replace("'", "''")
            $fixtureScript = @(
                '$key = ''__SSH_PUBLIC_KEY__'''
                '$range = ''__VPN_CLIENT_CIDR__'''
                "[IO.File]::WriteAllText('$escapedMarker', `"`$key|`$range`")"
                'exit 0'
                (Get-Content -LiteralPath (Join-Path $root 'lab\templates\Configure Development Ssh.ps1') -Raw)
            ) -join "`n"
            Set-Content -LiteralPath (Join-Path $directory 'Configure Development Ssh.ps1') -Value $fixtureScript -Encoding utf8
            $command = New-M365DscDevelopmentSshCommand -Root $fixture -PublicKey $publicKey -VpnClientAddressPrefix '172.29.240.0/24'
            $command = $command.Replace('C:\Windows\Temp\configure-dev-ssh.ps1', $payloadPath)
            $command.Length | Should -BeLessOrEqual 7500
            & $env:ComSpec /c $command
            $LASTEXITCODE | Should -Be 0
            [IO.File]::ReadAllText($marker) | Should -Be "$publicKey|172.29.240.0/24"
        }

        It 'Fails before deployment if the command exceeds the safe Windows command-line limit' {
            $random = [byte[]]::new(9000)
            [Random]::new(123).NextBytes($random)
            $oversizedKey = [Convert]::ToBase64String($random)
            { New-M365DscDevelopmentSshCommand -Root $root -PublicKey $oversizedKey -VpnClientAddressPrefix '172.29.240.0/24' } |
                Should -Throw '*command is too long*'
        }
    }

    Describe 'In-place development SSH extension repair' {
        BeforeAll {
            function Wait-Job { [CmdletBinding()]param($Job, $Timeout) }
            function Receive-Job { [CmdletBinding()]param($Job) }
            function Remove-Job { [CmdletBinding()]param($Job, [switch]$Force) }
        }
        BeforeEach {
            $config = @{ Group = 'Workshop-development-rg'; Prefix = 'workshop-development'; VpnClientAddressPrefix = '172.29.240.0/24' }
            $vm = @{ Name = 'workshop-development-vm'; Id = '/subscriptions/test/resourceGroups/Workshop-development-rg/providers/Microsoft.Compute/virtualMachines/workshop-development-vm' }
            $gateway = @{
                Name = 'workshop-development-vpn'; Tags = $tags
                Properties = @{ provisioningState = 'Succeeded'; vpnClientConfiguration = @{ vpnClientAddressPool = @{ addressPrefixes = @('172.29.240.0/24') } } }
            }
            $extension = @{
                Name = 'ConfigurePrivateSsh'; Tags = $tags
                Properties = @{ publisher = 'Microsoft.Compute'; type = 'CustomScriptExtension'; provisioningState = 'Succeeded' }
            }
            $repairState = @{}
            Mock Get-AzResource { if ($ResourceType) { $gateway } else { $extension } }
            Mock Set-AzResource {
                $repairState.Properties = $Properties
                $repairState.Tags = $Tag
                $repairState.Id = $ResourceId
                @{ State = 'Completed' }
            }
            Mock Wait-Job { $Job }
            Mock Receive-Job {}
            Mock Remove-Job {}
            Mock Write-Host {}
            Mock Write-Warning {}
            Mock Get-AzVMExtension { @{ Statuses = @(@{ Code = 'ProvisioningState/failed/1'; Message = 'Synthetic detailed failure' }); SubStatuses = @() } }
        }

        It 'Updates only the owned SSH extension using the supplied key and preserves tags' {
            Repair-M365DscDevelopmentSshExtension -Configuration $config -Vm $vm -Tags $tags -PublicKey $publicKey -Root $root
            $repairState.Id | Should -Be "$($vm.Id)/extensions/ConfigurePrivateSsh"
            $repairState.Tags.DeploymentId | Should -Be $tags.DeploymentId
            $repairState.Properties.type | Should -Be 'CustomScriptExtension'
            $command = $repairState.Properties.protectedSettings.commandToExecute
            $command.Length | Should -BeLessOrEqual 7500
            $script = Expand-TestDevelopmentSshCommand $command
            $script | Should -Match ([regex]::Escape($publicKey))
            $script | Should -Match 'Initialize-DevelopmentSshHostKeys'
            $script | Should -Not -Match '__SSH_PUBLIC_KEY__|__VPN_CLIENT_CIDR__'
            Should -Invoke Set-AzResource -Times 1 -Exactly -ParameterFilter { $AsJob -and $Force }
            Should -Invoke Remove-Job -Times 1 -Exactly
        }

        It 'Refuses repair if the VPN client range differs' {
            $gateway.Properties.vpnClientConfiguration.vpnClientAddressPool.addressPrefixes = @('172.30.0.0/24')
            { Repair-M365DscDevelopmentSshExtension -Configuration $config -Vm $vm -Tags $tags -PublicKey $publicKey -Root $root } |
                Should -Throw '*client range differs*'
            Should -Invoke Set-AzResource -Times 0
        }

        It 'Refuses an unowned extension' {
            $extension.Tags = @{}
            { Repair-M365DscDevelopmentSshExtension -Configuration $config -Vm $vm -Tags $tags -PublicKey $publicKey -Root $root } |
                Should -Throw '*ownership*'
            Should -Invoke Set-AzResource -Times 0
        }

        It 'Propagates repair job failures without reporting success' {
            Mock Receive-Job { throw 'Synthetic extension failure' }
            { Repair-M365DscDevelopmentSshExtension -Configuration $config -Vm $vm -Tags $tags -PublicKey $publicKey -Root $root } |
                Should -Throw '*Synthetic extension failure*'
            Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Synthetic detailed failure*' }
            Should -Invoke Remove-Job -Times 1 -Exactly
        }

        It 'Rejects an extension that remains failed after the update job completes' {
            $extension.Properties.provisioningState = 'Failed'
            { Repair-M365DscDevelopmentSshExtension -Configuration $config -Vm $vm -Tags $tags -PublicKey $publicKey -Root $root } |
                Should -Throw '*did not reach Succeeded*'
            Should -Invoke Remove-Job -Times 1 -Exactly
        }
    }

Describe 'Private development public-key input' {
    It 'Strips the optional public-key comment before embedding the key in the VM extension' {
        ConvertTo-M365DscDevelopmentPublicKey -Value "$publicKey arbitrary-comment ' `" ;" | Should -Be $publicKey
    }

    It 'Rejects private keys, authorized_keys directives, malformed encoding and a mismatched algorithm' -ForEach @(
        @{ Value = '-----BEGIN OPENSSH PRIVATE KEY-----' }
        @{ Value = 'command="powershell" ssh-ed25519 AAAA' }
        @{ Value = 'ssh-ed25519 not-valid-base64!' }
        @{ Value = 'ssh-ed25519 AQIDBA==' }
        @{ Value = 'ssh-ed25519 AAAAC3NzaC1yc2EAAAA=' }
    ) {
        { ConvertTo-M365DscDevelopmentPublicKey -Value $Value } | Should -Throw
    }

    It 'Supports a side-effect-free WhatIf before KDBX unlock or Azure authentication' {
        Mock Connect-AzAccount { throw 'Must not authenticate' }
        $result = & "$root\lab\Azure\32 Manage Development VM.ps1" -Action Provision -WhatIf -InformationAction SilentlyContinue
        Should -Invoke Connect-AzAccount -Times 0
    }

    It 'Provides client-only address discovery without Azure authentication or KDBX access' {
        Mock Connect-AzAccount { throw 'Must not authenticate' }
        & "$root\lab\Azure\32 Manage Development VM.ps1" -SshClientDetails | Should -Match '^\d+\.\d+\.0\.4$'
        Should -Invoke Connect-AzAccount -Times 0
    }
}

Describe 'Windows development client SSH setup' {
    BeforeEach {
        $directory = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $directory
        $keyPath = Join-Path $directory 'client key'
        $configPath = Join-Path $directory 'config'
        $state = @{ Generated = 0; Empty = $false; Mismatch = $false }
        Mock Write-Host {}
        Mock Invoke-M365DscDevelopmentKeygen {
            if ($Display)
            {
                $state.Generated++
                Set-Content -LiteralPath $keyPath -Value 'test-private-key'
                Set-Content -LiteralPath "$keyPath.pub" -Value "$publicKey comment"
                return @{ ExitCode = 0 }
            }
            if ($Arguments -contains '-P') { return @{ ExitCode = $(if ($state.Empty) { 0 } else { 1 }) } }
            if ($state.Mismatch) {
                $other = 'ssh-ed25519 ' + [Convert]::ToBase64String(
                    [byte[]](@(0,0,0,11) + [Text.Encoding]::ASCII.GetBytes('ssh-ed25519') + @(0,0,0,32) + @(2..33)))
                return @{ ExitCode = 0; Output = $other }
            }
            return @{ ExitCode = 0; Output = $publicKey }
        }
    }

    It 'Generates once, verifies and reuses a protected client key' {
        Initialize-M365DscWindowsDevelopmentKey -KeyPath $keyPath | Should -Be $publicKey
        Initialize-M365DscWindowsDevelopmentKey -KeyPath $keyPath | Should -Be $publicKey
        $state.Generated | Should -Be 1
    }

    It 'Rejects an unprotected or mismatched private key' {
        $state.Empty = $true
        { Initialize-M365DscWindowsDevelopmentKey -KeyPath $keyPath } | Should -Throw '*no passphrase*'
        $state.Empty = $false; $state.Mismatch = $true
        { Initialize-M365DscWindowsDevelopmentKey -KeyPath $keyPath } | Should -Throw '*do not match*'
    }

    It 'Never overwrites an incomplete existing pair' {
        Set-Content -LiteralPath $keyPath -Value 'existing-private-key'
        { Initialize-M365DscWindowsDevelopmentKey -KeyPath $keyPath } | Should -Throw '*Only one SSH key file exists*'
        (Get-Content -LiteralPath $keyPath -Raw).Trim() | Should -Be 'existing-private-key'
        $state.Generated | Should -Be 0
    }

    It 'Passes empty passphrases correctly to the actual Windows ssh-keygen' {
        $sshKeygen = (Get-Command ssh-keygen -CommandType Application -ErrorAction Stop).Source
        $unprotected = Join-Path $directory 'unprotected'
        & $sshKeygen -q -t ed25519 -N '' -f $unprotected
        $LASTEXITCODE | Should -Be 0
        $result = & $realKeygen -Executable $sshKeygen -Arguments @('-y','-P','','-f',$unprotected)
        $result.ExitCode | Should -Be 0
    }

    It 'Writes and updates only the dedicated SSH configuration block' {
        $existing = "Host other`n    User alice`n"
        [IO.File]::WriteAllText($configPath, $existing)
        Set-M365DscDevelopmentSshConfig -ConfigPath $configPath -KeyPath $keyPath -PrivateIp '10.250.0.4'
        Set-M365DscDevelopmentSshConfig -ConfigPath $configPath -KeyPath $keyPath -PrivateIp '10.250.0.5'
        $result = [IO.File]::ReadAllText($configPath)
        $result | Should -Match 'HostName 10\.250\.0\.5'
        $result.EndsWith($existing) | Should -BeTrue
        ([regex]::Matches($result, '# BEGIN M365DSC DEVELOPMENT')).Count | Should -Be 1
        $output = & ssh -G -F $configPath m365dsc-development 2>$null
        $LASTEXITCODE | Should -Be 0
        ($output | Where-Object { $_ -like 'hostname *' }) | Should -Be 'hostname 10.250.0.5'
        ($output | Where-Object { $_ -like 'identityfile *' }) | Should -Match 'client key$'
    }

    It 'Leaves conflicting unmanaged SSH aliases unchanged: <Line>' -ForEach @(
        @{ Line = 'Host m365dsc-development' }
        @{ Line = 'Host=m365dsc-development' }
    ) {
        $existing = "$Line`n    HostName 10.1.1.1`n"
        [IO.File]::WriteAllText($configPath, $existing)
        { Set-M365DscDevelopmentSshConfig -ConfigPath $configPath -KeyPath $keyPath -PrivateIp '10.250.0.4' } | Should -Throw '*already defines*'
        [IO.File]::ReadAllText($configPath) | Should -BeExactly $existing
    }
}

Describe 'Private development cleanup and recovery safety' {
    BeforeEach {
        $config = [pscustomobject]@{
            Group = 'Workshop-development-rg'; DiskGroup = 'Workshop-development-disks-rg'
            Prefix = 'workshop-development'; Location = 'westus2'
        }
        $group = [pscustomobject]@{ ResourceGroupName = $config.Group; Name = $config.Group; Tags = $tags }
        $vmId = '/subscriptions/test/resourceGroups/Workshop-development-rg/providers/Microsoft.Compute/virtualMachines/workshop-development-vm'
        $diskId = '/subscriptions/test/resourceGroups/Workshop-development-rg/providers/Microsoft.Compute/disks/workshop-development-vm-osdisk'
        $script:active = $true
        $script:recoveryGroup = $false
        $script:copyCreated = $false
        $script:saved = $null
        $script:events = [Collections.Generic.List[string]]::new()
        $vm = [pscustomobject]@{
            Name = 'workshop-development-vm'; Id = $vmId; Tags = $tags
            StorageProfile = @{
                OsDisk = @{ Name = 'workshop-development-vm-osdisk'; ManagedDisk = @{ Id = $diskId } }
                DataDisks = @()
            }
        }
        $source = [pscustomobject]@{ Id = $diskId; Location = 'westus2'; DiskSizeGB = 127 }
        Mock Write-Host {}
        Mock Get-AzResourceGroup {
            if ($script:active) { $group }
            if ($script:recoveryGroup) {
                [pscustomobject]@{ ResourceGroupName = $config.DiskGroup; Name = $config.DiskGroup; Tags = $tags }
            }
        }
        Mock Get-AzResource {
            [pscustomobject]@{ Name = $vm.Name; ResourceId = $vmId; ResourceType = 'Microsoft.Compute/virtualMachines'; Tags = $tags }
            [pscustomobject]@{ Name = 'workshop-development-vm-osdisk'; ResourceId = $diskId; ResourceType = 'Microsoft.Compute/disks'; Tags = @{} }
        }
        Mock Get-AzVM {
            if ($Status) { return @{ Statuses = @(@{ Code = 'PowerState/deallocated' }) } }
            $vm
        }
        Mock Stop-AzVM { $script:events.Add('stop') }
        Mock Get-AzDisk {
            if ($ResourceGroupName -eq $config.Group) { return $source }
            $diskTags = $tags.Clone()
            $diskTags.RecoveryDisk = 'true'
            $script:saved = [pscustomobject]@{
                Id = "/subscriptions/test/resourceGroups/$($config.DiskGroup)/providers/Microsoft.Compute/disks/$DiskName"
                Name = $DiskName; ResourceGroupName = $config.DiskGroup; Location = 'westus2'
                OsType = 'Windows'; HyperVGeneration = 'V2'; ProvisioningState = 'Succeeded'
                ManagedBy = $null; Tags = $diskTags; DiskSizeGB = 127
                CreationData = @{ SourceResourceId = $diskId }
            }
            $script:saved
        }
        Mock New-AzResourceGroup { $script:recoveryGroup = $true }
        Mock New-AzDiskConfig { [Microsoft.Azure.Commands.Compute.Automation.Models.PSDisk]::new() }
        Mock New-AzDisk {
            $script:copyCreated = $true
            $script:events.Add('copy')
        }
        Mock Remove-AzResourceGroup {
            if (-not $script:copyCreated) { throw 'Deletion preceded the recovery copy.' }
            $script:events.Add('delete-active')
            $script:active = $false
        }
    }

    It 'Deallocates, verifies a separate OS disk copy, and only then deletes active infrastructure' {
        Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags -Preserve
        $script:events | Should -Be @('stop','copy','delete-active')
        $script:saved | Should -Not -BeNullOrEmpty
        Should -Invoke New-AzDiskConfig -Times 1 -ParameterFilter {
            $SourceResourceId -eq $diskId -and $NetworkAccessPolicy -eq 'DenyAll' -and $PublicNetworkAccess -eq 'Disabled'
        }
        Should -Invoke Remove-AzResourceGroup -Times 1 -ParameterFilter { $Name -eq $config.Group }
        Should -Invoke Remove-AzResourceGroup -Times 0 -ParameterFilter { $Name -eq $config.DiskGroup }
    }

    It 'Does not delete active infrastructure if copying the disk fails' {
        Mock New-AzDisk { throw 'Disk copy failed' }
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags -Preserve } | Should -Throw '*Disk copy failed*'
        Should -Invoke Remove-AzResourceGroup -Times 0
    }

    It 'Does not delete active infrastructure if the saved disk has not finished provisioning' {
        Mock Get-AzDisk {
            if ($ResourceGroupName -eq $config.Group) { return $source }
            @{ Name = 'unfinished'; Tags = $tags; ProvisioningState = 'Creating' }
        }
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags -Preserve } | Should -Throw '*Recovery requires*'
        Should -Invoke Remove-AzResourceGroup -Times 0
    }

    It 'Rejects a recovery copy of the wrong source or size' {
        Mock Get-AzDisk {
            if ($ResourceGroupName -eq $config.Group) { return $source }
            $diskTags = $tags.Clone(); $diskTags.RecoveryDisk = 'true'
            @{
                Name = 'wrong-copy'; ResourceGroupName = $config.DiskGroup; Tags = $diskTags
                OsType = 'Windows'; HyperVGeneration = 'V2'; Location = 'westus2'; ProvisioningState = 'Succeeded'
                CreationData = @{ SourceResourceId = '/unrelated/disk' }; DiskSizeGB = 64
            }
        }
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags -Preserve } | Should -Throw '*copy verification failed*'
        Should -Invoke Remove-AzResourceGroup -Times 0
    }

    It 'Does not copy or delete if stopping the VM did not deallocate it' {
        Mock Get-AzVM {
            if ($Status) { return @{ Statuses = @(@{ Code = 'PowerState/running' }) } }
            $vm
        }
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags -Preserve } | Should -Throw '*not deallocated*'
        Should -Invoke New-AzDisk -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }

    It 'Refuses a group with conflicting deployment ownership' {
        $foreign = $tags.Clone(); $foreign.DeploymentId = 'another-database'
        Mock Get-AzResourceGroup { @{ ResourceGroupName = $config.Group; Name = $config.Group; Tags = $foreign } }
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags } | Should -Throw '*ownership*'
        Should -Invoke Remove-AzResourceGroup -Times 0
    }

    It 'Accepts the untagged Microsoft Defender extension attached to the owned VM' {
        Mock Get-AzResource {
            if ($ResourceId) {
                return @{ Properties = @{ publisher = 'Microsoft.Azure.AzureDefenderForServers'; type = 'MDE.Windows' } }
            }
            @{ Name = $vm.Name; ResourceId = $vmId; ResourceType = 'Microsoft.Compute/virtualMachines'; Tags = $tags }
            @{ Name = 'workshop-development-vm-osdisk'; ResourceId = $diskId; ResourceType = 'Microsoft.Compute/disks'; Tags = @{} }
            @{ Name = 'workshop-development-vm/MDE.Windows'; ResourceId = "$vmId/extensions/MDE.Windows"; ResourceType = 'Microsoft.Compute/virtualMachines/extensions'; Tags = @{} }
        }
        { Assert-M365DscDevelopmentGroup -Configuration $config -Tags $tags } | Should -Not -Throw
    }

    It 'Still rejects unowned or conflicting extensions: <Case>' -ForEach @(
        @{ Case = 'wrong publisher'; Name = 'MDE.Windows'; Publisher = 'Other.Publisher'; ExtensionTags = @{} }
        @{ Case = 'other extension'; Name = 'Other'; Publisher = 'Microsoft.Azure.AzureDefenderForServers'; ExtensionTags = @{} }
        @{ Case = 'conflicting tags'; Name = 'MDE.Windows'; Publisher = 'Microsoft.Azure.AzureDefenderForServers'; ExtensionTags = @{ Project = 'Other' } }
    ) {
        $testExtensionName = $Name
        $testPublisher = $Publisher
        $testExtensionTags = $ExtensionTags
        Mock Get-AzResource {
            if ($ResourceId) { return @{ Properties = @{ publisher = $testPublisher; type = 'MDE.Windows' } } }
            @{ Name = $vm.Name; ResourceId = $vmId; ResourceType = 'Microsoft.Compute/virtualMachines'; Tags = $tags }
            @{ Name = 'workshop-development-vm-osdisk'; ResourceId = $diskId; ResourceType = 'Microsoft.Compute/disks'; Tags = @{} }
            @{ Name = "workshop-development-vm/$testExtensionName"; ResourceId = "$vmId/extensions/$testExtensionName"; ResourceType = 'Microsoft.Compute/virtualMachines/extensions'; Tags = $testExtensionTags }
        }
        { Assert-M365DscDevelopmentGroup -Configuration $config -Tags $tags } | Should -Throw '*ownership*'
    }

    It 'Preserves mixed resource groups and unrelated untagged disks' {
        Mock Get-AzResource {
            @{ Name = 'unrelated-disk'; ResourceId = '/unrelated/disk'; ResourceType = 'Microsoft.Compute/disks'; Tags = @{} }
        }
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags } | Should -Throw '*ownership*'
        Should -Invoke Remove-AzResourceGroup -Times 0
    }

    It 'Does not interpret authorization failures as an absent resource group' {
        Mock Get-AzResourceGroup { throw 'Forbidden' }
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags } | Should -Throw '*Forbidden*'
        Should -Invoke Remove-AzResourceGroup -Times 0
    }

    It 'Refuses OS-only preservation when additional data disks are attached' {
        $vm.StorageProfile.DataDisks = @(@{ Name = 'work-in-progress' })
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags -Preserve } | Should -Throw '*data disks*'
        Should -Invoke Stop-AzVM -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }

    It 'Allows repeated full removal without touching the separate recovery group' {
        $script:active = $false
        $script:recoveryGroup = $true
        Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags
        Should -Invoke Remove-AzResourceGroup -Times 0
        Should -Invoke New-AzDisk -Times 0
    }

    It 'Does not claim preservation succeeded when the active group is missing' {
        $script:active = $false
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags -Preserve } | Should -Throw '*No active development group*'
    }

    It 'Rejects unsafe saved disks: <Field> = <Value>' -ForEach @(
        @{ Field = 'ManagedBy'; Value = '/attached/to/another/vm' }
        @{ Field = 'Location'; Value = 'eastus2' }
        @{ Field = 'OsType'; Value = 'Linux' }
        @{ Field = 'HyperVGeneration'; Value = 'V1' }
        @{ Field = 'ResourceGroupName'; Value = 'Workshop-Zulu-rg' }
    ) {
        $diskTags = $tags.Clone(); $diskTags.RecoveryDisk = 'true'
        $disk = @{
            Name = 'saved'; Tags = $diskTags; ManagedBy = $null; Location = 'westus2'
            OsType = 'Windows'; HyperVGeneration = 'V2'; ResourceGroupName = $config.DiskGroup; ProvisioningState = 'Succeeded'
        }
        $disk[$Field] = $Value
        { Assert-M365DscDevelopmentRecoveryDisk -Disk $disk -Configuration $config -Tags $tags -Location westus2 } | Should -Throw '*Recovery requires*'
    }

    It 'Fails rather than reporting success when resource-group deletion is incomplete' {
        Mock Remove-AzResourceGroup {}
        { Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags } | Should -Throw '*not completed*'
    }
}
