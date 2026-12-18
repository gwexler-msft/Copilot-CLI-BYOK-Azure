targetScope = 'resourceGroup'

param location string = resourceGroup().location
param workspaceResourceId string
param applicationInsightsResourceId string
param appRoleName string
param tierCatalog array
param workbookEnabled bool = false
@minLength(1)
param workbookDisplayName string = 'BYOK group token usage'
@minValue(1)
param callerMonthlyUsdTarget int
@description('Reviewed model rates supplied explicitly by the Workbook deployment caller. Empty keeps reference-cost and advisory allocation rows partial; operational pricing remains outside source control.')
param effectiveModelRates array = []
param effectiveModelRatesAsOfDate string = ''
@minValue(1)
@maxValue(31)
param allocationSnapshotMaxAgeDays int = 3
param callerMonthlyOverrides array = []
param tags object = {}

var referenceRateRows = map(effectiveModelRates, model => '"${replace(model.model, '"', '\\"')}", ${model.uncachedInputUsdPerMillion}, ${model.cachedInputUsdPerMillion}, ${model.outputUsdPerMillion}, ${model.costManagementAllocationFactor ?? 0}, ${model.costManagementActualUsdMonthToDate ?? 0}, ${model.referenceUsdMonthToDate ?? 0}')
var referenceRateTable = 'let ReferenceRates = datatable(Model:string, UncachedInputUsdPerMillion:real, CachedInputUsdPerMillion:real, OutputUsdPerMillion:real, CostManagementAllocationFactor:real, CostManagementActualUsdMonthToDate:real, ReferenceUsdMonthToDate:real) [\n${join(referenceRateRows, ',\n')}\n];\nlet AllocationSnapshotAsOf = todatetime("${effectiveModelRatesAsOfDate}");\nlet AllocationSnapshotFresh = datetime_diff("day", startofday(now()), AllocationSnapshotAsOf) between (0 .. ${allocationSnapshotMaxAgeDays});'

var catalog = tierCatalog
var pools = filter(catalog, tier => contains(tier, 'monthlyGroupTokenQuota'))
var catalogRows = map(pools, tier => '"${replace(tier.name, '"', '\\"')}", ${string(tier.monthlyGroupTokenQuota)}')
var catalogTable = 'let Catalog = datatable(Tier:string, MonthlyAllowance:long) [\n${join(catalogRows, ',\n')}\n];'
func kustoString(value string) string => '@\'${replace(value, '\'', '\'\'')}\''
var escapedInsightsId = kustoString(applicationInsightsResourceId)
var escapedRole = kustoString(appRoleName)

var rawMetricsTemplate = '''
let Usage = AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Completion Tokens")
| extend Tier = tostring(Properties["tier"]), Model = tostring(Properties["deployment_name"]), Metric = Name
| where isnotempty(Tier)
| summarize InputTokens = sumif(Sum, Metric == "Prompt Tokens"),
            OutputTokens = sumif(Sum, Metric == "Completion Tokens"),
            TotalTokens = sum(Sum), InvalidValues = countif(isnull(Sum) or not(isfinite(Sum)) or Sum < 0),
            FirstSeenUtc = min(TimeGenerated), LastSeenUtc = max(TimeGenerated)
            by Tier, Model
'''
var rawMetrics = replace(replace(rawMetricsTemplate, '__BYOK_INSIGHTS_ID__', escapedInsightsId), '__BYOK_ROLE__', escapedRole)
var summaryTail = ''';
Usage
| summarize PromptTokens = sum(InputTokens), CompletionTokens = sum(OutputTokens),
            TotalTokens = sum(TotalTokens), InvalidValues = sum(InvalidValues),
            FirstSeenUtc = min(FirstSeenUtc), LastSeenUtc = max(LastSeenUtc) by Tier
| lookup kind=leftouter Catalog on Tier
| extend UtilizationPercent = round(100.0 * todouble(TotalTokens) / todouble(MonthlyAllowance), 2),
         Coverage = iff(InvalidValues > 0, "Partial", "Observed")
| project Tier, PromptTokens, CompletionTokens, TotalTokens, MonthlyAllowance,
          UtilizationPercent, Coverage, FirstSeenUtc, LastSeenUtc
| order by TotalTokens desc'''
var summaryQuery = join([catalogTable, rawMetrics, summaryTail], '\n')

