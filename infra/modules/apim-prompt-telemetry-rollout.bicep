targetScope = 'resourceGroup'

import { addPromptTelemetry } from './apim-prompt-telemetry.bicep'

param apimName string
@description('Exact reviewed encoded-XML policy for the existing Foundry API; capture and condition on its ETag separately.')
param baseline string
@minLength(1)
@maxLength(50)
param tierNames string[]

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}
resource api 'Microsoft.ApiManagement/service/apis@2024-05-01' existing = {
  parent: apim
  name: 'copilot-byok-foundry'
}
resource policy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: api
  name: 'policy'
  properties: {
    format: 'xml'
    value: addPromptTelemetry(baseline, true, tierNames)
  }
}
