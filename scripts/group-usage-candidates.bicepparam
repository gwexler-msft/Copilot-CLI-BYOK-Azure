using none

import { addGroupUsageTelemetry } from '../infra/modules/apim-group-usage.bicep'

var inputs = loadJsonContent(readEnvironmentVariable('BYOK_GROUP_USAGE_BASELINES'))
param candidates = map(inputs.baselines, baseline => {
  apiName: baseline.apiName
  policy: addGroupUsageTelemetry(baseline.policy, true)
})
