import { groupMonthlyWarningThresholds, groupMonthlyWarningMetricName } from './apim-group-quota-responses.bicep'

param location string
param workspaceResourceId string
param applicationInsightsResourceId string
param appRoleName string
param actionGroupName string
param alertNamePrefix string = 'alert-byok-group-monthly'

@description('Enable only after approved recipients are configured. An empty or disabled action group keeps all three rules disabled.')
param enabled bool = false

param tags object = {}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' existing = {
  name: actionGroupName
}

var receiverCount = length(concat(
  actionGroup.properties.?emailReceivers ?? [],
  actionGroup.properties.?smsReceivers ?? [],
  actionGroup.properties.?webhookReceivers ?? [],
  actionGroup.properties.?eventHubReceivers ?? [],
  actionGroup.properties.?itsmReceivers ?? [],
  actionGroup.properties.?azureAppPushReceivers ?? [],
  actionGroup.properties.?automationRunbookReceivers ?? [],
  actionGroup.properties.?voiceReceivers ?? [],
  actionGroup.properties.?logicAppReceivers ?? [],
  actionGroup.properties.?azureFunctionReceivers ?? [],
  actionGroup.properties.?armRoleReceivers ?? []
))
var receiversReady = actionGroup.properties.enabled && receiverCount > 0
var rulesEnabled = enabled && receiversReady

func kustoString(value string) string => '@\'${replace(value, '\'', '\'\'')}\''

var queryTemplate = '''
AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_APIM_ROLE__
| where Name == __BYOK_WARNING_METRIC__
| extend Group = tostring(Properties["group"]),
         QuotaPeriod = tostring(Properties["quota_period"]),
         ObservedThreshold = toint(Properties["threshold_percent"]),
         TokenLimit = tostring(Properties["token_limit"])
| where QuotaPeriod == format_datetime(now(), "yyyy-MM")
| where ObservedThreshold in (__BYOK_ALLOWED_THRESHOLDS__)
| where isnotempty(Group) and tolong(TokenLimit) > 0
| summarize ObservedThreshold = max(ObservedThreshold), LastSeenUtc = max(TimeGenerated) by Group, QuotaPeriod, TokenLimit
| where ObservedThreshold >= __BYOK_THRESHOLD__
| extend WarningEvents = 1
'''
var scopedQuery = replace(replace(replace(replace(queryTemplate, '__BYOK_INSIGHTS_ID__', kustoString(applicationInsightsResourceId)), '__BYOK_APIM_ROLE__', kustoString(appRoleName)), '__BYOK_WARNING_METRIC__', kustoString(groupMonthlyWarningMetricName)), '__BYOK_ALLOWED_THRESHOLDS__', join(map(groupMonthlyWarningThresholds, threshold => string(threshold)), ', '))

resource alerts 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = [for threshold in groupMonthlyWarningThresholds: {
  name: '${alertNamePrefix}-${threshold}'
  location: location
  kind: 'LogAlert'
  tags: tags
  properties: {
    displayName: 'BYOK monthly group token allowance ${threshold}% warning'
    description: 'Combined native/JWT group token telemetry reached at least ${threshold}% of the single configured UTC calendar-month allowance. Not billed spend. The incident remains until manually resolved; quota-period dimensions separate later months.'
    enabled: rulesEnabled
    severity: 2
    scopes: [workspaceResourceId]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    autoMitigate: false
    skipQueryValidation: false
    criteria: {
      allOf: [{
        query: replace(scopedQuery, '__BYOK_THRESHOLD__', string(threshold))
        timeAggregation: 'Total'
        metricMeasureColumn: 'WarningEvents'
        operator: 'GreaterThan'
        threshold: 0
        dimensions: [
          { name: 'Group', operator: 'Include', values: ['*'] }
          { name: 'QuotaPeriod', operator: 'Include', values: ['*'] }
          { name: 'TokenLimit', operator: 'Include', values: ['*'] }
        ]
        failingPeriods: {
          numberOfEvaluationPeriods: 1
          minFailingPeriodsToAlert: 1
        }
      }]
    }
    actions: {
      actionGroups: [actionGroup.id]
      customProperties: {
        warningThresholdPercent: string(threshold)
        usageBasis: 'Combined native/JWT reconciled token telemetry, not invoice spend'
        period: 'UTC calendar month'
notificationSemantics: 'One incident per group/period/allowance; manual resolution, new quota period dimensions create a new incident'
      }
    }
  }
}]

output actionGroupId string = actionGroup.id
output notificationDeliveryReady bool = receiversReady
output alertRulesEnabled bool = rulesEnabled
output alertRuleIds array = [for (_, index) in groupMonthlyWarningThresholds: alerts[index].id]
