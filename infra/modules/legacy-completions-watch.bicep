param location string
param workspaceResourceId string
param actionGroupName string
param applicationInsightsResourceId string
param appRoleName string
param enabled bool = false
param reviewAfterUtc string
param tags object = {}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' existing = {
  name: actionGroupName
}

func kustoString(value string) string => '@\'${replace(value, '\'', '\'\'')}\''

var query = '''
let BackendFailures = AppMetrics
| where TimeGenerated > ago(10m)
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_APIM_ROLE__
| where Name == "copilot_byok_backend_client_error"
| extend FailureKind = "backend-client-error", Operation = tostring(Properties["operation"]),
         StatusCode = tostring(Properties["status_code"]), ErrorCode = tostring(Properties["error_code"]),
         Parameter = tostring(Properties["parameter"]), Model = tostring(Properties["model"])
| where Operation == "completions"
| where StatusCode in ("400", "404")
| project FailureKind, Operation, StatusCode, ErrorCode, Parameter, Model,
          EventCount = tolong(Sum), LastSeenUtc = TimeGenerated;
let GatewayFailures = AppRequests
| where TimeGenerated > ago(10m)
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_APIM_ROLE__
| where Name endswith "/completions" and ResultCode startswith "5"
| extend FailureKind = "gateway-or-adapter-5xx", Operation = "completions", StatusCode = tostring(ResultCode),
         ErrorCode = "gateway5xx", Parameter = "unknown", Model = "unknown"
| project FailureKind, Operation, StatusCode, ErrorCode, Parameter, Model,
          EventCount = 1, LastSeenUtc = TimeGenerated;
union BackendFailures, GatewayFailures
| summarize EventCount = sum(EventCount), LastSeenUtc = max(LastSeenUtc)
            by FailureKind, Operation, StatusCode, ErrorCode, Parameter, Model
| extend AlertEvents = EventCount
'''

var scopedQuery = replace(replace(query, '__BYOK_INSIGHTS_ID__', kustoString(applicationInsightsResourceId)), '__BYOK_APIM_ROLE__', kustoString(appRoleName))

resource watcher 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = {
  name: 'alert-byok-legacy-completions-watch'
  location: location
  kind: 'LogAlert'
  tags: union(tags, {
    'review-after-utc': reviewAfterUtc
    purpose: 'temporary-legacy-completions-compatibility-watch'
  })
  properties: {
    displayName: 'Temporary legacy completions compatibility failures'
    description: 'Alerts on unexpected backend client errors or 5xx failures for /v1/completions. Review and disable after ${reviewAfterUtc}. Successful compatibility calls and intentionally unsupported semantics 400s are excluded.'
    enabled: enabled
    severity: 2
    scopes: [workspaceResourceId]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT10M'
    autoMitigate: false
    criteria: {
      allOf: [{
        query: scopedQuery
        timeAggregation: 'Total'
        metricMeasureColumn: 'AlertEvents'
        operator: 'GreaterThan'
        threshold: 0
        dimensions: [
          { name: 'FailureKind', operator: 'Include', values: ['*'] }
          { name: 'Operation', operator: 'Include', values: ['*'] }
          { name: 'StatusCode', operator: 'Include', values: ['*'] }
          { name: 'ErrorCode', operator: 'Include', values: ['*'] }
          { name: 'Parameter', operator: 'Include', values: ['*'] }
          { name: 'Model', operator: 'Include', values: ['*'] }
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
        reviewAfterUtc: reviewAfterUtc
        route: 'legacy /v1/completions compatibility'
        contentPolicy: 'parameter/model names only; no caller, prompt or body values'
      }
    }
  }
}

output watcherId string = watcher.id
output reviewAfterUtc string = reviewAfterUtc
output enabledState bool = watcher.properties.enabled
