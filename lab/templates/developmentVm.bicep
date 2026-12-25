param location string
param namePrefix string
param vmSize string = 'Standard_D4s_v5'
param tenantId string
param vnetAddressPrefix string = '10.250.0.0/16'
param vpnClientAddressPrefix string = '172.29.240.0/24'
@secure()
param sshCommand string
param tags object
param adminUserName string = 'devadmin'
@secure()
param adminPassword string
@description('Optional specialized Windows OS disk to copy; the source is never attached or modified.')
param sourceDiskId string = ''

var octets = split(split(vnetAddressPrefix, '/')[0], '.')
var vmSubnetPrefix = '${octets[0]}.${octets[1]}.0.0/24'
var gatewaySubnetPrefix = '${octets[0]}.${octets[1]}.255.0/27'
var vmName = '${namePrefix}-vm'

resource nsg 'Microsoft.Network/networkSecurityGroups@2023-09-01' = {
  name: '${namePrefix}-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'SshFromVpnOnly'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: vpnClientAddressPrefix
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '22'
        }
      }
      {
        name: 'AdminRdpFromVpnOnly'
        properties: {
          priority: 110
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: vpnClientAddressPrefix
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '3389'
        }
      }
      {
        name: 'DenyOtherInbound'
        properties: {
          priority: 200
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource egressIp 'Microsoft.Network/publicIPAddresses@2023-09-01' = {
  name: '${namePrefix}-egress-ip'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}

resource nat 'Microsoft.Network/natGateways@2023-09-01' = {
  name: '${namePrefix}-nat'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: {
    publicIpAddresses: [{ id: egressIp.id }]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2023-09-01' = {
  name: '${namePrefix}-vnet'
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [vnetAddressPrefix] }
    subnets: [
      {
        name: 'workstation'
        properties: {
          addressPrefix: vmSubnetPrefix
          networkSecurityGroup: { id: nsg.id }
          natGateway: { id: nat.id }
          defaultOutboundAccess: false
        }
      }
      {
        name: 'GatewaySubnet'
        properties: { addressPrefix: gatewaySubnetPrefix }
      }
    ]
  }
}

resource gatewayIp 'Microsoft.Network/publicIPAddresses@2023-09-01' = {
  name: '${namePrefix}-vpn-ip'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  zones: ['1', '2', '3']
  properties: { publicIPAllocationMethod: 'Static' }
}

resource gateway 'Microsoft.Network/virtualNetworkGateways@2023-09-01' = {
  name: '${namePrefix}-vpn'
  location: location
  tags: tags
  properties: {
    gatewayType: 'Vpn'
    vpnType: 'RouteBased'
    activeActive: false
    enableBgp: false
    sku: { name: 'VpnGw1AZ', tier: 'VpnGw1AZ' }
    ipConfigurations: [
      {
        name: 'gateway'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          publicIPAddress: { id: gatewayIp.id }
          subnet: { id: resourceId('Microsoft.Network/virtualNetworks/subnets', vnet.name, 'GatewaySubnet') }
        }
      }
    ]
    vpnClientConfiguration: {
      vpnClientAddressPool: { addressPrefixes: [vpnClientAddressPrefix] }
      vpnClientProtocols: ['OpenVPN']
      vpnAuthenticationTypes: ['AAD']
      aadTenant: '${environment().authentication.loginEndpoint}${tenantId}'
      aadAudience: 'c632b3df-fb67-4d84-bdcf-b95ad541b5c8'
      aadIssuer: 'https://sts.windows.net/${tenantId}/'
    }
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2023-09-01' = {
  name: '${namePrefix}-nic'
  location: location
  tags: tags
  properties: {
    ipConfigurations: [
      {
        name: 'private'
        properties: {
          privateIPAllocationMethod: 'Static'
          privateIPAddress: '${octets[0]}.${octets[1]}.0.4'
          subnet: { id: resourceId('Microsoft.Network/virtualNetworks/subnets', vnet.name, 'workstation') }
        }
      }
    ]
  }
}

resource restoredDisk 'Microsoft.Compute/disks@2023-10-02' = if (!empty(sourceDiskId)) {
  name: '${vmName}-osdisk'
  location: location
  tags: tags
  sku: { name: 'Premium_LRS' }
  properties: {
    osType: 'Windows'
    hyperVGeneration: 'V2'
    networkAccessPolicy: 'DenyAll'
    publicNetworkAccess: 'Disabled'
    creationData: {
      createOption: 'Copy'
      sourceResourceId: sourceDiskId
    }
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2023-09-01' = {
  name: vmName
  location: location
  tags: tags
  properties: union({
    hardwareProfile: { vmSize: vmSize }
    networkProfile: {
      networkInterfaces: [{ id: nic.id, properties: { primary: true, deleteOption: 'Detach' } }]
    }
    storageProfile: union({
      osDisk: union({
        name: '${vmName}-osdisk'
        osType: 'Windows'
        createOption: empty(sourceDiskId) ? 'FromImage' : 'Attach'
        deleteOption: 'Detach'
      }, empty(sourceDiskId) ? {
        managedDisk: { storageAccountType: 'Premium_LRS' }
      } : {
        managedDisk: { id: restoredDisk!.id }
      })
    }, empty(sourceDiskId) ? {
      imageReference: {
        publisher: 'MicrosoftWindowsServer'
        offer: 'WindowsServer'
        sku: '2022-datacenter-g2'
        version: 'latest'
      }
    } : {})
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: { secureBootEnabled: true, vTpmEnabled: true }
    }
  }, empty(sourceDiskId) ? {
    osProfile: {
      computerName: take('dev-${uniqueString(resourceGroup().id)}', 15)
      adminUsername: adminUserName
      adminPassword: adminPassword
      windowsConfiguration: {
        provisionVMAgent: true
        enableAutomaticUpdates: true
      }
    }
  } : {})
}

resource ssh 'Microsoft.Compute/virtualMachines/extensions@2023-09-01' = {
  parent: vm
  name: 'ConfigurePrivateSsh'
  location: location
  tags: tags
  properties: {
    publisher: 'Microsoft.Compute'
    type: 'CustomScriptExtension'
    typeHandlerVersion: '1.10'
    autoUpgradeMinorVersion: true
    protectedSettings: {
      commandToExecute: sshCommand
    }
  }
}

output privateIp string = nic.properties.ipConfigurations[0].properties.privateIPAddress
output vpnGatewayId string = gateway.id
output vmResourceId string = vm.id
