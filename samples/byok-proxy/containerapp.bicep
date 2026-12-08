targetScope = 'subscription'

import { callerAuthPreparationConfig } from '../../infra/main.bicep'
import { callerJwtTieringConfig } from '../../infra/modules/apim-caller-auth.bicep'

param callerAuthPreparation callerAuthPreparationConfig = {
  enabled: false
  keyEnabled: true
  entraEnabled: false
  entraClientIds: []
  oktaTrust: { enabled: false, issuer: '', openIdConfigUrl: '', audience: '', requiredScope: '', clientIds: [] }
  jwtProductId: 'proxy-jwt'
}
@allowed(['legacy', 'shared', 'coexistence'])
param callerAuthRollout string = 'legacy'
param bootstrapCallerCutoffState bool = false
param callerJwtTiering callerJwtTieringConfig = {
  entra: { enabled: false, mappings: [] }
  okta: { enabled: false, claimName: 'byok_tier', mappings: [] }
}
@description('Reviewed tier catalog from the existing gateway deployment. Tier activation requires configureApim=true and does not rewrite native product policies.')
param productTiers array = []
param entraTenantId string = ''
param apiAudience string = ''
param requiredScope string = 'cli.invoke'
param existingBackendOrigin string = ''
@secure()
param responseOwnerKey string = ''
@secure()
param responseOwnerPreviousKey string = ''
param jwtDefaultCallsPerMinute int = 120
param jwtDefaultTokensPerMinute int = 200000
param jwtDefaultMonthlyCallQuota int = 200000

@description('Deployment location, matching the existing Container Apps environment.')
param location string

@description('Existing resource group for the proxy. No resource group is created.')
param proxyResourceGroup string

param proxyAppName string = 'ca-byok-proxy'
param environmentName string
param environmentResourceGroup string
@description('Use privateEndpoint only for a VNet-integrated environment with public access Disabled and an approved, provisioned Private Endpoint. Reuse existing PE DNS; configurePrivateDns must be false.')
@allowed(['internal', 'privateEndpoint'])
param environmentIngressMode string = 'internal'

@sealed()
type proxyCustomDomainConfig = {
  name: string
  certificateId: string
  bindingType: 'Disabled' | 'SniEnabled'
}

@description('Complete approved proxy custom-domain bindings. Leave empty only when no live custom domains exist; the deployment helper blocks unsafe omissions.')
param customDomains proxyCustomDomainConfig[] = []

param apimResourceGroup string
param apimName string
param apimPrivateIp string
param apimGatewayHost string
param proxyApiPath string = 'proxy'
param proxyImage string

@description('Optional existing ACR name. Empty uses anonymous pulls; otherwise uses a dedicated pull identity. configureAcrPullRole controls whether the registry-scoped grant is deployed or already administrator-managed.')
param acrName string = ''

@description('Resource group of the existing ACR and the new image-pull identity.')
param acrResourceGroup string = proxyResourceGroup

@minLength(3)
@maxLength(128)
param imagePullIdentityName string = 'id-byok-proxy-pull'

@description('False when an administrator has already granted registry-scoped AcrPull to the dedicated pull identity. The app deployment then makes no RBAC writes.')
param configureAcrPullRole bool = true

@minValue(1)
@maxValue(10)
param maxReplicas int = 3

@description('False reuses existingApiName without changing its owner/state. True creates the dedicated byok-proxy API.')
param configureApim bool = false

@description('Existing API resource name when configureApim=false. Its path must match proxyApiPath and its admission must pass the deployment helper checks.')
@minLength(1)
@maxLength(256)
param existingApiName string = 'byok-proxy'

@description('Opt in to a private DNS zone for the existing internal environment domain, a wildcard ingress record, and a non-registering link to the environment VNet. Leave false for customer-managed DNS.')
param configurePrivateDns bool = false

@description('Required with configureApim=true.')
param existingBackendName string = ''

@secure()
param foundryApiKey string = ''

@description('APIM-to-Foundry authentication only, used when configureApim=true. This grants no APIM or Foundry access to the proxy.')
@allowed(['apiKey', 'managedIdentity'])
param foundryAuthMode string = 'apiKey'

param apiVersion string = '2025-04-01-preview'
param existingProductName string = ''
param additionalProductNames array = []
param autoRouteSentinel string = ''
param autoRouteMiniDeployment string = ''
param autoRouteFullDeployment string = ''
param autoRouteLengthThreshold int = 500
param autoRouteAmbiguousBand int = 200
param appInsightsName string = ''
param appInsightsResourceGroup string = ''

