param apimName string

@description('Resource IDs of existing routing named values; orders fragment creation after their deployment.')
param namedValueIds array = []

@export()
var routingPolicy string = loadTextContent('../../policies/fragments/byok-auto-model-routing.xml')

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource fragment 'Microsoft.ApiManagement/service/policyFragments@2024-05-01' = {
  parent: apim
  name: 'byok-auto-model-routing'
  properties: {
    description: 'Shared auto-model selection. Requires deploymentName, developer identity and provider-specific classifier context.'
    format: 'xml'
    value: routingPolicy
  }
}

output fragmentIds array = [fragment.id]
output namedValueDependency array = namedValueIds