var trendQueryTemplate = '''AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Completion Tokens")
| extend Tier = tostring(Properties["tier"]), Metric = Name,
         CallerId = tostring(coalesce(Properties["developer_oid"], Properties["caller_id"]))
| extend PoolSurface = iff(CallerId startswith "byok-", "Native product", "JWT shared")
| where isnotempty(Tier)
| summarize Tokens = sum(Sum), InvalidValues = countif(isnull(Sum) or not(isfinite(Sum)) or Sum < 0)
            by bin(TimeGenerated, 1d), Tier, PoolSurface, Metric
| project TimeGenerated, Tier, PoolSurface, Metric, Tokens, InvalidValues
| order by TimeGenerated asc'''
var trendQuery = replace(replace(trendQueryTemplate, '__BYOK_INSIGHTS_ID__', escapedInsightsId), '__BYOK_ROLE__', escapedRole)

var callerQueryTemplate = '''AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Completion Tokens")
| extend Tier = tostring(Properties["tier"]), Model = tostring(Properties["deployment_name"]),
         CallerId = tostring(coalesce(Properties["developer_oid"], Properties["caller_id"])),
         CallerName = tostring(coalesce(Properties["developer_upn"], Properties["caller_name"])), Metric = Name
| extend PoolSurface = iff(CallerId startswith "byok-", "Native product", "JWT shared")
| where isnotempty(Tier)
| summarize PromptTokens = sumif(Sum, Metric == "Prompt Tokens"),
            CompletionTokens = sumif(Sum, Metric == "Completion Tokens"),
            TotalTokens = sum(Sum), InvalidValues = countif(isnull(Sum) or not(isfinite(Sum)) or Sum < 0),
            CallerName = arg_max(iff(isnotempty(CallerName) and CallerName != CallerId, CallerName, ""), TimeGenerated)
            by Tier, PoolSurface, Model, CallerId
| extend CallerName = iff(isnotempty(CallerName), CallerName, CallerId),
         Coverage = iff(InvalidValues > 0, "Partial", "Observed")
| project Tier, PoolSurface, CallerName, CallerId, Model, PromptTokens, CompletionTokens, TotalTokens, Coverage
| order by TotalTokens desc'''
var callerQuery = replace(replace(callerQueryTemplate, '__BYOK_INSIGHTS_ID__', escapedInsightsId), '__BYOK_ROLE__', escapedRole)

