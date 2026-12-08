targetScope = 'resourceGroup'

@minLength(2)
@maxLength(16)
param namePrefix string
param location string = resourceGroup().location
@description('Reviewed private registry image reference including @sha256 digest.')
param jobImage string
param managedEnvironmentResourceId string
param registryResourceId string
param workspaceResourceId string
@allowed(['ContainerAppConsoleLogs_CL'])
param jobLogSchema string
@minLength(1)
@maxLength(32)
param scopeAlias string
@minLength(64)
@maxLength(64)
param configurationSha256 string
@secure()
param configurationBase64 string
@secure()
param catalogBase64 string
@secure()
param pricingBase64 string
@minValue(0)
@maxValue(240)
param ingestionLagMinutes int = 30
@minValue(15)
@maxValue(180)
param completionDeadlineMinutes int = 60
@minLength(10)
@maxLength(10)
param firstBusinessDate string
@allowed(['Disabled', 'Manual', 'Scheduled'])
param jobMode string = 'Disabled'
param mailSendingEnabled bool = false
param healthMonitoringEnabled bool = false
@description('Separately approved switch for creating the reviewed workload, registry, and health RBAC assignments. Default off for pre-RBAC readiness deployments.')
param grantRbacAccess bool = false
param healthActionGroupName string = ''
param healthActionGroupResourceGroup string = resourceGroup().name
param tags object = {}

var jobName = take('${namePrefix}-report-job', 32)
var registryParts = split(registryResourceId, '/')
var workspaceParts = split(workspaceResourceId, '/')
var active = jobMode != 'Disabled'
var mailActive = active && mailSendingEnabled

resource workloadIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: '${namePrefix}-report-mail'
  location: location
  tags: tags
}
resource healthIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: '${namePrefix}-report-health'
  location: location
  tags: tags
}
resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  scope: resourceGroup(registryParts[2], registryParts[4])
  name: last(registryParts)
}
module roles 'modules/group-notification-roles.bicep' = {
  name: '${namePrefix}-report-roles'
  scope: subscription()
  params: { namePrefix: namePrefix, roleNamespace: '${resourceGroup().id}/${namePrefix}' }
}
module registryAccess 'modules/group-notification-external-access.bicep' = if (grantRbacAccess) {
  name: '${namePrefix}-registry-access'
  scope: resourceGroup(registryParts[2], registryParts[4])
  params: { resourceKind: 'registry', resourceName: last(registryParts), principalId: workloadIdentity.properties.principalId, queryRoleDefinitionId: roles.outputs.queryRoleId }
}
module workspaceAccess 'modules/group-notification-external-access.bicep' = if (grantRbacAccess) {
  name: '${namePrefix}-query-access'
  scope: resourceGroup(workspaceParts[2], workspaceParts[4])
  params: { resourceKind: 'workspace', resourceName: last(workspaceParts), principalId: workloadIdentity.properties.principalId, queryRoleDefinitionId: roles.outputs.queryRoleId }
}
module healthWorkspaceAccess 'modules/group-notification-external-access.bicep' = if (grantRbacAccess) {
  name: '${namePrefix}-health-query-access'
  scope: resourceGroup(workspaceParts[2], workspaceParts[4])
  params: { resourceKind: 'workspace', resourceName: last(workspaceParts), principalId: healthIdentity.properties.principalId, queryRoleDefinitionId: roles.outputs.healthQueryRoleId }
}

resource job 'Microsoft.App/jobs@2025-01-01' = {
  name: jobName
  location: location
  tags: tags
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${workloadIdentity.id}': {} } }
  properties: {
    environmentId: managedEnvironmentResourceId
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: jobMode == 'Scheduled' ? 'Schedule' : 'Manual'
      replicaTimeout: 10800
      replicaRetryLimit: 0
      manualTriggerConfig: jobMode == 'Scheduled' ? null : { parallelism: 1, replicaCompletionCount: 1 }
      scheduleTriggerConfig: jobMode == 'Scheduled' ? { cronExpression: '0 12,13 * * *', parallelism: 1, replicaCompletionCount: 1 } : null
      registries: [{ server: registry.properties.loginServer, identity: workloadIdentity.id }]
      secrets: [
        { name: 'report-configuration', value: configurationBase64 }
        { name: 'report-catalog', value: catalogBase64 }
        { name: 'report-pricing', value: pricingBase64 }
      ]
    }
    template: {
      containers: [{
        name: 'notification'
        image: jobImage
        command: ['pwsh']
        args: ['-NoLogo', '-NoProfile', '-NonInteractive', '-File', '/opt/worker/scripts/run-apim-group-notification-job.ps1']
        resources: { cpu: json('0.5'), memory: '1Gi' }
        env: [
          { name: 'REPORT_CLOUD', value: 'AzureUSGovernment' }
          { name: 'AZURE_SUBSCRIPTION_ID', value: subscription().subscriptionId }
          { name: 'AZURE_CLIENT_ID', value: workloadIdentity.properties.clientId }
          { name: 'REPORT_SCOPE_ALIAS', value: scopeAlias }
          { name: 'REPORT_JOB_RESOURCE_ID', value: resourceId('Microsoft.App/jobs', jobName) }
          { name: 'REPORT_CONFIG_SHA256', value: configurationSha256 }
          { name: 'REPORT_IMAGE_DIGEST', value: last(split(jobImage, '@')) }
          { name: 'REPORT_JOB_ENABLED', value: string(active) }
          { name: 'REPORT_MAIL_ENABLED', value: string(mailActive) }
          { name: 'REPORT_LAG_MINUTES', value: string(ingestionLagMinutes) }
          { name: 'REPORT_DEADLINE_MINUTES', value: string(completionDeadlineMinutes) }
          { name: 'REPORT_FIRST_BUSINESS_DATE', value: firstBusinessDate }
          { name: 'REPORT_CONFIGURATION_BASE64', secretRef: 'report-configuration' }
          { name: 'REPORT_CATALOG_BASE64', secretRef: 'report-catalog' }
          { name: 'REPORT_PRICING_BASE64', secretRef: 'report-pricing' }
        ]
      }]
    }
  }
  dependsOn: [registryAccess, workspaceAccess]
}

module health 'modules/group-notification-health.bicep' = {
  name: '${namePrefix}-report-health'
  params: {
    location: location
    workspaceResourceId: workspaceResourceId
    jobResourceId: job.id
    managedEnvironmentResourceId: managedEnvironmentResourceId
    jobImage: jobImage
    queryIdentityResourceId: healthIdentity.id
    jobLogSchema: jobLogSchema
    scopeAlias: scopeAlias
    completionDeadlineMinutes: completionDeadlineMinutes
    firstBusinessDate: firstBusinessDate
    mailSendingEnabled: mailActive
    actionGroupName: healthActionGroupName
    actionGroupResourceGroup: healthActionGroupResourceGroup
    enabled: active && healthMonitoringEnabled
    alertName: '${namePrefix}-report-health'
    tags: tags
  }
  dependsOn: [healthWorkspaceAccess]
}

output jobResourceId string = job.id
output workloadIdentityResourceId string = workloadIdentity.id
output healthIdentityResourceId string = healthIdentity.id
output healthRoutingReady bool = health.outputs.routingReady
output healthRulesEnabled bool = health.outputs.rulesEnabled
