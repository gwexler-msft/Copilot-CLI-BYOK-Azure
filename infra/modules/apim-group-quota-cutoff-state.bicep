param apimName string
param enabled bool = false
param resourcePrefix string = ''

var stateDefinitions = [
  { name: '${resourcePrefix}byok-group-monthly-cutoff-native-state', initialState: '{"version":1,"period":"disabled","pool_surface":"native","blocked":[],"warnings":[]}' }
  { name: '${resourcePrefix}byok-group-monthly-cutoff-jwt-state', initialState: '{"version":1,"period":"disabled","pool_surface":"jwt","blocked":[],"warnings":[]}' }
]

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource cutoffStates 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = [for state in stateDefinitions: if (enabled) {
  parent: apim
  #disable-next-line BCP416
  name: state.name
  properties: {
    displayName: state.name
    value: base64(state.initialState)
    secret: false
  }
}]

var stateNamedValueResourceIds = [for (_, index) in stateDefinitions: cutoffStates[index].id]
output stateNamedValueResourceIds array = enabled ? stateNamedValueResourceIds : []
output stateNamedValueNames array = map(stateDefinitions, state => state.name)
