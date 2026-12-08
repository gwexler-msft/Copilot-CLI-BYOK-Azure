targetScope = 'resourceGroup'

@description('Existing APIM resource name. The deployment resource group must be the APIM resource group.')
param existingApimName string

@description('Target Azure cloud.')
@allowed([ 'AzureCloud', 'AzureUSGovernment' ])
param cloudEnv string

@description('Deployment and model region.')
param location string = resourceGroup().location

@description('Safe prefix used in generated resource names.')
param namePrefix string = 'copilot-byok'

@description('Environment name used in generated resource names.')
param envName string = 'poc'

@description('Existing private-endpoint subnet resource ID. It may be in another resource group in the same subscription.')
param peSubnetResourceId string

@description('Existing Container Apps infrastructure subnet resource ID used for the private register app.')
param registerInfrastructureSubnetResourceId string = ''

@description('Existing Log Analytics workspace name in the deployment resource group.')
param logAnalyticsName string

@description('Customer tenant ID used by the register app and its Easy Auth configuration.')
param entraTenantId string

@description('Deploy the self-service register application stack.')
param deployRegisterApp bool = true

@description('Container Apps environment and register image are created on the first apply. The attended runner replaces the placeholder image later.')
param registerImage string = 'mcr.microsoft.com/dotnet/samples:aspnetapp'

@description('Register Easy Auth client ID. Empty keeps the first apply unauthenticated until the finalize phase.')
param registerEasyAuthClientId string = ''

@description('Register Easy Auth secret URI. Empty keeps the first apply unauthenticated until the finalize phase.')
#disable-next-line secure-secrets-in-params // Key Vault reference URI, not the secret value.
param registerEasyAuthSecretKeyVaultUri string = ''

@description('Entra group whose members receive register administration rights.')
param registerAdminGroupId string = ''

@description('Entra group whose members receive the BYOK Power tier.')
param registerPowerGroupId string = ''

@description('Object ID of the deploying principal. Used for the register Key Vault write grant when available.')
param deployerPrincipalId string = ''

@description('Create APIM-to-Foundry RBAC in the template. Disable only when a privileged operator grants it separately.')
param assignApimRbac bool = true

@description('Foundry model catalog name.')
param foundryModelName string

@description('Foundry model version.')
param foundryModelVersion string

@description('Foundry model deployment SKU.')
@allowed([ 'Standard', 'GlobalStandard', 'DataZoneStandard' ])
param foundryModelDeploymentSku string

@description('Foundry model capacity in 1,000 TPM units.')
@minValue(1)
param foundryModelCapacity int

@description('Model name exposed through APIM and required in the client request body.')
param foundryExposedModelName string

@description('Content filter policy for the POC model.')
param raiPolicyName string = 'byok-coding'

@description('Optional second model used by the APIM auto router. Leave disabled for the fastest first POC.')
param deployMiniModel bool = false
param miniModelName string = ''
param miniModelVersion string = ''
param miniModelDeploymentSku string = 'DataZoneStandard'
param miniModelCapacity int = 1
param miniExposedModelName string = 'gpt-mini'

@description('Subscription-key rate-limit products.')
param productTiers array = [
  {
    name: 'byok-standard'
    displayName: 'BYOK Standard'
    description: 'Standard POC developer tier.'
    callsPerMinute: 60
    tokensPerMinute: 100000
    monthlyCallQuota: 50000
  }
  {
    name: 'byok-power'
    displayName: 'BYOK Power'
    description: 'Power POC developer tier.'
    callsPerMinute: 120
    tokensPerMinute: 200000
    monthlyCallQuota: 200000
  }
]

@description('Non-secret POC smoke subscriptions. Replace with register-app users after acceptance.')
param smokeSubscriptions array = [
  {
    name: 'dev1'
    product: 'byok-standard'
  }
  {
    name: 'dev2'
    product: 'byok-power'
  }
]

