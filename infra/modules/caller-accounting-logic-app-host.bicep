@description('Deploy the private Standard Logic App compute host. False produces no resources or role assignments.')
param enabled bool = false

param location string = resourceGroup().location

@description('Globally unique prefix-safe 1-24 character account name component.')
@minLength(1)
@maxLength(24)
param namePrefix string

@description('Standard Logic App operating system. Windows is supported for fallback validation when the Government Linux runtime image cannot start.')
@allowed([
  'Linux'
  'Windows'
])
param operatingSystem string = 'Linux'

@description('Resource ID of the delegated Microsoft.Web/serverFarms subnet used for VNet integration.')
param vnetIntegrationSubnetResourceId string = ''

@description('Resource ID of the existing private-endpoint subnet used for host Storage endpoints.')
param privateEndpointSubnetResourceId string = ''

@description('Name of the existing user-assigned identity assigned to the Logic App.')
param userAssignedIdentityName string = 'group-monthly-cutoff-reconciler'

@description('Customer-managed record name or ticket for the central DNS handoff. Not used to create a DNS zone.')
param centralDnsHandoff string = ''

param tags object = {}

var storageAccountName = toLower(take('st${replace(namePrefix, '-', '')}host', 24))
var servicePlanName = take('asp-${namePrefix}-caller-accounting', 60)
var logicAppName = take('logic-${namePrefix}-caller-accounting', 60)
var storageEndpointSuffix = environment().suffixes.storage
var hostStorageConnectionString = enabled
  ? 'DefaultEndpointsProtocol=https;AccountName=${hostStorage.name};AccountKey=${hostStorage!.listKeys().keys[0].value};EndpointSuffix=${storageEndpointSuffix}'
  : ''
var storageSubresources = [
  'blob'
  'file'
  'queue'
  'table'
]
var privateEndpointResourceIds = [for subresource in storageSubresources: resourceId('Microsoft.Network/privateEndpoints', take('pe-${storageAccountName}-${subresource}', 64))]

resource hostIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: userAssignedIdentityName
}

resource hostStorage 'Microsoft.Storage/storageAccounts@2023-05-01' = if (enabled) {
  name: storageAccountName
  location: location
  tags: union(tags, {
    'byok-purpose': 'logic-app-standard-host'
    'byok-central-dns-handoff': centralDnsHandoff
  })
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowSharedKeyAccess: true
    minimumTlsVersion: 'TLS1_2'
    publicNetworkAccess: 'Disabled'
    supportsHttpsTrafficOnly: true
    networkAcls: {
      bypass: 'None'
      defaultAction: 'Deny'
    }
  }
}

resource hostFileService 'Microsoft.Storage/storageAccounts/fileServices@2023-05-01' = if (enabled) {
  parent: hostStorage
  name: 'default'
  properties: {}
}

resource hostContentShare 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = if (enabled) {
  parent: hostFileService
  name: take('la-${namePrefix}-content', 63)
  properties: {
    shareQuota: 5120
  }
}

resource hostStoragePrivateEndpoints 'Microsoft.Network/privateEndpoints@2024-01-01' = [for subresource in storageSubresources: if (enabled) {
  name: take('pe-${storageAccountName}-${subresource}', 64)
  location: location
  tags: tags
  properties: {
    subnet: {
      id: privateEndpointSubnetResourceId
    }
    privateLinkServiceConnections: [
      {
        name: 'logic-app-host-${subresource}'
        properties: {
          privateLinkServiceId: hostStorage.id
          groupIds: [
            subresource
          ]
        }
      }
    ]
  }
}]

resource servicePlan 'Microsoft.Web/serverfarms@2023-12-01' = if (enabled) {
  name: servicePlanName
  location: location
  tags: tags
  sku: {
    name: 'WS1'
    tier: 'WorkflowStandard'
    capacity: 1
  }
  kind: 'elastic'
  properties: {
    reserved: operatingSystem == 'Linux'
  }
}

resource logicApp 'Microsoft.Web/sites@2023-12-01' = if (enabled) {
  name: logicAppName
  location: location
  tags: tags
  kind: operatingSystem == 'Linux' ? 'functionapp,workflowapp,linux' : 'functionapp,workflowapp'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${hostIdentity.id}': {}
    }
  }
  properties: {
    httpsOnly: true
    publicNetworkAccess: 'Disabled'
    reserved: operatingSystem == 'Linux'
    serverFarmId: servicePlan.id
    virtualNetworkSubnetId: vnetIntegrationSubnetResourceId
    siteConfig: union({
      vnetRouteAllEnabled: true
      alwaysOn: true
      ftpsState: 'Disabled'
      minTlsVersion: '1.2'
      appSettings: [
        {
          name: 'FUNCTIONS_EXTENSION_VERSION'
          value: '~4'
        }
        {
          name: 'FUNCTIONS_WORKER_RUNTIME'
          value: 'node'
        }
        {
          name: 'WEBSITE_NODE_DEFAULT_VERSION'
          value: '~22'
        }
        {
          name: 'AzureWebJobsStorage'
          value: hostStorageConnectionString
        }
        {
          name: 'WEBSITE_CONTENTAZUREFILECONNECTIONSTRING'
          value: hostStorageConnectionString
        }
        {
          name: 'WEBSITE_CONTENTSHARE'
          value: hostContentShare.name
        }
        {
          name: 'WEBSITE_CONTENTOVERVNET'
          value: '1'
        }
        {
          name: 'WEBSITE_VNET_ROUTE_ALL'
          value: '1'
        }
        {
          name: 'APP_KIND'
          value: 'workflowApp'
        }
        {
          name: 'SCM_DO_BUILD_DURING_DEPLOYMENT'
          value: 'false'
        }
      ]
    }, operatingSystem == 'Linux' ? {
      linuxFxVersion: 'NODE|22'
    } : {})
  }
  dependsOn: hostStoragePrivateEndpoints
}

resource logicAppPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-01-01' = if (enabled) {
  name: take('pe-${logicAppName}-sites', 64)
  location: location
  tags: tags
  properties: {
    subnet: {
      id: privateEndpointSubnetResourceId
    }
    privateLinkServiceConnections: [
      {
        name: 'caller-accounting-sites'
        properties: {
          privateLinkServiceId: logicApp.id
          groupIds: [
            'sites'
          ]
        }
      }
    ]
  }
}

output logicAppResourceId string = enabled ? logicApp!.id : ''
output logicAppDefaultHostName string = enabled ? logicApp!.properties.defaultHostName : ''
output logicAppPrivateEndpointResourceId string = enabled ? logicAppPrivateEndpoint!.id : ''
output servicePlanResourceId string = enabled ? servicePlan!.id : ''
output hostStorageResourceId string = enabled ? hostStorage!.id : ''
output hostStoragePrivateEndpointResourceIds array = enabled ? privateEndpointResourceIds : []
output reconcilerIdentityResourceId string = hostIdentity.id
