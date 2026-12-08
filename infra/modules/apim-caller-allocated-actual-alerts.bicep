param location string
param workspaceResourceId string
param applicationInsightsResourceId string
param appRoleName string
param actionGroupName string
param callerMonthlyUsdTarget int
@description('Reviewed model rates and Cost Management allocation factors. Every model used for alert evaluation must be present.')
param effectiveModelRates array
@description('UTC as-of date of the supplied allocation snapshot, yyyy-MM-dd.')
param effectiveModelRatesAsOfDate string
@minValue(1)
@maxValue(31)
param allocationSnapshotMaxAgeDays int = 3
@description('Exact caller-key USD target overrides. The key is used only for in-query matching and is never emitted.')
param callerMonthlyOverrides array = []
@description('Enable only after alert audience/deduplication approval. The action group remains unchanged.')
param enabled bool = false
param tags object = {}

var thresholds = [75,85,95]

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' existing = {
  name: actionGroupName
}

func kustoString(value string) string => '@\'${replace(value, '\'', '\'\'')}\''

var rateRows = map(effectiveModelRates, model => '"${replace(model.model, '"', '\\"')}", ${model.uncachedInputUsdPerMillion}, ${model.cachedInputUsdPerMillion}, ${model.outputUsdPerMillion}, ${model.costManagementAllocationFactor ?? 0}')
var rateTable = 'let ReferenceRates = datatable(Model:string, UncachedInputUsdPerMillion:real, CachedInputUsdPerMillion:real, OutputUsdPerMillion:real, CostManagementAllocationFactor:real) [\n${join(rateRows, ',\n')}\n];\nlet AllocationSnapshotAsOf = todatetime("${effectiveModelRatesAsOfDate}");\nlet AllocationSnapshotFresh = datetime_diff("day", startofday(now()), AllocationSnapshotAsOf) between (0 .. ${allocationSnapshotMaxAgeDays});'
var overrideRows = map(callerMonthlyOverrides, item => '"${replace(item.callerKey, '"', '\\"')}", ${string(item.usdTarget)}')
var overrideTable = 'let CallerOverrides = datatable(CallerKey:string, OverrideUsdTarget:real) [\n${join(overrideRows, ',\n')}\n];'

