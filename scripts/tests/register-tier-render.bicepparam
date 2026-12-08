using none

import { buildRegisterTierEnvironment } from '../../infra/modules/register-app.bicep'

var catalog = loadJsonContent('../../infra/apim-tier-catalog.example.json')
var groupProducts = filter(catalog, tier => startsWith(tier.name, 'byok-group-'))
var mappings = map(groupProducts, tier => {
  groupId: guid(tier.name)
  productId: tier.name
})
var legacyPowerGroupId = guid('legacy-power-group')

param selections = {
  legacyPowerGroupId: legacyPowerGroupId
  mappings: mappings
  legacy: buildRegisterTierEnvironment(legacyPowerGroupId, [])
  unconfigured: buildRegisterTierEnvironment('', [])
  expanded: buildRegisterTierEnvironment(legacyPowerGroupId, mappings)
}
