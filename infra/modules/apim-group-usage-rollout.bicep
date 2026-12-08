targetScope = 'resourceGroup'

import { addGroupUsageTelemetry } from './apim-group-usage.bicep'

param apimName string

@sealed()
type policyBaseline = {
  apiName: string
  policy: string
}

@minLength(1)
@maxLength(2)
@description('Reviewed encoded XML snapshots of existing OpenAI API policies. Capture exact ETags separately; never deploy over a changed baseline.')
param baselines policyBaseline[]

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource apis 'Microsoft.ApiManagement/service/apis@2024-05-01' existing = [for baseline in baselines: {
  parent: apim
  name: baseline.apiName
}]

@batchSize(1)
resource policies 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = [for (baseline, index) in baselines: {
  parent: apis[index]
  name: 'policy'
  properties: {
    format: 'xml'
    value: addGroupUsageTelemetry(baseline.policy, true)
  }
}]