var queryTemplate = '''AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_APIM_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Prompt Cached Tokens", "Completion Tokens", "Completion Reasoning Tokens")
| extend Tier = tostring(Properties["tier"]), Model = tolower(tostring(Properties["deployment_name"])), Metric = Name,
         CallerKey = tostring(Properties["developer_oid"]), ExplicitAuthMethod = tostring(Properties["auth_method"])
| extend AuthSurface = iff(isnotempty(ExplicitAuthMethod), ExplicitAuthMethod,
                            iff(CallerKey startswith "byok-" or CallerKey startswith "vscode-", "subscriptionKey", "jwt"))
| where isnotempty(Tier) and isnotempty(CallerKey)
| summarize PromptTokens = sumif(Sum, Metric == "Prompt Tokens"),
            CachedPromptTokens = sumif(Sum, Metric == "Prompt Cached Tokens"),
            CompletionTokens = sumif(Sum, Metric == "Completion Tokens"),
            InvalidValues = countif(isnull(Sum) or not(isfinite(Sum)) or Sum < 0),
            ObservedMetrics = make_set(Metric)
            by Tier, AuthSurface, CallerKey, Model
| extend CachedMetricObserved = set_has_element(ObservedMetrics, "Prompt Cached Tokens"),
         CachedExceedsPrompt = CachedPromptTokens > PromptTokens
| extend UncachedPromptTokens = iff(CachedExceedsPrompt, PromptTokens, PromptTokens - CachedPromptTokens)
| lookup kind=leftouter ReferenceRates on Model
| extend RateCovered = isnotnull(UncachedInputUsdPerMillion) and isnotnull(CachedInputUsdPerMillion) and isnotnull(OutputUsdPerMillion) and CostManagementAllocationFactor > 0
| extend ReferenceEquivalentUsd = iff(RateCovered and CachedMetricObserved and not(CachedExceedsPrompt) and InvalidValues == 0,
            (todouble(UncachedPromptTokens) * UncachedInputUsdPerMillion + todouble(CachedPromptTokens) * CachedInputUsdPerMillion + todouble(CompletionTokens) * OutputUsdPerMillion) / 1000000.0,
            real(null))
| extend AllocatedActualUsd = iff(isnotnull(ReferenceEquivalentUsd) and AllocationSnapshotFresh,
            ReferenceEquivalentUsd * CostManagementAllocationFactor, real(null))
| summarize AllocatedActualUsd = sum(AllocatedActualUsd), InvalidMetricRows = sum(InvalidValues),
            CachedOverageRows = countif(CachedExceedsPrompt), MissingRateRows = countif(not(RateCovered)),
            MissingCachedMetricRows = countif(not(CachedMetricObserved)) by Tier, AuthSurface, CallerKey
| lookup kind=leftouter CallerOverrides on CallerKey
| extend MonthlyUsdTarget = coalesce(OverrideUsdTarget, todouble(__BYOK_MONTHLY_TARGET__)),
         Complete = InvalidMetricRows == 0 and CachedOverageRows == 0 and MissingRateRows == 0 and MissingCachedMetricRows == 0 and AllocationSnapshotFresh and isnotnull(AllocatedActualUsd)
| where Complete
| extend CallerReference = substring(hash_sha256(CallerKey), 0, 16),
         UtilizationPercent = round(100.0 * AllocatedActualUsd / MonthlyUsdTarget, 2),
         QuotaPeriod = format_datetime(now(), "yyyy-MM")
| where UtilizationPercent >= __BYOK_THRESHOLD__
| summarize MaxUtilizationPercent = max(UtilizationPercent), AllocatedActualUsd = max(AllocatedActualUsd), MonthlyUsdTarget = max(MonthlyUsdTarget), LastSeenUtc = max(now())
            by CallerReference, Tier, AuthSurface, QuotaPeriod
| extend AlertCount = 1
'''
var scopedQuery = replace(replace(replace(queryTemplate, '__BYOK_INSIGHTS_ID__', kustoString(applicationInsightsResourceId)), '__BYOK_APIM_ROLE__', kustoString(appRoleName)), '__BYOK_MONTHLY_TARGET__', string(callerMonthlyUsdTarget))

resource alerts 'Microsoft.Insights/scheduledQueryRules@2023-12-01' = [for threshold in thresholds: {
  name: 'alert-byok-caller-actual-${threshold}'
  location: location
  kind: 'LogAlert'
  tags: tags
  properties: {
    displayName: 'BYOK caller allocated-actual target ${threshold}% warning'
    description: 'A complete fresh caller row reached at least ${threshold}% of its allocated-actual monthly target. Dimensions contain a pseudonymous caller reference only.'
    enabled: enabled
    severity: 2
    scopes: [workspaceResourceId]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    autoMitigate: false
    criteria: {
      allOf: [{
        query: '${rateTable}\n${overrideTable}\n${replace(scopedQuery, '__BYOK_THRESHOLD__', string(threshold))}'
        timeAggregation: 'Total'
        metricMeasureColumn: 'AlertCount'
        operator: 'GreaterThan'
        threshold: 0
        dimensions: [
          { name: 'CallerReference', operator: 'Include', values: ['*'] }
          { name: 'Tier', operator: 'Include', values: ['*'] }
          { name: 'AuthSurface', operator: 'Include', values: ['*'] }
          { name: 'QuotaPeriod', operator: 'Include', values: ['*'] }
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
        usageBasis: 'AllocatedActualUsd with three-day approved-snapshot freshness and complete token/rate coverage'
        identity: 'Pseudonymous caller hash only'
        period: 'UTC calendar month'
      }
    }
  }
}]

output alertRuleIds array = [for (_, index) in thresholds: alerts[index].id]
output alertRulesRequestedEnabled bool = enabled
