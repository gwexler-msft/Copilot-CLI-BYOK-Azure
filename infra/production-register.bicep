targetScope = 'resourceGroup'

import { acrAgentPoolConfig } from './modules/acr-agent-pool-types.bicep'

param location string
param envName string
param namePrefix string = 'byok'
param apimName string
param apimGatewayUrl string
param intelliJProxyUrl string = ''
param logAnalyticsName string
param entraTenantId string
param cloudEnv string = 'AzureUSGovernment'
param entraLoginHost string = 'login.microsoftonline.us'
param infrastructureSubnetResourceId string
param peSubnetResourceId string
param adminGroupId string = ''
param powerGroupId string = ''
param deployerPrincipalId string = ''
param deployRbac bool = true
@description('Optional private standard-tier pool: Disabled by default, legacy S1 modes remain supported, Standard modes require S1/S2/S3, Create allocates one initial agent, Idle preserves an existing zero-agent pool.')
param agentPoolConfig acrAgentPoolConfig = {
  mode: 'Disabled'
}
param registerImage string = 'mcr.microsoft.com/dotnet/samples:aspnetapp'
param easyAuthClientId string = ''
#disable-next-line secure-secrets-in-params
param easyAuthSecretKeyVaultUri string = ''

var suffix = take(uniqueString(resourceGroup().id, 'register'), 6)

module registerRole 'modules/apim-register-role.bicep' = {
  name: 'production-register-role'
  params: {
    namePrefix: namePrefix
    envName: envName
    suffix: suffix
    location: location
    apimName: apimName
    deployRbac: deployRbac
  }
}

module registerKv 'modules/register-kv.bicep' = {
  name: 'production-register-kv'
  params: {
    envName: envName
    suffix: suffix
    location: location
    tenantId: entraTenantId
    registerUamiPrincipalId: deployRbac ? registerRole.outputs.uamiPrincipalId : ''
    deployerPrincipalId: deployerPrincipalId
    deployRbac: deployRbac
    privateNetworking: true
    deployPrivateDns: false
    peSubnetId: peSubnetResourceId
  }
}

module registerAcr 'modules/register-acr.bicep' = {
  name: 'production-register-acr'
  params: {
    envName: envName
    suffix: suffix
    location: location
    registerUamiPrincipalId: deployRbac ? registerRole.outputs.uamiPrincipalId : ''
    deployRbac: deployRbac
    privateNetworking: true
    peSubnetId: peSubnetResourceId
    agentPoolConfig: agentPoolConfig
  }
}

module registerApp 'modules/register-app.bicep' = {
  name: 'production-register-app'
  params: {
    envName: envName
    suffix: suffix
    location: location
    logAnalyticsName: logAnalyticsName
    registerUamiId: registerRole.outputs.uamiId
    registerUamiClientId: registerRole.outputs.uamiClientId
    apimName: apimName
    apimGatewayUrl: apimGatewayUrl
    intelliJProxyUrl: intelliJProxyUrl
    cloudEnv: cloudEnv
    entraLoginHost: entraLoginHost
    entraTenantId: entraTenantId
    adminGroupId: adminGroupId
    powerGroupId: powerGroupId
    autoModelId: ''
    privateNetworking: true
    deployPrivateDns: false
    peSubnetId: peSubnetResourceId
    infrastructureSubnetId: infrastructureSubnetResourceId
    internalEnvironment: true
    easyAuthClientId: easyAuthClientId
    easyAuthSecretKeyVaultUri: easyAuthSecretKeyVaultUri
    registerImage: registerImage
    acrLoginServer: deployRbac ? registerAcr.outputs.loginServer : ''
  }
}

output registerAppUrl string = registerApp.outputs.appUrl
output registerAppFqdn string = registerApp.outputs.appFqdn
output registerEnvironmentDomain string = registerApp.outputs.environmentDomain
output registerEnvironmentStaticIp string = registerApp.outputs.environmentStaticIp
output registerPrivateEndpointId string = registerApp.outputs.privateEndpointId
output registerKeyVaultPrivateEndpointId string = registerKv.outputs.privateEndpointId
output registerKeyVaultName string = registerKv.outputs.vaultName
output registerKeyVaultUri string = registerKv.outputs.vaultUri
output registerEasyAuthSecretUri string = registerKv.outputs.easyAuthSecretUri
output registerUamiClientId string = registerRole.outputs.uamiClientId
output registerUamiPrincipalId string = registerRole.outputs.uamiPrincipalId
output registerUamiName string = registerRole.outputs.uamiName
output registerAppName string = registerApp.outputs.appName
output registerAcrName string = registerAcr.outputs.name
output registerAcrPrivateEndpointId string = registerAcr.outputs.privateEndpointId
output registerAcrAgentPoolResourceId string = registerAcr.outputs.agentPoolResourceId
output registerAcrAgentPoolRequestedCount int = registerAcr.outputs.agentPoolRequestedCount
output registerEasyAuthEnabled bool = registerApp.outputs.easyAuthEnabled
output AZURE_CONTAINER_REGISTRY_ENDPOINT string = registerAcr.outputs.loginServer
