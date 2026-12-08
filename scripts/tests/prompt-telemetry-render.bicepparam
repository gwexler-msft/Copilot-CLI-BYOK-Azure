using none

import { addPromptTelemetry, renderPromptPreparation, promptDispatchXml, promptDispatchedXml, promptAcceptedXml } from '../../infra/modules/apim-prompt-telemetry.bicep'
import { sharedInferenceTemplate } from '../../infra/modules/apim-foundry-api.bicep'
import { addGroupUsageTelemetry } from '../../infra/modules/apim-group-usage.bicep'

var catalog = loadJsonContent('../../infra/apim-tier-catalog.example.json')
var tiers = map(catalog, tier => string(tier.name))
param preparation = renderPromptPreparation(tiers)
param dispatch = promptDispatchXml
param dispatched = promptDispatchedXml
param accepted = promptAcceptedXml
param tierNames = tiers
param consumers = map([
  { name: 'native', policy: loadTextContent('../../policies/byok-foundry-policy-subkey.xml') }
  { name: 'jwt', policy: loadTextContent('../../policies/byok-foundry-policy.xml') }
  { name: 'shared', policy: sharedInferenceTemplate }
  { name: 'shared-group-usage', policy: addGroupUsageTelemetry(sharedInferenceTemplate, false) }
], consumer => {
  name: consumer.name
  before: consumer.policy
  after: addPromptTelemetry(consumer.policy, false, tiers)
})
