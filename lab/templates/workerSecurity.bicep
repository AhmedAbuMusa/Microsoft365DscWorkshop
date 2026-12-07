@description('Existing Windows worker VM in this resource group.')
param vmName string

@description('VM region.')
param location string

param tags object = {}

@description('Unique suffix for a fresh policy remediation task on each apply.')
param remediationSuffix string

var workspaceName = 'law-lab-${uniqueString(resourceGroup().id)}'
var ruleName = 'dcr-lab-security-${uniqueString(resourceGroup().id)}'
var assignmentName = 'lab-guest-configuration'
var contributorRole = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b24988ac-6180-42a0-ab88-20f7382dd24c')

resource vm 'Microsoft.Compute/virtualMachines@2023-09-01' existing = {
  name: vmName
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: workspaceName
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: 30
    features: {
      disableLocalAuth: true
    }
  }
}

resource rule 'Microsoft.Insights/dataCollectionRules@2023-03-11' = {
  name: ruleName
  location: location
  kind: 'Windows'
  tags: tags
  properties: {
    dataSources: {
      windowsEventLogs: [
        {
          name: 'securityAudit'
          streams: ['Microsoft-Event']
          // Audit Success (0x20000000000000) and Audit Failure (0x10000000000000).
          xPathQueries: ['Security!*[System[band(Keywords,13510798882111488)]]']
        }
      ]
    }
    destinations: {
      logAnalytics: [
        {
          name: 'securityWorkspace'
          workspaceResourceId: workspace.id
        }
      ]
    }
    dataFlows: [
      {
        streams: ['Microsoft-Event']
        destinations: ['securityWorkspace']
      }
    ]
  }
}

resource monitorAgent 'Microsoft.Compute/virtualMachines/extensions@2023-09-01' = {
  parent: vm
  name: 'AzureMonitorWindowsAgent'
  location: location
  properties: {
    publisher: 'Microsoft.Azure.Monitor'
    type: 'AzureMonitorWindowsAgent'
    typeHandlerVersion: '1.0'
    autoUpgradeMinorVersion: true
    enableAutomaticUpgrade: true
    settings: {}
  }
}

resource association 'Microsoft.Insights/dataCollectionRuleAssociations@2023-03-11' = {
  name: 'lab-security-audit'
  scope: vm
  properties: {
    dataCollectionRuleId: rule.id
  }
}

// The built-in policy deploys the Guest Configuration extension, not this template.
resource guestPolicy 'Microsoft.Authorization/policyAssignments@2024-04-01' = {
  name: assignmentName
  scope: vm
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    displayName: 'Lab Windows Guest Configuration prerequisites'
    policyDefinitionId: '/providers/Microsoft.Authorization/policyDefinitions/385f5831-96d4-41db-9a3c-cd3af78aaae6'
    enforcementMode: 'Default'
  }
}

resource policyRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, guestPolicy.id, contributorRole)
  properties: {
    roleDefinitionId: contributorRole
    principalId: guestPolicy.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource remediation 'Microsoft.PolicyInsights/remediations@2021-10-01' = {
  name: 'lab-guest-${remediationSuffix}'
  scope: vm
  properties: {
    policyAssignmentId: guestPolicy.id
    resourceDiscoveryMode: 'ReEvaluateCompliance'
  }
  dependsOn: [policyRole, monitorAgent]
}

output workspaceId string = workspace.id
output workspaceCustomerId string = workspace.properties.customerId
output ruleId string = rule.id
output policyAssignmentId string = guestPolicy.id
