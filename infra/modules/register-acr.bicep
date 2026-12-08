// Shared container registry (issue #64 register app + issue #94 pre-baked runner image).
//
// register: `azd deploy register` builds the Blazor image from app/register and pushes it
// here; the register Container App pulls via its UAMI (AcrPull granted below when its
// principal id is supplied).
//
// runner (#94): the pre-baked self-hosted runner image (infra/runner-image) is built into
// this same registry by `az acr build` and pulled by the runner Job's UAMI. To avoid a
// module dependency CYCLE (the ACR would otherwise need the runner UAMI principal, which is
// itself a gh-runner output that already depends on the ACR), the runner grants ITS OWN
// AcrPull inside gh-runner.bicep against this registry by name — this module only grants the
// register UAMI.
//
// The deployer authenticates with their own AAD token (`az acr login` / ACR Tasks);
// Contributor/Owner on the resource group — already required by the preprovision access gate —
// includes AcrPush, so no admin user / registry password is enabled.
//
// Created when deployRegisterApp OR (deployGhRunner && useAcrRunnerImage) (gated in main.bicep).
// The login server is surfaced as AZURE_CONTAINER_REGISTRY_ENDPOINT so azd knows where to push.

import { acrAgentPoolConfig } from './acr-agent-pool-types.bicep'

@description('Environment short name, e.g. gov-pilot, comm-pilot. Used in names.')
param envName string

@description('Stable 6-char suffix shared across the deployment for global uniqueness.')
param suffix string

@description('Azure region.')
param location string

@description('Principal ID of the register app UAMI (from apim-register-role.bicep). Granted AcrPull so the Container App can pull the image via managed identity. Empty when the registry is provisioned for the runner only (deployGhRunner without deployRegisterApp) — the runner grants its own AcrPull in gh-runner.bicep.')
param registerUamiPrincipalId string = ''

@description('Create the AcrPull assignment. Set false when an authorized operator will grant access after provisioning.')
param deployRbac bool = true

@description('Use Premium ACR with public access disabled and a private endpoint. Central DNS owns private hostname registration.')
param privateNetworking bool = false

param peSubnetId string = ''

@description('Tags applied to every resource the module creates.')
param tags object = {}

@description('Opt-in PrivatePremium registry/pool setup. Disabled preserves defaults. Legacy S1 modes stay compatible; Standard modes require an explicit S1/S2/S3 tier. Create starts one billable agent; use Idle after confirmed scale-to-zero.')
param agentPoolConfig acrAgentPoolConfig = {
  mode: 'Disabled'
}

var poolEnabled = agentPoolConfig.mode != 'Disabled'
var effectivePrivateNetworking = privateNetworking || poolEnabled
var effectivePeSubnetId = poolEnabled ? (agentPoolConfig.?registryPrivateEndpointSubnetResourceId ?? '') : peSubnetId

// ACR names are globally unique, 5-50 chars, alphanumeric only (hyphens not allowed).
var acrName = toLower(take('acrreg${replace(envName, '-', '')}${suffix}', 50))

// Built-in AcrPull role.
var acrPullRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')

resource acr 'Microsoft.ContainerRegistry/registries@2023-11-01-preview' = {
  name: acrName
  location: location
  tags: tags
  sku: {
    name: effectivePrivateNetworking ? 'Premium' : 'Standard'
  }
  properties: {
    adminUserEnabled: false
    publicNetworkAccess: effectivePrivateNetworking ? 'Disabled' : 'Enabled'
  }
}

resource pe 'Microsoft.Network/privateEndpoints@2024-01-01' = if (effectivePrivateNetworking) {
  name: take('pe-${acrName}', 64)
  location: location
  tags: tags
  properties: {
    subnet: { id: effectivePeSubnetId }
    privateLinkServiceConnections: [
      {
        name: 'register-acr'
        properties: {
          privateLinkServiceId: acr.id
          groupIds: ['registry']
        }
      }
    ]
  }
}

resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (deployRbac && !empty(registerUamiPrincipalId)) {
  scope: acr
  name: guid(acr.id, registerUamiPrincipalId, acrPullRoleId)
  properties: {
    principalId: registerUamiPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: acrPullRoleId
  }
}

module agentPool 'acr-agent-pool.bicep' = if (poolEnabled) {
  name: 'register-acr-agent-pool'
  params: {
    registryName: acr.name
    location: location
    poolName: agentPoolConfig.?name ?? 'notificationbuild'
    subnetResourceId: agentPoolConfig.?agentSubnetResourceId ?? ''
    phase: agentPoolConfig.mode == 'CreatePrivateS1' || agentPoolConfig.mode == 'CreatePrivateStandard' ? 'Create' : 'Idle'
    tier: agentPoolConfig.mode == 'CreatePrivateStandard'
      ? agentPoolConfig.tier
      : (agentPoolConfig.mode == 'IdlePrivateStandard' ? agentPoolConfig.tier : 'S1')
  }
}

output loginServer string = acr.properties.loginServer
output name string = acr.name
output id string = acr.id
output privateEndpointId string = effectivePrivateNetworking ? pe!.id : ''
output agentPoolResourceId string = poolEnabled ? agentPool!.outputs.resourceId : ''
output agentPoolRequestedCount int = poolEnabled ? agentPool!.outputs.requestedAgentCount : 0
