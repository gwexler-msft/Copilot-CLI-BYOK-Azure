param apimName string
param enabled bool = false
param resourcePrefix string = ''

var stateDefinitions = [
  '${resourcePrefix}byok-group-monthly-caller-state'
  '${resourcePrefix}byok-group-monthly-native-caller-state'
]

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource callerCutoffStates 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = [for stateName in stateDefinitions: if (enabled) {
  parent: apim
  #disable-next-line BCP416
  name: stateName
  properties: {
    displayName: stateName
    value: base64('{"version":1,"period":"disabled","blocked":[]}')
    secret: false
  }
}]

var callerStateResourceIds = [for (_, index) in stateDefinitions: callerCutoffStates[index].id]
output callerStateNamedValueResourceIds array = enabled ? callerStateResourceIds : []
output callerStateNamedValueNames array = stateDefinitions