resource environment 'Microsoft.App/managedEnvironments@2024-10-02-preview' existing = {
  name: environmentName
  scope: resourceGroup(environmentResourceGroup)
}

var approvedPrivateEndpoints = filter(environment.properties.?privateEndpointConnections ?? [], connection => connection.properties.?privateLinkServiceConnectionState.?status == 'Approved' && connection.properties.?provisioningState == 'Succeeded')
var privateEnvironmentValidated = !empty(environment.properties.?vnetConfiguration.?infrastructureSubnetId) && (environmentIngressMode == 'internal'
  ? environment.properties.?vnetConfiguration.?internal == true
  : environment.properties.?vnetConfiguration.?internal == false && environment.properties.?publicNetworkAccess == 'Disabled' && !empty(approvedPrivateEndpoints) && !configurePrivateDns)

module privateDns 'modules/proxy-private-dns.bicep' = if (configurePrivateDns) {
  name: 'byok-proxy-private-dns'
  scope: resourceGroup(proxyResourceGroup)
  params: {
    domainName: environment.properties.defaultDomain
    ingressIp: environment.properties.staticIp
    vnetId: split(environment.properties.vnetConfiguration.infrastructureSubnetId, '/subnets/')[0]
    linkName: '${proxyAppName}-vnet'
    privateEnvironmentValidated: any(environment.properties.?vnetConfiguration.?internal == true && !empty(environment.properties.?vnetConfiguration.?infrastructureSubnetId))
  }
}

module proxyApim 'modules/proxy-apim.bicep' = if (configureApim) {
  name: 'proxy-apim'
  scope: resourceGroup(apimResourceGroup)
  params: {
    apimName: apimName
    callerAuthPreparation: callerAuthPreparation
    callerAuthRollout: callerAuthRollout
    bootstrapCallerCutoffState: bootstrapCallerCutoffState
    callerJwtTiering: callerJwtTiering
    productTiers: productTiers
    entraTenantId: entraTenantId
    apiAudience: apiAudience
    requiredScope: requiredScope
    existingBackendOrigin: existingBackendOrigin
    responseOwnerKey: responseOwnerKey
    responseOwnerPreviousKey: responseOwnerPreviousKey
    jwtDefaultCallsPerMinute: jwtDefaultCallsPerMinute
    jwtDefaultTokensPerMinute: jwtDefaultTokensPerMinute
    jwtDefaultMonthlyCallQuota: jwtDefaultMonthlyCallQuota
    existingBackendName: existingBackendName
    foundryApiKey: foundryApiKey
    foundryAuthMode: foundryAuthMode
    apiVersion: apiVersion
    proxyApiPath: proxyApiPath
    existingProductName: existingProductName
    additionalProductNames: additionalProductNames
    autoRouteSentinel: autoRouteSentinel
    autoRouteMiniDeployment: autoRouteMiniDeployment
    autoRouteFullDeployment: autoRouteFullDeployment
    autoRouteLengthThreshold: autoRouteLengthThreshold
    autoRouteAmbiguousBand: autoRouteAmbiguousBand
    appInsightsName: appInsightsName
    appInsightsResourceGroup: appInsightsResourceGroup
  }
}

module imagePull 'modules/proxy-acr-pull.bicep' = if (!empty(acrName)) {
  name: 'byok-proxy-image-pull'
  scope: resourceGroup(acrResourceGroup)
  params: {
    location: location
    identityName: imagePullIdentityName
    acrName: acrName
    configureAcrPullRole: configureAcrPullRole
  }
}

module proxy 'modules/proxy-containerapp.bicep' = {
  name: 'byok-proxy-containerapp'
  scope: resourceGroup(proxyResourceGroup)
  params: {
    location: location
    proxyAppName: proxyAppName
    environmentName: environmentName
    environmentResourceGroup: environmentResourceGroup
    privateEnvironmentValidated: any(privateEnvironmentValidated)
    proxyImage: proxyImage
    acrLoginServer: empty(acrName) ? '' : imagePull!.outputs.acrLoginServer
    imagePullIdentityId: empty(acrName) ? '' : imagePull!.outputs.identityId
    apimPrivateIp: apimPrivateIp
    apimGatewayHost: apimGatewayHost
    proxyApiPath: proxyApiPath
    customDomains: customDomains
    maxReplicas: maxReplicas
  }
  dependsOn: [proxyApim]
}

output clientBaseUrl string = proxy.outputs.clientBaseUrl
output upstreamApiName string = configureApim ? 'byok-proxy' : existingApiName
output imagePullIdentityId string = empty(acrName) ? '' : imagePull!.outputs.identityId