var isGovernment = cloudEnv == 'AzureUSGovernment'
var openaiPublicSuffix = isGovernment ? 'openai.azure.us' : 'openai.azure.com'
var cognitiveAudience = isGovernment ? 'https://cognitiveservices.azure.us' : 'https://cognitiveservices.azure.com'
#disable-next-line no-hardcoded-env-urls // Explicit cloud selector, shared by Commercial and Government.
var entraLoginHost = isGovernment ? 'login.microsoftonline.us' : 'login.microsoftonline.com'
var entraOpenIdConfigUrl = 'https://${entraLoginHost}/${entraTenantId}/v2.0/.well-known/openid-configuration'
var suffix = take(uniqueString(resourceGroup().id, existingApimName, envName), 6)

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: existingApimName
}

module foundry 'modules/foundry.bicep' = {
  name: 'poc-foundry'
  params: {
    namePrefix: namePrefix
    envName: envName
    suffix: suffix
    location: location
    allowProjectManagement: false
    openaiPublicSuffix: openaiPublicSuffix
    openaiZoneId: ''
    cognitiveZoneId: ''
    aiZoneId: ''
    deployPrivateDns: false
    peSubnetId: peSubnetResourceId
    modelName: foundryModelName
    modelVersion: foundryModelVersion
    modelDeploymentSku: foundryModelDeploymentSku
    modelCapacity: foundryModelCapacity
    exposedModelName: foundryExposedModelName
    raiPolicyName: raiPolicyName
    deployMiniModel: deployMiniModel
    miniModelName: miniModelName
    miniModelVersion: miniModelVersion
    miniModelDeploymentSku: miniModelDeploymentSku
    miniModelCapacity: miniModelCapacity
    miniExposedModelName: miniExposedModelName
    miniRaiPolicyName: raiPolicyName
  }
}

module apimBackends 'modules/apim-backends.bicep' = {
  name: 'poc-apim-backends'
  params: {
    apimName: existingApimName
    foundryPrimaryUrl: foundry.outputs.foundryPrivateBaseUrl
  }
}

module apimNamedValues 'modules/apim-named-values.bicep' = {
  name: 'poc-apim-named-values'
  params: {
    apimName: existingApimName
    entraOpenIdConfigUrl: entraOpenIdConfigUrl
    apiAppIdUri: 'api://poc-subscription-key'
    apiAudience: 'poc-subscription-key'
    requiredScope: 'cli.invoke'
    foundryPrivateBaseUrl: foundry.outputs.foundryPrivateBaseUrl
    foundryAudience: cognitiveAudience
    aoaiAudience: cognitiveAudience
    autoRouteSentinel: deployMiniModel ? 'auto,byok-auto' : '__none__'
    autoRouteMiniDeployment: deployMiniModel ? miniExposedModelName : foundryExposedModelName
    autoRouteFullDeployment: foundryExposedModelName
    legacyCompletionsAutoDeployment: foundryExposedModelName
    autoRouteClassifierEnabled: false
    foundryBackendId: 'foundry'
    aoaiBackendId: 'foundry'
    foundryModelTypes: '{"${foundryExposedModelName}":["chat/completions","responses"]}'
  }
}

module apimAutoRouting 'modules/apim-auto-model-routing.bicep' = {
  name: 'poc-apim-auto-routing'
  params: {
    apimName: existingApimName
    namedValueIds: apimNamedValues.outputs.namedValueIds
  }
}

module apimCommercialRouting 'modules/apim-commercial-routing.bicep' = {
  name: 'poc-apim-commercial-routing'
  params: {
    apimName: existingApimName
    namedValueIds: apimNamedValues.outputs.namedValueIds
  }
}

module apimDiagnostics 'modules/apim-api-diagnostics.bicep' = {
  name: 'poc-apim-api-diagnostics'
  params: {
    apimName: existingApimName
    namedValueIds: apimNamedValues.outputs.namedValueIds
  }
}

