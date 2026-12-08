using none

import { addGroupMonthlyQuotaResponses, groupMonthlyWarningStatementsXml, groupMonthlyErrorStatementsXml } from '../../infra/modules/apim-group-quota-responses.bicep'
import { sharedInferenceTemplate as foundry } from '../../infra/modules/apim-foundry-api.bicep'
import { sharedInferenceTemplate as aoai } from '../../infra/modules/apim-aoai-api.bicep'
import { standaloneInferenceTemplate as proxy } from '../../samples/byok-proxy/modules/proxy-apim.bicep'

var warningsRaw = replace(replace(groupMonthlyWarningStatementsXml, '&quot;', '"'), '&amp;', '&')
var errorRaw = replace(replace(groupMonthlyErrorStatementsXml, '&quot;', '"'), '&amp;', '&')

param consumers = map([
  { name: 'foundry-native', policy: loadTextContent('../../policies/byok-foundry-policy-subkey.xml'), wrapped: false }
  { name: 'foundry-jwt', policy: loadTextContent('../../policies/byok-foundry-policy.xml'), wrapped: false }
  { name: 'aoai-native', policy: loadTextContent('../../policies/byok-aoai-policy-subkey.xml'), wrapped: false }
  { name: 'aoai-jwt', policy: loadTextContent('../../policies/byok-aoai-policy.xml'), wrapped: false }
  { name: 'foundry-shared', policy: foundry, wrapped: true }
  { name: 'aoai-shared', policy: aoai, wrapped: true }
  { name: 'proxy-shared', policy: proxy, wrapped: true }
], consumer => {
  name: consumer.name
  before: replace(replace(consumer.policy, '${warningsRaw}\n', ''), '${errorRaw}\n', '')
  after: consumer.wrapped ? consumer.policy : addGroupMonthlyQuotaResponses(consumer.policy, false)
})
