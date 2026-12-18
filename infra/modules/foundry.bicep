// Microsoft Foundry (AIServices) account hosting Azure OpenAI model deployments, fronted by
// APIM via the OpenAI-compatible data plane (/openai/deployments/{model}/...).
//
// Adds `kind: 'AIServices'`, project management, and the extra cognitiveservices zone.
// The MI audience for the OpenAI-compat surface is the SAME as classic AOAI
// (https://cognitiveservices.azure.us in Gov), so APIM RBAC and policy auth are unchanged.

param namePrefix string
param envName string
param suffix string
param location string

@description('Allow creating child Foundry projects. Enabled by default; no projects or project role assignments are created by this module.')
param allowProjectManagement bool = true

@description('Disambiguator appended to the account name for secondary backend-pool regions. Empty = primary account (name unchanged).')
param regionTag string = ''

@description('Region for the private endpoint. A PE must be co-located with its subnet/VNet, so for secondary-region pool accounts this is the PRIMARY VNet region, not the account region. Defaults to the account location for the primary account.')
param peLocation string = location

@description('Public DNS suffix for the openai endpoint (e.g. openai.azure.com or openai.azure.us). Used to build the private base URL.')
param openaiPublicSuffix string

@description('Resource ID of the shared privatelink.openai.* DNS zone.')
param openaiZoneId string

@description('Resource ID of the shared privatelink.cognitiveservices.* DNS zone.')
param cognitiveZoneId string

@description('Optional resource ID of the privatelink.services.ai.* zone (Commercial only). Empty = skip.')
param aiZoneId string = ''

@description('Attach the private endpoint to Azure Private DNS zones. Set false when central DNS owns hostname registration.')
param deployPrivateDns bool = true

param peSubnetId string

param modelName string
param modelVersion string
param modelDeploymentSku string
param modelCapacity int

@description('What devs put in the request body "model" field. Becomes the Foundry deployment name.')
param exposedModelName string

@description('Content-filter (responsible-AI) policy name applied to the deployment. byok-coding is the shipped default (authored below from scripts/content-filter.byok-coding.json; tightened harm filters + Jailbreak in annotate-only mode so VS Code Copilot system prompts do not trip Prompt Shields). byok-strict enables blocking Jailbreak and Indirect Attack (authored from scripts/content-filter.byok-strict.json) for higher-assurance clients. A built-in Microsoft.* name (e.g. Microsoft.DefaultV2) uses the platform policy with no authoring. Any other custom name is authored from the byok-strict spec.')
param raiPolicyName string = 'byok-coding'

@description('Deploy a secondary smaller "mini" model on this account (the cheap tier used by APIM auto-routing).')
param deployMiniModel bool = false
param miniModelName string = ''
param miniModelVersion string = ''
param miniModelDeploymentSku string = ''
param miniModelCapacity int = 0
param miniExposedModelName string = ''
param miniRaiPolicyName string = 'byok-coding'

@description('Additional standalone model deployments on this account, independent of the full/cheap auto-routing tiers (for example gpt-5.6-terra). Empty = none. Each element: { name, version, sku, capacity, exposedName, raiPolicyName? }. raiPolicyName is optional and defaults to the primary raiPolicyName (already authored below); a DISTINCT custom policy must already be authored by the primary/mini or be a Microsoft.* built-in. Deploy only where the region hosts each model + SKU.')
param additionalModels array = []

@description('Deploy a managed Foundry Model Router deployment. The caller gates this to Azure Commercial.')
param deployModelRouter bool = false

param modelRouterDeploymentName string = 'model-router'
param modelRouterVersion string = '2025-11-18'
param modelRouterDeploymentSku string = 'DataZoneStandard'
param modelRouterCapacity int = 25
param modelRouterMode string = 'balanced'
param modelRouterModels array = []

var nameBody = take(replace(toLower('${namePrefix}${envName}${suffix}${regionTag}'), '-', ''), 56)
var foundryName = 'aif${nameBody}'
var peName      = take('pe-foundry-${envName}-${suffix}${empty(regionTag) ? '' : '-${regionTag}'}', 80)

resource foundry 'Microsoft.CognitiveServices/accounts@2025-06-01' = {
  name: foundryName
  location: location
  kind: 'AIServices'
  sku: { name: 'S0' }
  identity: { type: 'SystemAssigned' }
  properties: {
    allowProjectManagement: allowProjectManagement
    customSubDomainName: foundryName
    publicNetworkAccess: 'Disabled'
    disableLocalAuth: true
    networkAcls: {
      defaultAction: 'Deny'
      virtualNetworkRules: []
      ipRules: []
    }
  }
}

// Custom responsible-AI policy. A model deployment can only reference a raiPolicy that already
// exists on the account, so any custom (non-Microsoft.*) policy must be authored here first and
// the deployment made to depend on it. Built-in Microsoft.* policies need no authoring. Both
// shipped specs (byok-coding = annotate-only Jailbreak, byok-strict = blocking Jailbreak and Indirect Attack) are
// loaded from the same JSON files the configure-content-filter helper applies, keeping a single
// source of truth. Any unrecognised custom name falls back to byok-strict. Validated accepted
// on Azure US Government.
var isCustomRai = !startsWith(raiPolicyName, 'Microsoft.')
var miniNeedsOwnRai = deployMiniModel && !startsWith(miniRaiPolicyName, 'Microsoft.') && miniRaiPolicyName != raiPolicyName
var strictSpec = loadJsonContent('../../scripts/content-filter.byok-strict.json')
var codingSpec = loadJsonContent('../../scripts/content-filter.byok-coding.json')
var raiSpec = raiPolicyName == 'byok-coding' ? codingSpec : strictSpec
var miniRaiSpec = miniRaiPolicyName == 'byok-coding' ? codingSpec : strictSpec

