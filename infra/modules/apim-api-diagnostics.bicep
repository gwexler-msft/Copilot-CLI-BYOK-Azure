param apimName string

@description('Resource IDs of existing named values; orders these fragments after named-value deployment.')
param namedValueIds array = []

var sourcePolicies = {
  'byok-reject-legacy-completions': loadTextContent('../../policies/fragments/byok-reject-legacy-completions.xml')
  'byok-adapt-legacy-completions-response': loadTextContent('../../policies/fragments/byok-adapt-legacy-completions-response.xml')
  'byok-backend-client-error-diagnostics': loadTextContent('../../policies/fragments/byok-backend-client-error-diagnostics.xml')
  'byok-client-disconnect-diagnostics': loadTextContent('../../policies/fragments/byok-client-disconnect-diagnostics.xml')
  'byok-caller-token-throttle-guidance': loadTextContent('../../policies/fragments/byok-caller-token-throttle-guidance.xml')
}

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

@batchSize(1)
resource fragments 'Microsoft.ApiManagement/service/policyFragments@2024-05-01' = [for policyName in items(sourcePolicies): {
  parent: apim
  name: policyName.key
  properties: {
    description: 'Shared API diagnostics and compatibility fragment.'
    format: 'xml'
    value: policyName.value
  }
}]

output fragmentIds array = [for (policyName, index) in items(sourcePolicies): fragments[index].id]
output namedValueDependency array = namedValueIds