var callerOverrideRows = map(callerMonthlyOverrides, item => '"${replace(item.callerKey, '"', '\\"')}", ${string(item.usdTarget)}')
var callerOverrideTable = 'let CallerOverrides = datatable(CallerKey:string, OverrideUsdTarget:real) [\n${join(callerOverrideRows, ',\n')}\n];'
var callerCapQueryTemplate = '''AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Prompt Cached Tokens", "Completion Tokens", "Completion Reasoning Tokens")
| extend Tier = tostring(Properties["tier"]), Model = tolower(tostring(Properties["deployment_name"])), Metric = Name,
         CallerId = tostring(coalesce(Properties["developer_oid"], Properties["caller_id"])),
         CallerName = tostring(coalesce(Properties["developer_upn"], Properties["caller_name"])),
         ExplicitAuthMethod = tostring(Properties["auth_method"])
| extend Surface = iff(isnotempty(ExplicitAuthMethod), ExplicitAuthMethod,
                     iff(CallerId startswith "byok-" or CallerId startswith "vscode-", "subscriptionKey", "jwt"))
| where isnotempty(Tier) and isnotempty(CallerId)
| summarize PromptTokens = sumif(Sum, Metric == "Prompt Tokens"),
            CachedPromptTokens = sumif(Sum, Metric == "Prompt Cached Tokens"),
            CompletionTokens = sumif(Sum, Metric == "Completion Tokens"),
            ReasoningCompletionTokens = sumif(Sum, Metric == "Completion Reasoning Tokens"),
            InvalidValues = countif(isnull(Sum) or not(isfinite(Sum)) or Sum < 0),
            ObservedMetrics = make_set(Metric), LastSeenUtc = max(TimeGenerated),
            CallerName = arg_max(iff(isnotempty(CallerName) and CallerName != CallerId, CallerName, ""), TimeGenerated)
            by Tier, Surface, CallerId, Model
| extend CachedMetricObserved = set_has_element(ObservedMetrics, "Prompt Cached Tokens"),
         CachedExceedsPrompt = CachedPromptTokens > PromptTokens
| extend UncachedPromptTokens = iff(CachedExceedsPrompt, PromptTokens, PromptTokens - CachedPromptTokens),
         TotalTokens = PromptTokens + CompletionTokens
| extend Model = tolower(Model)
| lookup kind=leftouter ReferenceRates on Model
| extend RateCovered = isnotnull(UncachedInputUsdPerMillion) and isnotnull(CachedInputUsdPerMillion) and isnotnull(OutputUsdPerMillion)
| extend ReferenceEquivalentUsd = iff(RateCovered and not(CachedExceedsPrompt) and InvalidValues == 0,
            round((todouble(UncachedPromptTokens) * UncachedInputUsdPerMillion + todouble(CachedPromptTokens) * CachedInputUsdPerMillion + todouble(CompletionTokens) * OutputUsdPerMillion) / 1000000.0, 4),
            real(null))
| extend AllocatedActualUsd = iff(isnotnull(ReferenceEquivalentUsd) and isnotnull(CostManagementAllocationFactor) and CostManagementAllocationFactor > 0 and AllocationSnapshotFresh,
            round(ReferenceEquivalentUsd * CostManagementAllocationFactor, 4), real(null))
| summarize Models = make_set(Model), PromptTokens = sum(PromptTokens), CachedPromptTokens = sum(CachedPromptTokens),
            UncachedPromptTokens = sum(UncachedPromptTokens), CompletionTokens = sum(CompletionTokens),
            ReasoningCompletionTokens = sum(ReasoningCompletionTokens), TotalTokens = sum(TotalTokens),
            ReferenceEquivalentUsd = sum(ReferenceEquivalentUsd), AllocatedActualUsd = sum(AllocatedActualUsd),
            InvalidMetricRows = sum(InvalidValues),
            CachedOverageRows = countif(CachedExceedsPrompt), MissingRateRows = countif(not(RateCovered)),
            MissingCachedMetricRows = countif(not(CachedMetricObserved)), MissingAllocationFactorRows = countif(isnull(CostManagementAllocationFactor) or CostManagementAllocationFactor <= 0), LastSeenUtc = max(LastSeenUtc),
            CallerName = take_any(CallerName) by Tier, Surface, CallerId
| extend CallerName = iff(isnotempty(CallerName), CallerName, CallerId)
| lookup kind=leftouter CallerOverrides on $left.CallerId == $right.CallerKey
| extend MonthlyUsdTarget = coalesce(OverrideUsdTarget, todouble(__BYOK_CALLER_MONTHLY_USD_TARGET__)),
         Override = iff(isnotnull(OverrideUsdTarget), true, false),
         CallerDisplay = iff(Surface == "subscriptionKey", strcat("Native subscription ", substring(hash_sha256(CallerId), 0, 12)), strcat("JWT caller ", substring(hash_sha256(CallerId), 0, 12))),
         Coverage = case(InvalidMetricRows > 0 or CachedOverageRows > 0, "Invalid token metrics",
                         MissingRateRows > 0, "Partial - reference model rate missing",
                         MissingCachedMetricRows > 0, "Partial - missing cached metric treated as uncached",
                         MissingAllocationFactorRows > 0, "Partial - Cost Management allocation factor missing",
                         not(AllocationSnapshotFresh), "Partial - allocation snapshot older than 3 days",
                         isnull(AllocatedActualUsd), "Partial - allocated actual unavailable",
                         "Allocated actual complete")
| extend CostTargetUtilizationPercent = iff(ReferenceEquivalentUsd > 0, round(100.0 * ReferenceEquivalentUsd / MonthlyUsdTarget, 2), real(null)),
         AllocatedActualTargetUtilizationPercent = iff(Coverage == "Allocated actual complete", round(100.0 * AllocatedActualUsd / MonthlyUsdTarget, 2), real(null)),
         ReconciliationCoverage = iff(Coverage == "Allocated actual complete", "Proportional Cost Management allocation", "Unavailable"),
         Status = case(Coverage != "Allocated actual complete", "Cannot evaluate allocated-actual cutoff - fail open for caller",
                       AllocatedActualUsd >= MonthlyUsdTarget, "Would be blocked by allocated actual when enforcement is enabled",
                       "Below monthly allocated-actual target")
| where isempty(tostring("{CallerNameFilter:escape}")) or CallerName contains tostring("{CallerNameFilter:escape}")
| project Tier, Surface, CallerName, CallerDisplay, Models, PromptTokens, CachedPromptTokens, UncachedPromptTokens,
          CompletionTokens, ReasoningCompletionTokens, TotalTokens,
          AllocatedActualUsd, AllocatedActualTargetUtilizationPercent, MonthlyUsdTarget,
          ReferenceEquivalentUsd, CostTargetUtilizationPercent, ReconciliationCoverage, Override, Coverage, Status, LastSeenUtc'''