resource raiPolicy 'Microsoft.CognitiveServices/accounts/raiPolicies@2024-10-01' = if (isCustomRai) {
  parent: foundry
  name: raiPolicyName
  properties: {
    basePolicyName: raiSpec.basePolicyName
    mode: raiSpec.mode
    contentFilters: raiSpec.contentFilters
  }
}

resource miniRaiPolicy 'Microsoft.CognitiveServices/accounts/raiPolicies@2024-10-01' = if (miniNeedsOwnRai) {
  parent: foundry
  name: miniRaiPolicyName
  properties: {
    basePolicyName: miniRaiSpec.basePolicyName
    mode: miniRaiSpec.mode
    contentFilters: miniRaiSpec.contentFilters
  }
}

resource modelDeployment 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = {
  parent: foundry
  name: exposedModelName
  sku: {
    name: modelDeploymentSku
    capacity: modelCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: modelName
      version: modelVersion
    }
    raiPolicyName: raiPolicyName
  }
  dependsOn: isCustomRai ? [raiPolicy] : []
}

// Optional secondary "mini" deployment (cheap tier for APIM auto-routing). Serialized after the
// primary deployment via dependsOn so the two PUTs on the same account do not race.
resource miniDeployment 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = if (deployMiniModel) {
  parent: foundry
  name: miniExposedModelName
  sku: {
    name: miniModelDeploymentSku
    capacity: miniModelCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: miniModelName
      version: miniModelVersion
    }
    raiPolicyName: miniRaiPolicyName
  }
  dependsOn: miniNeedsOwnRai ? [modelDeployment, miniRaiPolicy] : [modelDeployment]
}

// Optional additional standalone deployments (e.g. Commercial-only models reached via the
// cross-cloud commercial route). @batchSize(1) + dependsOn on the primary + mini serialize the
// concurrent PUTs on the same account so they do not race (AccountProvisioningStateInvalid).
@batchSize(1)
resource additionalDeployments 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = [for m in additionalModels: {
  parent: foundry
  name: m.exposedName
  sku: {
    name: m.sku
    capacity: m.capacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: m.name
      version: m.version
    }
    raiPolicyName: m.?raiPolicyName ?? raiPolicyName
  }
  dependsOn: [modelDeployment, miniDeployment]
}]

// The managed router uses the account-root /openai/v1 surface, owns one shared capacity limit and
// content filter, and routes only within the explicit model subset supplied by the deployment.
resource modelRouterDeployment 'Microsoft.CognitiveServices/accounts/deployments@2025-10-01-preview' = if (deployModelRouter) {
  parent: foundry
  name: modelRouterDeploymentName
  sku: {
    name: modelRouterDeploymentSku
    capacity: modelRouterCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: 'model-router'
      version: modelRouterVersion
    }
    raiPolicyName: raiPolicyName
    routing: {
      mode: modelRouterMode
      models: modelRouterModels
    }
  }
  dependsOn: [
    modelDeployment
    miniDeployment
    additionalDeployments
  ]
}

// The PE PUT calls the account control plane, which transiently flips to 'Accepted' while a
// model deployment is in flight. Serialize the PE after the deployments so the account is back
// in 'Succeeded' state, avoiding the AccountProvisioningStateInvalid race on idempotent re-runs.
resource pe 'Microsoft.Network/privateEndpoints@2024-01-01' = {
  name: peName
  location: peLocation
  properties: {
    subnet: { id: peSubnetId }
    privateLinkServiceConnections: [
      {
        name: 'foundry-account'
        properties: {
          privateLinkServiceId: foundry.id
          groupIds: ['account']
        }
      }
    ]
  }
  dependsOn: [
    modelDeployment
    miniDeployment
    additionalDeployments
    modelRouterDeployment
  ]
}

// Bind the PE to all relevant shared zones so whichever FQDN the platform registers resolves.
var zoneConfigs = concat(
  [
    {
      name: 'openai'
      properties: { privateDnsZoneId: openaiZoneId }
    }
    {
      name: 'cognitiveservices'
      properties: { privateDnsZoneId: cognitiveZoneId }
    }
  ],
  empty(aiZoneId) ? [] : [
    {
      name: 'servicesai'
      properties: { privateDnsZoneId: aiZoneId }
    }
  ]
)

resource peDnsGroup 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-01-01' = if (deployPrivateDns) {
  parent: pe
  name: 'default'
  properties: {
    privateDnsZoneConfigs: zoneConfigs
  }
}

output foundryAccountName string = foundry.name
output foundryPrivateFqdn string = '${foundry.name}.privatelink.${openaiPublicSuffix}'
output foundryPrivateBaseUrl string = 'https://${foundry.name}.${openaiPublicSuffix}'
output foundryResourceId string = foundry.id
output privateEndpointId string = pe.id
