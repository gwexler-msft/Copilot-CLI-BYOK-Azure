import { usageTierStatementXml } from './apim-group-usage.bicep'

var preparationTemplate = trim(replace(replace(loadTextContent('../../policies/fragments/byok-prompt-telemetry-prepare.xml'), '<fragment>', ''), '</fragment>', ''))

@export()
var promptDispatchXml = trim(replace(replace(loadTextContent('../../policies/fragments/byok-prompt-telemetry-dispatch.xml'), '<fragment>', ''), '</fragment>', ''))

@export()
var promptDispatchedXml = trim(replace(replace(loadTextContent('../../policies/fragments/byok-prompt-telemetry-dispatched.xml'), '<fragment>', ''), '</fragment>', ''))

@export()
var promptAcceptedXml = trim(replace(replace(loadTextContent('../../policies/fragments/byok-prompt-telemetry-accepted.xml'), '<fragment>', ''), '</fragment>', ''))

@export()
func renderPromptPreparation(tierNames string[]) string => replace(replace(preparationTemplate, '__BYOK_PROMPT_TIER_OBSERVER__', replace(usageTierStatementXml, 'byokUsageTier', 'byokPromptObservedTier')), '__BYOK_PROMPT_ALLOWED_TIERS__', base64(string(tierNames)))

func promptRaw(source string) string => replace(replace(replace(replace(source, '&quot;', '"'), '&lt;', '<'), '&gt;', '>'), '&amp;', '&')

@export()
func addPromptTelemetry(policy string, encodedXml bool, tierNames string[]) string => replace(replace(replace(replace(policy,
  '</inbound>', '${encodedXml ? renderPromptPreparation(tierNames) : promptRaw(renderPromptPreparation(tierNames))}\n</inbound>'),
  '<forward-request buffer-request-body="true" />', '${encodedXml ? promptDispatchXml : promptRaw(promptDispatchXml)}\n<forward-request buffer-request-body="true" />'),
  '<outbound>', '<outbound>\n${encodedXml ? promptDispatchedXml : promptRaw(promptDispatchedXml)}\n${encodedXml ? promptAcceptedXml : promptRaw(promptAcceptedXml)}'),
  '<on-error>', '<on-error>\n${encodedXml ? promptDispatchedXml : promptRaw(promptDispatchedXml)}')