var callerCapQueryWithContext = replace(replace(callerCapQueryTemplate, '__BYOK_INSIGHTS_ID__', escapedInsightsId), '__BYOK_ROLE__', escapedRole)
var callerCapQueryWithUsdTarget = replace(callerCapQueryWithContext, '__BYOK_CALLER_MONTHLY_USD_TARGET__', string(callerMonthlyUsdTarget))
var callerCapRowsQuery = join([referenceRateTable, callerOverrideTable, callerCapQueryWithUsdTarget], '\n')
var callerCapQuery = '${callerCapRowsQuery}\n| order by AllocatedActualTargetUtilizationPercent desc nulls last, TotalTokens desc'
var callerCapTotalQuery = '${callerCapRowsQuery}\n| summarize FilteredCallerRows = count(), AllocatedActualUsdTotal = round(sum(AllocatedActualUsd), 2), MonthlyTargetTotal = sum(MonthlyUsdTarget), ReferenceEquivalentUsdTotal = round(sum(ReferenceEquivalentUsd), 2)\n| project AllocatedActualUsdTotal, FilteredCallerRows, MonthlyTargetTotal, ReferenceEquivalentUsdTotal'
var callerCapDonutQuery = '${callerCapRowsQuery}\n| summarize Used = round(sum(AllocatedActualUsd), 2), Target = round(sum(MonthlyUsdTarget), 2)\n| extend UsedForChart = min_of(Used, Target), Remaining = max_of(0.0, Target - Used)\n| mv-expand Value = pack_array(bag_pack("Segment", "Allocated actual used", "Amount", UsedForChart), bag_pack("Segment", "Remaining target", "Amount", Remaining))\n| project Segment = tostring(Value.Segment), Amount = todouble(Value.Amount)'

var combinedVolumeQueryTemplate = '''AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Completion Tokens")
| extend Tier = tostring(Properties["tier"])
| where isnotempty(Tier)
| extend CallerId = tostring(coalesce(Properties["developer_oid"], Properties["caller_id"])), Metric = Name
| extend PoolSurface = iff(CallerId startswith "byok-", "Native product", "JWT shared")
| summarize PromptTokens = sumif(Sum, Metric == "Prompt Tokens"),
            CompletionTokens = sumif(Sum, Metric == "Completion Tokens"),
            SurfaceTokens = sum(Sum) by Tier, PoolSurface
| project Tier, PoolSurface, PromptTokens, CompletionTokens, SurfaceTokens
| extend Interpretation = "Diagnostic surface split; the enforced allowance combines native and JWT."
| order by Tier asc, SurfaceTokens desc'''
var combinedVolumeQuery = replace(replace(combinedVolumeQueryTemplate, '__BYOK_INSIGHTS_ID__', escapedInsightsId), '__BYOK_ROLE__', escapedRole)

