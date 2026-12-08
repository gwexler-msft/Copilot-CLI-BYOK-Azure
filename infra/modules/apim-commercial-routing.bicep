param apimName string

@description('Resource IDs of existing routing named values; orders fragment creation after their deployment.')
param namedValueIds array = []

@export()
var commercialRoutingPolicy string = loadTextContent('../../policies/fragments/byok-commercial-backend-credential.xml')

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource fragment 'Microsoft.ApiManagement/service/policyFragments@2024-05-01' = {
  parent: apim
  name: 'byok-commercial-backend-credential'
  properties: {
    description: 'Shared commercial Foundry credential and backend selection. Requires commercial model selection and a caller-stripped request.'
    format: 'xml'
    value: commercialRoutingPolicy
  }
}

output fragmentIds array = [fragment.id]
output namedValueDependency array = namedValueIds
