using none

import { addGroupUsageTelemetry, usageTierStatementXml } from '../../infra/modules/apim-group-usage.bicep'
import { sharedInferenceTemplate as foundry } from '../../infra/modules/apim-foundry-api.bicep'
import { sharedInferenceTemplate as aoai } from '../../infra/modules/apim-aoai-api.bicep'

param resolver = usageTierStatementXml
param consumers = map([
  { name: 'foundry-native', policy: loadTextContent('../../policies/byok-foundry-policy-subkey.xml') }
  { name: 'foundry-jwt', policy: loadTextContent('../../policies/byok-foundry-policy.xml') }
  { name: 'aoai-native', policy: loadTextContent('../../policies/byok-aoai-policy-subkey.xml') }
  { name: 'aoai-jwt', policy: loadTextContent('../../policies/byok-aoai-policy.xml') }
  { name: 'foundry-shared', policy: foundry }
  { name: 'aoai-shared', policy: aoai }
], consumer => {
  name: consumer.name
  before: consumer.policy
  after: addGroupUsageTelemetry(consumer.policy, false)
})
