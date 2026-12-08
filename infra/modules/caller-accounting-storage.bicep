@description('Deploy the private durable caller-accounting store. False produces no resources or role assignments.')
param enabled bool = false

@description('Azure region for the ledger account and private endpoint.')
param location string = resourceGroup().location

@description('Globally unique 3-24 character Storage account name.')
@minLength(3)
@maxLength(24)
param storageAccountName string

@description('Existing subnet resource ID for the Blob private endpoint.')
param privateEndpointSubnetResourceId string = ''

@description('Customer-managed record name or ticket for the central DNS handoff. Not used to create a DNS zone.')
param centralDnsHandoff string = ''

@description('Number of days to retain deleted ledger blobs before permanent removal.')
@minValue(1)
@maxValue(365)
param softDeleteRetentionDays int = 30

param tags object = {}

var containerNames = [
  'rates-candidates'
  'rates-approved'
  'caller-usage'
  'caller-overrides'
  'reconciliation-receipts'
]
var containerResourceIds = [for containerName in containerNames: resourceId('Microsoft.Storage/storageAccounts/blobServices/containers', storageAccountName, 'default', containerName)]

resource ledger 'Microsoft.Storage/storageAccounts@2023-05-01' = if (enabled) {
  name: storageAccountName
  location: location
  tags: union(tags, {
    'byok-purpose': 'caller-accounting-ledger'
    'byok-central-dns-handoff': centralDnsHandoff
  })
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    allowBlobPublicAccess: false
    allowCrossTenantReplication: false
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
    minimumTlsVersion: 'TLS1_2'
    publicNetworkAccess: 'Disabled'
    supportsHttpsTrafficOnly: true
    networkAcls: {
      bypass: 'None'
      defaultAction: 'Deny'
    }
    encryption: {
      keySource: 'Microsoft.Storage'
      requireInfrastructureEncryption: true
      services: {
        blob: {
          enabled: true
        }
      }
    }
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = if (enabled) {
  parent: ledger
  name: 'default'
  properties: {
    deleteRetentionPolicy: {
      enabled: true
      days: softDeleteRetentionDays
    }
    containerDeleteRetentionPolicy: {
      enabled: true
      days: softDeleteRetentionDays
    }
  }
}

resource containers 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = [for containerName in containerNames: if (enabled) {
  parent: blobService
  name: containerName
  properties: {
    publicAccess: 'None'
  }
}]

resource blobPrivateEndpoint 'Microsoft.Network/privateEndpoints@2024-01-01' = if (enabled) {
  name: take('pe-${storageAccountName}-blob', 64)
  location: location
  tags: tags
  properties: {
    subnet: {
      id: privateEndpointSubnetResourceId
    }
    privateLinkServiceConnections: [
      {
        name: 'caller-accounting-blob'
        properties: {
          privateLinkServiceId: ledger.id
          groupIds: [
            'blob'
          ]
        }
      }
    ]
  }
}

output storageAccountResourceId string = enabled ? ledger!.id : ''
output storageAccountName string = enabled ? ledger!.name : ''
output blobEndpoint string = enabled ? ledger!.properties.primaryEndpoints.blob : ''
output blobPrivateEndpointResourceId string = enabled ? blobPrivateEndpoint!.id : ''
output containerNames array = containerNames
output containerResourceIds array = enabled ? containerResourceIds : []
