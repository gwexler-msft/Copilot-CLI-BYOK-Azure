import { acrAgentPoolTier } from './acr-agent-pool-types.bicep'

@description('Exact registry created by the caller or already approved for this pool.')
param registryName string
param location string
@minLength(5)
@maxLength(20)
param poolName string
@minLength(1)
param subnetResourceId string
@allowed(['Create', 'Idle'])
@description('Actual create requires one initial agent; Idle is only for an existing pool. Neither mode authorizes allocation.')
param phase string
@description('Explicitly reviewed standard tier. S1 preserves existing callers; changing tier does not select a VM family.')
param tier acrAgentPoolTier = 'S1'

resource registry 'Microsoft.ContainerRegistry/registries@2023-11-01-preview' existing = {
  name: registryName
}

resource pool 'Microsoft.ContainerRegistry/registries/agentPools@2025-03-01-preview' = {
  parent: registry
  name: poolName
  location: location
  properties: {
    count: phase == 'Create' ? 1 : 0
    os: 'Linux'
    tier: tier
    virtualNetworkSubnetResourceId: subnetResourceId
  }
}

output resourceId string = pool.id
output requestedAgentCount int = phase == 'Create' ? 1 : 0
