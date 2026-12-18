targetScope = 'subscription'

param namePrefix string
param roleNamespace string
var displaySuffix = take(uniqueString(roleNamespace), 6)

resource query 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, roleNamespace, 'report-appmetrics-query-v1')
  properties: {
    roleName: '${namePrefix} AppMetrics query ${displaySuffix}'
    type: 'CustomRole'
    assignableScopes: [subscription().id]
    permissions: [{
      actions: ['Microsoft.OperationalInsights/workspaces/read', 'Microsoft.OperationalInsights/workspaces/query/AppMetrics/read']
      dataActions: []
    }]
  }
}
resource healthQuery 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, roleNamespace, 'report-job-health-query-v1')
  properties: {
    roleName: '${namePrefix} reporting job health query ${displaySuffix}'
    type: 'CustomRole'
    assignableScopes: [subscription().id]
    permissions: [{
      actions: [
        'Microsoft.OperationalInsights/workspaces/read'
        'Microsoft.OperationalInsights/workspaces/query/ContainerAppConsoleLogs_CL/read'
        'Microsoft.OperationalInsights/workspaces/query/ContainerAppSystemLogs_CL/read'
      ]
      dataActions: []
    }]
  }
}

output queryRoleId string = query.id
output healthQueryRoleId string = healthQuery.id
