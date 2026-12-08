using none

import { configureCallerMonthlyQuotas, projectCallerTierCatalog, renderCallerLimits, renderCallerTierConfiguration } from '../../infra/modules/apim-caller-auth.bicep'
import { renderNativeProductPolicy } from '../../infra/modules/apim-products.bicep'
import { renderGroupMonthlyTokenQuota } from '../../infra/modules/apim-token-quotas.bicep'

var products = loadJsonContent('../../infra/apim-tier-catalog.example.json')
var jwtProducts = filter(products, tier => tier.name != 'byok-agentic')
var mappings = map(range(0, length(jwtProducts)), ordinal => {
  claimValue: 'Fixture.Tier.${ordinal}'
  tier: jwtProducts[ordinal].name
})
var tiering = {
  entra: { enabled: true, mappings: mappings }
  okta: { enabled: true, claimName: 'byok_tier', mappings: mappings }
}
var tiers = projectCallerTierCatalog(products, tiering)

param nativePolicies = map(products, tier => {
  name: tier.name
  policy: renderNativeProductPolicy(tier)
})
param jwtTiering = tiering
param jwtTiers = tiers
param jwtConfiguration = renderCallerTierConfiguration(tiering, tiers)
param jwtPolicy = renderCallerLimits(tiering, configureCallerMonthlyQuotas(tiers, true))
param canonicalUppercasePolicy = renderGroupMonthlyTokenQuota('BYOK-GROUP-ONE-STD', 90000000)
param commentSafePolicy = renderGroupMonthlyTokenQuota('BYOK-GROUP--EXAMPLE--PW', 90000000)

var legacyMappings = [
  { claimValue: 'BYOK.Standard', tier: 'byok-standard' }
  { claimValue: 'BYOK.Power', tier: 'byok-power' }
]
var stagedOktaTiering = {
  entra: { enabled: true, mappings: legacyMappings }
  okta: {
    enabled: true
    claimName: 'byok_tier'
    mappings: concat(legacyMappings, map(filter(products, tier => startsWith(tier.name, 'byok-group-')), tier => {
      claimValue: tier.displayName
      tier: tier.name
    }))
  }
}
var stagedOktaTiers = configureCallerMonthlyQuotas(projectCallerTierCatalog(products, stagedOktaTiering), false)
param stagedOktaConfiguration = stagedOktaTiering
param stagedOktaCatalog = stagedOktaTiers
param stagedOktaPolicy = renderCallerLimits(stagedOktaTiering, stagedOktaTiers)

var overrideProducts = map(products, tier => tier.name == 'byok-group-one-std' ? union(tier, { monthlyGroupTokenQuota: 80000000 }) : tier)
var overrideTiers = projectCallerTierCatalog(overrideProducts, tiering)
param overrideNativePolicy = renderNativeProductPolicy(first(filter(overrideProducts, tier => tier.name == 'byok-group-one-std'))!)
param overrideJwtPolicy = renderCallerLimits(tiering, overrideTiers)
param overrideJwtTiers = overrideTiers

var legacyNames = ['byok-standard', 'byok-power']
var uncappedLegacyProducts = map(products, tier => contains(legacyNames, tier.name) ? {
  name: tier.name
  displayName: tier.displayName
  description: tier.description
  callsPerMinute: tier.callsPerMinute
  tokensPerMinute: tier.tokensPerMinute
  monthlyCallQuota: tier.monthlyCallQuota
} : tier)
param uncappedLegacyNativePolicies = map(filter(uncappedLegacyProducts, tier => contains(legacyNames, tier.name)), tier => {
  name: tier.name
  policy: renderNativeProductPolicy(tier)
})
param uncappedLegacyJwtPolicy = renderCallerLimits(tiering, projectCallerTierCatalog(uncappedLegacyProducts, tiering))

var legacyOverrideProducts = map(products, tier => tier.name == 'byok-standard' ? union(tier, { monthlyGroupTokenQuota: 27000000 }) : tier)
param legacyOverrideNativePolicy = renderNativeProductPolicy(first(filter(legacyOverrideProducts, tier => tier.name == 'byok-standard'))!)
param legacyOverrideJwtPolicy = renderCallerLimits(tiering, projectCallerTierCatalog(legacyOverrideProducts, tiering))
