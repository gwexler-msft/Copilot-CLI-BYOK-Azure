using none

import { addPromptTelemetry, renderPromptPreparation, promptDispatchXml, promptAcceptedXml } from '../infra/modules/apim-prompt-telemetry.bicep'

var inputs = loadJsonContent(readEnvironmentVariable('BYOK_PROMPT_TELEMETRY_BASELINE'))
param policy = addPromptTelemetry(inputs.policy, true, inputs.tierNames)
param preparation = renderPromptPreparation(inputs.tierNames)
param dispatch = promptDispatchXml
param accepted = promptAcceptedXml