module apimFoundryApi 'modules/apim-foundry-api.bicep' = {
  name: 'poc-apim-foundry-api'
  params: {
    apimName: existingApimName
    foundryPrivateBaseUrl: foundry.outputs.foundryPrivateBaseUrl
    authMode: 'subscriptionKey'
    namedValueIds: apimNamedValues.outputs.namedValueIds
    autoModelRoutingFragmentIds: apimAutoRouting.outputs.fragmentIds
    commercialRoutingFragmentIds: apimCommercialRouting.outputs.fragmentIds
  }
  dependsOn: [
    apimBackends
    apimDiagnostics
  ]
}

module apimProducts 'modules/apim-products.bicep' = {
  name: 'poc-apim-products'
  params: {
    apimName: existingApimName
    productTiers: productTiers
    apiNames: [ 'copilot-byok-foundry' ]
  }
  dependsOn: [
    apimFoundryApi
  ]
}

module apimSmokeSubscriptions 'modules/apim-subscriptions.bicep' = {
  name: 'poc-apim-smoke-subscriptions'
  params: {
    apimName: existingApimName
    subscriptions: smokeSubscriptions
  }
  dependsOn: [
    apimProducts
  ]
}

module apimRbac 'modules/rbac.bicep' = {
  name: 'poc-apim-rbac'
  params: {
    foundryAccountName: foundry.outputs.foundryAccountName
    apimPrincipalId: apim.identity.principalId
    assignApimMi: assignApimRbac
    assignAoai: false
    assignFoundry: true
    deployerPrincipalId: deployerPrincipalId
  }
}

module register 'production-register.bicep' = if (deployRegisterApp) {
  name: 'poc-register'
  params: {
    location: location
    envName: envName
    namePrefix: namePrefix
    apimName: existingApimName
    apimGatewayUrl: apim.properties.gatewayUrl
    logAnalyticsName: logAnalyticsName
    entraTenantId: entraTenantId
    cloudEnv: cloudEnv
    entraLoginHost: entraLoginHost
    infrastructureSubnetResourceId: registerInfrastructureSubnetResourceId
    peSubnetResourceId: peSubnetResourceId
    adminGroupId: registerAdminGroupId
    powerGroupId: registerPowerGroupId
    deployerPrincipalId: deployerPrincipalId
    deployRbac: true
    registerImage: registerImage
    easyAuthClientId: registerEasyAuthClientId
    easyAuthSecretKeyVaultUri: registerEasyAuthSecretKeyVaultUri
  }
  dependsOn: [
    apimProducts
  ]
}

output deploymentMode string = 'existing-infrastructure-subscription-key'
output apimName string = existingApimName
output apimGatewayUrl string = apim.properties.gatewayUrl
output foundryAccountName string = foundry.outputs.foundryAccountName
output foundryPrivateBaseUrl string = foundry.outputs.foundryPrivateBaseUrl
output foundryPrivateEndpointId string = foundry.outputs.privateEndpointId
output registerAppUrl string = deployRegisterApp ? register!.outputs.registerAppUrl : ''
output registerAppFqdn string = deployRegisterApp ? register!.outputs.registerAppFqdn : ''
output registerAppName string = deployRegisterApp ? register!.outputs.registerAppName : ''
output registerAcrName string = deployRegisterApp ? register!.outputs.registerAcrName : ''
output registerKeyVaultName string = deployRegisterApp ? register!.outputs.registerKeyVaultName : ''
output registerEasyAuthSecretUri string = deployRegisterApp ? register!.outputs.registerEasyAuthSecretUri : ''
output privateEndpointIds array = concat(
  [ foundry.outputs.privateEndpointId ],
  deployRegisterApp ? [
    register!.outputs.registerPrivateEndpointId
    register!.outputs.registerKeyVaultPrivateEndpointId
    register!.outputs.registerAcrPrivateEndpointId
  ] : []
)