var workbookDefinition = {
  version: 'Notebook/1.0'
  items: [
    {
      type: 1
      content: {
        json: '# BYOK group token usage\n\nInteractive UTC month-to-date reporting from approved APIM telemetry. Group token tables remain diagnostic; monthly group token enforcement is disabled. The per-caller cutoff preview uses Cost Management-proportional allocated actual cost, not a token cap. Reference-equivalent cost remains a diagnostic comparison. Allocated-actual cutoff evaluation fails open when token/rate/factor coverage is incomplete or the approved allocation snapshot is older than 3 days. Proportional allocated cost is not invoice-exact caller attribution. Cached and reasoning values are diagnostic subsets and are not added twice. Caller rows may represent subscription identities rather than unique people. Use Azure Cost Management and approved billing reconciliation for account-level billed truth.'
      }
      name: 'intro'
    }
    {
      type: 9
      content: {
        version: 'KqlParameterItem/1.0'
        parameters: [
          {
            id: '8f0c4e7a-5e6b-4c2e-90c5-0c8f4c7f1a21'
            name: 'CallerNameFilter'
            label: 'Caller name contains'
            type: 1
            description: 'Case-insensitive contains filter for the controlled CallerName field. Empty shows all callers.'
            required: false
            value: ''
            isHiddenWhenLocked: false
          }
        ]
        style: 'formHorizontal'
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
      }
      name: 'caller-name-filter'
    }
    {
      type: 3
      content: {
        version: 'KqlItem/1.0'
        query: callerCapTotalQuery
        size: 0
        title: 'Filtered caller allocated-actual total'
        timeContext: { durationMs: 2592000000 }
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
        visualization: 'table'
      }
      customWidth: '42'
      name: 'caller-cap-total'
    }
    {
      type: 3
      content: {
        version: 'KqlItem/1.0'
        query: callerCapDonutQuery
        size: 0
        title: 'Filtered allocated actual vs monthly target'
        timeContext: { durationMs: 2592000000 }
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
        visualization: 'piechart'
        chartSettings: {
          showLegend: true
          showDataPoints: true
          legendPosition: 'bottom'
        }
      }
      customWidth: '55'
      name: 'caller-cap-donut'
    }
    {
      type: 3
      content: {
        version: 'KqlItem/1.0'
        query: callerCapQuery
        size: 0
        title: 'Per-caller allocated-actual cutoff preview (enforcement separately gated)'
        timeContext: { durationMs: 2592000000 }
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
        visualization: 'table'
      }
      name: 'caller-cap-preview'
    }
    {
      type: 3
      content: {
        version: 'KqlItem/1.0'
        query: callerQuery
        size: 0
        title: 'Caller detail by diagnostic surface (controlled identifiers)'
        timeContext: { durationMs: 2592000000 }
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
        visualization: 'table'
      }
      name: 'caller-detail'
    }
    {
      type: 3
      content: {
        version: 'KqlItem/1.0'
        query: trendQuery
        size: 0
        title: 'Daily token trend by diagnostic surface'
        timeContext: { durationMs: 2592000000 }
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
        visualization: 'linechart'
      }
      name: 'daily-trend'
    }
    {
      type: 3
      content: {
        version: 'KqlItem/1.0'
        query: summaryQuery
        size: 0
        title: 'Combined group utilization (native + JWT; platform limits active)'
        timeContext: { durationMs: 2592000000 }
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
        visualization: 'table'
      }
      name: 'group-summary'
    }
    {
      type: 3
      content: {
        version: 'KqlItem/1.0'
        query: combinedVolumeQuery
        size: 0
        title: 'Diagnostic native/JWT group surface breakdown'
        timeContext: { durationMs: 2592000000 }
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
        visualization: 'table'
      }
      name: 'combined-volume'
    }
  ]
  fallbackResourceIds: [workspaceResourceId]
}

resource workbook 'Microsoft.Insights/workbooks@2023-06-01' = if (workbookEnabled) {
  name: guid(workspaceResourceId, workbookDisplayName, 'group-usage-v1')
  location: location
  kind: 'shared'
  tags: union(tags, { 'hidden-title': workbookDisplayName, 'hidden-resource-type': 'microsoft.operationalinsights/workspaces' })
  properties: {
    displayName: workbookDisplayName
    category: 'workbook'
    sourceId: workspaceResourceId
    serializedData: string(workbookDefinition)
    version: '1.0'
  }
}

output workbookResourceId string = workbookEnabled ? workbook.id : ''
output workbookEnabledState bool = workbookEnabled
output querySourceResourceId string = applicationInsightsResourceId
output workbookSerializedData string = workbookEnabled ? string(workbookDefinition) : ''
