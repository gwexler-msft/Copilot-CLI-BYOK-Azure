using './modules/apim-group-quota-alerts.bicep'

param location = 'usgovvirginia'
param workspaceResourceId = readEnvironmentVariable('BYOK_GROUP_WARNINGS_WORKSPACE_RESOURCE_ID')
param applicationInsightsResourceId = readEnvironmentVariable('BYOK_GROUP_WARNINGS_APPINSIGHTS_RESOURCE_ID')
param appRoleName = readEnvironmentVariable('BYOK_GROUP_WARNINGS_APIM_ROLE_NAME')
param actionGroupName = 'ag-byok-group-quota-prod'
// Enable through a reviewed deployment after customer admins configure approved receivers.
param enabled = false
param tags = {
  purpose: 'byok-group-monthly-quota-warnings'
}
