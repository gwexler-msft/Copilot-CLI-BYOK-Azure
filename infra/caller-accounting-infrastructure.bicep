targetScope = 'resourceGroup'

@description('Azure region for caller-accounting resources.')
param location string = resourceGroup().location

@description('Environment-specific safe name component, for example apimprod.')
param namePrefix string

@description('Deploy the private ledger account and Blob containers. RBAC remains out of scope for this template.')
param deployLedger bool = false

@description('Deploy the disabled-ready private Standard Logic App host. RBAC remains out of scope for this template.')
param deployLogicAppHost bool = false

@description('Operating system for the Standard Logic App host.')
@allowed([
  'Linux'
  'Windows'
])
param logicAppOperatingSystem string = 'Linux'

@description('Globally unique ledger Storage account name. Required when deployLedger=true.')
param ledgerStorageAccountName string = ''

@description('Existing subnet resource ID used for ledger and Logic App host Storage private endpoints.')
param privateEndpointSubnetResourceId string = ''

@description('Existing subnet resource ID delegated to Microsoft.Web/serverFarms for Logic App VNet integration.')
param logicAppIntegrationSubnetResourceId string = ''

@description('Name of the existing user-assigned reconciler identity.')
param reconcilerIdentityName string = 'group-monthly-cutoff-reconciler'

@description('Customer central DNS ticket or approved handoff reference. The template never creates a Private DNS zone.')
param centralDnsHandoff string = ''

@description('Number of days to retain deleted accounting blobs.')
@minValue(1)
@maxValue(365)
param softDeleteRetentionDays int = 30

param tags object = {}

module ledger 'modules/caller-accounting-storage.bicep' = if (deployLedger) {
  name: 'caller-accounting-ledger'
  params: {
    enabled: true
    location: location
    storageAccountName: ledgerStorageAccountName
    privateEndpointSubnetResourceId: privateEndpointSubnetResourceId
    centralDnsHandoff: centralDnsHandoff
    softDeleteRetentionDays: softDeleteRetentionDays
    tags: tags
  }
}

module logicAppHost 'modules/caller-accounting-logic-app-host.bicep' = if (deployLogicAppHost) {
  name: 'caller-accounting-logic-app-host'
  params: {
    enabled: true
    location: location
    namePrefix: namePrefix
    operatingSystem: logicAppOperatingSystem
    vnetIntegrationSubnetResourceId: logicAppIntegrationSubnetResourceId
    privateEndpointSubnetResourceId: privateEndpointSubnetResourceId
    userAssignedIdentityName: reconcilerIdentityName
    centralDnsHandoff: centralDnsHandoff
    tags: tags
  }
}

output ledgerResourceId string = deployLedger ? ledger!.outputs.storageAccountResourceId : ''
output ledgerBlobEndpoint string = deployLedger ? ledger!.outputs.blobEndpoint : ''
output ledgerPrivateEndpointResourceId string = deployLedger ? ledger!.outputs.blobPrivateEndpointResourceId : ''
output logicAppResourceId string = deployLogicAppHost ? logicAppHost!.outputs.logicAppResourceId : ''
output logicAppPrivateEndpointResourceId string = deployLogicAppHost ? logicAppHost!.outputs.logicAppPrivateEndpointResourceId : ''
output logicAppHostStorageResourceId string = deployLogicAppHost ? logicAppHost!.outputs.hostStorageResourceId : ''
output hostIdentityResourceId string = deployLogicAppHost ? logicAppHost!.outputs.reconcilerIdentityResourceId : ''
