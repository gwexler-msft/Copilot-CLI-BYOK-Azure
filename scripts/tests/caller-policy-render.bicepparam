using none

import { sharedInferenceTemplate as foundryInference, sharedModelsTemplate, sharedModelsAuthentication, responsesItemTemplate } from '../../infra/modules/apim-foundry-api.bicep'
import { sharedInferenceTemplate as aoaiInference } from '../../infra/modules/apim-aoai-api.bicep'
import { standaloneInferenceTemplate, standaloneModelsTemplate, standaloneResponsesTemplate, standaloneOwnershipCredential } from '../../samples/byok-proxy/modules/proxy-apim.bicep'
import { defaultCallerJwtTiering, renderCallerLimits, renderCallerTierConfiguration, renderCallerTierLabel, renderCallerTierLiteral } from '../../infra/modules/apim-caller-auth.bicep'
import { groupCommentLabel } from '../../infra/modules/apim-token-quotas.bicep'
import { routingPolicy } from '../../infra/modules/apim-auto-model-routing.bicep'

param autoModelRoutingPolicy = routingPolicy

var tierCatalog = [
  { name: 'byok-standard', callsPerMinute: 60, tokensPerMinute: 100000, monthlyCallQuota: 50000 }
  { name: 'byok-power', callsPerMinute: 120, tokensPerMinute: 200000, monthlyCallQuota: 200000 }
]
var tierMappings = [
  { claimValue: 'Byok.Standard', tier: 'byok-standard' }
  { claimValue: 'Byok.Power', tier: 'byok-power' }
]
var tierConfigurations = {
  disabled: defaultCallerJwtTiering
  entra: { entra: { enabled: true, mappings: tierMappings }, okta: defaultCallerJwtTiering.okta }
  okta: { entra: defaultCallerJwtTiering.entra, okta: { enabled: true, claimName: 'byok_tier', mappings: tierMappings } }
  both: { entra: { enabled: true, mappings: tierMappings }, okta: { enabled: true, claimName: 'byok_tier', mappings: tierMappings } }
}
param callerTierLimits = [for entry in items(tierConfigurations): {
  name: entry.key
  configuration: renderCallerTierConfiguration(entry.value, tierCatalog)
  policy: renderCallerLimits(entry.value, tierCatalog)
}]

var maximumNamePadding = '----------------'
var maximumClaimPadding = 'r-------------r-'
var maximumCatalog = map(range(0, 40), ordinal => {
  name: 'a${maximumNamePadding}${maximumNamePadding}${maximumNamePadding}${maximumNamePadding}-------------${padLeft(ordinal, 2, '0')}'
  callsPerMinute: 2147483647
  tokensPerMinute: 2147483647
  monthlyCallQuota: 2147483647
  monthlyGroupTokenQuota: 2147483647
})
var maximumMappings = map(range(0, 40), ordinal => {
  claimValue: '${maximumClaimPadding}${maximumClaimPadding}${maximumClaimPadding}${maximumClaimPadding}${maximumClaimPadding}${maximumClaimPadding}${maximumClaimPadding}rrrrrrrrrrrrrr${padLeft(ordinal, 2, '0')}'
  tier: maximumCatalog[ordinal].name
})
param maximumCallerTierLimits = renderCallerLimits({
  entra: { enabled: true, mappings: maximumMappings }
  okta: { enabled: true, claimName: '${maximumClaimPadding}${maximumClaimPadding}${maximumClaimPadding}${maximumClaimPadding}', mappings: maximumMappings }
}, maximumCatalog)

param callerTierLiteralFixtures = map([
  'byok-group-other-pw'
  'quote"slash\\angle<>&[]'
  'x"); throw new Exception("injected"); //'
  'line\nreturn\rtab\tcontrol\u{1}'
  'unicode-\u{e9}-\u{85}-\u{2028}-\u{2029}-\u{fffe}-\u{ffff}'
  'comment--closing-->and<&'
], tierName => {
  name: tierName
  literal: renderCallerTierLiteral(tierName)
  commentLabel: groupCommentLabel(tierName)
})

var labelTiering = {
  entra: { enabled: true, mappings: [{ claimValue: 'Entra:Power', tier: 'byok-power' }] }
  okta: { enabled: true, claimName: 'byok_tier', mappings: [{ claimValue: 'Okta.Power', tier: 'byok-power' }] }
}
param callerTierLabelFixtures = {
  entraFirst: renderCallerTierLabel(labelTiering, 'byok-power')
  oktaOnly: renderCallerTierLabel({ entra: defaultCallerJwtTiering.entra, okta: labelTiering.okta }, 'byok-power')
  canonicalFallback: renderCallerTierLabel(labelTiering, 'byok-standard')
}

param policies = [
  { name: 'foundry-inference', format: 'rawxml', value: replace(foundryInference, '__NATIVE_SUBSCRIPTION_REQUIRED__', 'false') }
  { name: 'aoai-inference', format: 'rawxml', value: replace(aoaiInference, '__NATIVE_SUBSCRIPTION_REQUIRED__', 'false') }
  { name: 'foundry-models', format: 'xml', value: replace(sharedModelsTemplate, '__NATIVE_SUBSCRIPTION_REQUIRED__', 'false') }
  { name: 'responses-item', format: 'xml', value: replace(responsesItemTemplate, '__SHARED_AUTHENTICATION__', replace(sharedModelsAuthentication, '__NATIVE_SUBSCRIPTION_REQUIRED__', 'false')) }
]

param ownedResponsesPolicy = replace(responsesItemTemplate, '__SHARED_AUTHENTICATION__', replace(sharedModelsAuthentication, '__NATIVE_SUBSCRIPTION_REQUIRED__', 'true'))

param realResponsesInferencePolicy = replace(foundryInference, '__NATIVE_SUBSCRIPTION_REQUIRED__', 'true')
param realResponsesModelsPolicy = replace(sharedModelsTemplate, '__NATIVE_SUBSCRIPTION_REQUIRED__', 'true')

param standalone = {
  inference: standaloneInferenceTemplate
  models: standaloneModelsTemplate
  responses: standaloneResponsesTemplate
  backendCredential: standaloneOwnershipCredential
}
