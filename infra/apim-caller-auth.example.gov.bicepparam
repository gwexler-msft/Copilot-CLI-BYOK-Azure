using './modules/apim-caller-auth.bicep'

import { projectCallerTierCatalog } from './modules/apim-caller-auth.bicep'

// Reuse the workflows' customer trust input; activation and tier policy remain versioned here.
var preparation = json(readEnvironmentVariable('BYOK_CALLER_AUTH_PREPARATION'))
var tenantId = readEnvironmentVariable('ENTRA_TENANT_ID')
var products = loadJsonContent('./apim-tier-catalog.example.json')
var legacyMappings = [
  { claimValue: 'BYOK.Standard', tier: 'byok-standard' }
  { claimValue: 'BYOK.Power', tier: 'byok-power' }
]
var groupMappings = map(filter(products, tier => startsWith(tier.name, 'byok-group-')), tier => {
  claimValue: tier.displayName
  tier: tier.name
})
var defaultTiering = {
  entra: { enabled: true, mappings: concat(legacyMappings, groupMappings) }
  okta: { enabled: true, claimName: 'byok_tier', mappings: concat(legacyMappings, groupMappings) }
}
var tieringInput = readEnvironmentVariable('BYOK_CALLER_JWT_TIERING', '')
var tiering = json(empty(tieringInput) ? string(defaultTiering) : tieringInput)

param apimName = readEnvironmentVariable('APIM_NAME')
param resourcePrefix = ''
param callerLimitsOnly = bool(readEnvironmentVariable('BYOK_CALLER_LIMITS_ONLY', 'false'))
param monthlyGroupQuotasEnabled = bool(readEnvironmentVariable('BYOK_CALLER_MONTHLY_GROUP_QUOTAS_ENABLED', 'true'))
param keyEnabled = true
param entraLoginHost = 'login.microsoftonline.us'
param entraTrust = {
  enabled: true
  tenantId: tenantId
  issuer: 'https://login.microsoftonline.us/${tenantId}/v2.0'
  clientIds: preparation.entraClientIds
}
param oktaTrust = {
  enabled: true
  issuer: preparation.oktaTrust.issuer
  openIdConfigUrl: preparation.oktaTrust.openIdConfigUrl
  audience: preparation.oktaTrust.audience
  requiredScope: 'cli.invoke'
  clientIds: preparation.oktaTrust.clientIds
}
param jwtProductId = 'byok-jwt'
param namedValueIds = []
param jwtTiering = tiering
param tierCatalog = projectCallerTierCatalog(products, tiering)
