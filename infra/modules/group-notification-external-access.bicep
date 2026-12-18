@allowed(['registry', 'workspace'])
param resourceKind string
param resourceName string
param principalId string
param queryRoleDefinitionId string

resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = if (resourceKind == 'registry') {
  name: resourceName
}
resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = if (resourceKind == 'workspace') {
  name: resourceName
}

resource pull 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (resourceKind == 'registry') {
  name: guid(registry!.id, principalId, 'group-report-acr-pull')
  scope: registry
  properties: {
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')
  }
}

resource query 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (resourceKind == 'workspace') {
  name: guid(workspace!.id, principalId, 'group-report-appmetrics-query')
  scope: workspace
  properties: {
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: queryRoleDefinitionId
  }
}
