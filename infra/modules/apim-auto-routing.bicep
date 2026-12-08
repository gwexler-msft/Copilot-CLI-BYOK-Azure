param apimName string

@description('Pass the shared named-value IDs to create the routing fragment after its settings.')
param namedValueIds array = []

@export()
var autoRoutingPolicy string = loadTextContent('../../policies/fragments/byok-auto-route.xml')

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource routing 'Microsoft.ApiManagement/service/policyFragments@2024-05-01' = {
  parent: apim
  name: 'byok-auto-route'
  properties: {
    description: 'Shared sentinel model routing. Requires backend-specific classifier context from the inference policy.'
    format: 'xml'
    value: autoRoutingPolicy
  }
}

output fragmentId string = routing.id
output namedValueDependency array = namedValueIds
