param location string
param workspaceResourceId string
param jobResourceId string
param managedEnvironmentResourceId string
param jobImage string
param queryIdentityResourceId string
@allowed(['ContainerAppConsoleLogs_CL'])
param jobLogSchema string
param scopeAlias string
@minValue(15)
@maxValue(180)
param completionDeadlineMinutes int = 60
param firstBusinessDate string
param mailSendingEnabled bool = false
param actionGroupName string = ''
param actionGroupResourceGroup string = resourceGroup().name
param enabled bool = false
param alertName string
param tags object = {}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' existing = if (!empty(actionGroupName)) {
  scope: resourceGroup(actionGroupResourceGroup)
  name: actionGroupName
}

var receiverCount = empty(actionGroupName) ? 0 : length(concat(
  actionGroup!.properties.?emailReceivers ?? [],
  actionGroup!.properties.?smsReceivers ?? [],
  actionGroup!.properties.?webhookReceivers ?? [],
  actionGroup!.properties.?eventHubReceivers ?? [],
  actionGroup!.properties.?itsmReceivers ?? [],
  actionGroup!.properties.?azureAppPushReceivers ?? [],
  actionGroup!.properties.?automationRunbookReceivers ?? [],
  actionGroup!.properties.?voiceReceivers ?? [],
  actionGroup!.properties.?logicAppReceivers ?? [],
  actionGroup!.properties.?azureFunctionReceivers ?? [],
  actionGroup!.properties.?armRoleReceivers ?? []
))
var routingReady = empty(actionGroupName) ? false : actionGroup!.properties.enabled && receiverCount > 0
var query = replace(replace(replace(replace(replace(replace(replace(replace(
  loadTextContent('../../monitoring/kql/group-notification-health.kql'),
  '__DEADLINE_MINUTES__', string(completionDeadlineMinutes)),
  '__SCOPE_ALIAS_JSON__', string([scopeAlias])),
  '__JOB_RESOURCE_JSON__', string([jobResourceId])),
  '__ENVIRONMENT_RESOURCE_JSON__', string([managedEnvironmentResourceId])),
  '__JOB_IMAGE_JSON__', string([jobImage])),
  '__LOG_SCHEMA_JSON__', string([jobLogSchema])),
  '__EXPECTED_OUTCOME_JSON__', string([mailSendingEnabled ? 'MailAccepted' : 'ReportReadyMailDisabled'])),
  '__FIRST_DATE_JSON__', string([firstBusinessDate]))

resource health 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = {
  name: alertName
  location: location
  kind: 'LogAlert'
  tags: tags
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${queryIdentityResourceId}': {} } }
  properties: {
    displayName: 'Group reporting or mail-submission health failure'
    description: 'Independent daily deadline/explicit-failure probe using single-job console events correlated to native job/execution metadata. Accepted mail is not proof of receipt.'
    enabled: enabled && routingReady
    severity: 2
    scopes: [workspaceResourceId]
    evaluationFrequency: 'PT5M'
    windowSize: 'P2D'
    autoMitigate: true
    skipQueryValidation: false
    criteria: {
      allOf: [{
        query: query
        timeAggregation: 'Count'
        operator: 'GreaterThan'
        threshold: 0
        dimensions: [
          { name: 'ScopeAlias', operator: 'Include', values: ['*'] }
          { name: 'BusinessDate', operator: 'Include', values: ['*'] }
        ]
        failingPeriods: { numberOfEvaluationPeriods: 1, minFailingPeriodsToAlert: 1 }
      }]
    }
    actions: {
      actionGroups: empty(actionGroupName) ? [] : [actionGroup!.id]
      customProperties: { capability: 'group-report-health', semantics: 'Submission/operational health, not inbox delivery or quota depletion' }
    }
  }
}

output routingReady bool = routingReady
output rulesEnabled bool = enabled && routingReady
