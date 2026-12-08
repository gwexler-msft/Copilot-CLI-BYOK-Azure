@minLength(1)
param apimName string

@minLength(2)
param foundryAccountName string

@sealed()
type runtimeModel = {
  @minLength(1)
  name: string
  @minLength(1)
  version: string
  @minLength(1)
  sku: string
  @minValue(1)
  capacity: int
  @minValue(1)
  currentCapacity: int
  @minLength(1)
  exposedName: string
  @minLength(1)
  raiPolicyName: string
  versionUpgradeOption: 'OnceNewDefaultVersionAvailable' | 'OnceCurrentVersionExpired' | 'NoAutoUpgrade'
}

@minLength(1)
param models runtimeModel[]

@description('Explicit sentinel list, including __none__ when disabled. No empty-value fallback to auto.')
@minLength(1)
param autoRouteSentinel string

@minLength(1)
param autoRouteMiniDeployment string

@minLength(1)
param autoRouteFullDeployment string

@minValue(1)
param autoRouteLengthThreshold int

@minValue(0)
param autoRouteAmbiguousBand int

param autoRouteClassifierEnabled bool

@minLength(1)
param autoRouteClassifierDeployment string

@description('Existing AOAI pin list; a single space preserves the legacy disabled value.')
@minLength(1)
param aoaiPinnedModels string

@minLength(1)
param commercialModels string

@description('Existing model-to-API-surface metadata; capture independently from the deployment inventory.')
param foundryModelTypes object

resource foundry 'Microsoft.CognitiveServices/accounts@2024-10-01' existing = {
  name: foundryAccountName
}

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

@batchSize(1)
resource deployments 'Microsoft.CognitiveServices/accounts/deployments@2024-10-01' = [for model in models: {
  parent: foundry
  name: model.exposedName
  sku: {
    name: model.sku
    capacity: model.capacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: model.name
      version: model.version
    }
    raiPolicyName: model.raiPolicyName
    versionUpgradeOption: model.versionUpgradeOption
    currentCapacity: model.currentCapacity
  }
}]

var routingNamedValues = [
  { name: 'aoai-pinned-models', value: aoaiPinnedModels }
  { name: 'auto-route-sentinel', value: autoRouteSentinel }
  { name: 'auto-route-mini-deployment', value: autoRouteMiniDeployment }
  { name: 'auto-route-full-deployment', value: autoRouteFullDeployment }
  { name: 'auto-route-length-threshold', value: string(autoRouteLengthThreshold) }
  { name: 'auto-route-ambiguous-band', value: string(autoRouteAmbiguousBand) }
  { name: 'auto-route-classifier-enabled', value: autoRouteClassifierEnabled ? 'true' : 'false' }
  { name: 'auto-route-classifier-deployment', value: autoRouteClassifierDeployment }
  { name: 'commercial-models', value: commercialModels }
  { name: 'foundry-model-types', value: string(foundryModelTypes) }
]

resource namedValues 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = [for setting in routingNamedValues: {
  parent: apim
  name: setting.name
  properties: {
    displayName: setting.name
    value: setting.value
    secret: false
  }
}]
