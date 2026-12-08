using none

import { configureCallerMonthlyQuotas, projectCallerTierCatalog, renderCallerLimits, renderCallerTierConfiguration } from '../infra/modules/apim-caller-auth.bicep'
import { renderNativeProductPolicy } from '../infra/modules/apim-products.bicep'

var inputs = loadJsonContent(readEnvironmentVariable('BYOK_TIER_CONSISTENCY_INPUTS'))
var caller = inputs.caller
var tiers = projectCallerTierCatalog(inputs.catalog, caller.jwtTiering)

param nativePolicies = map(inputs.catalog, tier => {
  name: tier.name
  displayName: tier.displayName
  policy: renderNativeProductPolicy(tier)
})
param projectedCatalog = tiers
param callerConfiguration = renderCallerTierConfiguration(caller.jwtTiering, tiers)
param callerPolicy = replace(renderCallerLimits(caller.jwtTiering, configureCallerMonthlyQuotas(tiers, true)), '{{', '{{${caller.resourcePrefix}')
