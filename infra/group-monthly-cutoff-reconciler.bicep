targetScope = 'resourceGroup'

param location string = resourceGroup().location
param workspaceResourceId string
param applicationInsightsResourceId string
param appRoleName string
param tierCatalog array
param apimName string
param logAnalyticsAudience string = 'https://api.loganalytics.us'
param armAudience string = 'https://management.usgovcloudapi.net'
param deployReconciler bool = false
param workflowEnabled bool = false
param grantQueryAccess bool = false
param grantNamedValueWrite bool = false
@minValue(5)
@maxValue(60)
param recurrenceMinutes int = 5
@minValue(1)
param callerMonthlyUsdTarget int
@description('Reviewed model rates and allocation factors supplied by the deployment caller. An empty list keeps caller cost reconciliation non-enforcing and avoids requiring local operational pricing files in source compilation.')
param effectiveModelRates array = []
@description('UTC date of the approved Cost Management allocation factors. Missing or older than the configured maximum age fails caller cutoff open.')
param effectiveModelRatesAsOfDate string = ''
@minValue(1)
@maxValue(31)
param allocationSnapshotMaxAgeDays int = 3
@description('Optional exact JWT caller-subject monthly USD target overrides. Future control planes can manage this bounded list without changing the global default.')
param callerMonthlyOverrides array = []
@description('When false, caller state remains disabled and only group state remains authoritative.')
param callerCutoffEnabled bool = false
param tags object = {}

var workspaceParts = split(workspaceResourceId, '/')
var workspaceName = last(workspaceParts)
var catalog = tierCatalog
var pools = filter(catalog, tier => contains(tier, 'monthlyGroupTokenQuota'))
var catalogRows = map(pools, tier => '"${replace(tier.name, '"', '\\"')}", ${string(tier.monthlyGroupTokenQuota)}')
var catalogTable = 'let Catalog = datatable(Tier:string, MonthlyAllowance:long) [\n${join(catalogRows, ',\n')}\n];'
var referenceRateRows = map(effectiveModelRates, model => '"${replace(model.model, '"', '\\"')}", ${model.uncachedInputUsdPerMillion}, ${model.cachedInputUsdPerMillion}, ${model.outputUsdPerMillion}, ${model.costManagementAllocationFactor ?? 0}')
var referenceRateTable = 'let ReferenceRates = datatable(Model:string, UncachedInputUsdPerMillion:real, CachedInputUsdPerMillion:real, OutputUsdPerMillion:real, CostManagementAllocationFactor:real) [\n${join(referenceRateRows, ',\n')}\n];\nlet AllocationSnapshotAsOf = todatetime("${effectiveModelRatesAsOfDate}");\nlet AllocationSnapshotFresh = datetime_diff("day", startofday(now()), AllocationSnapshotAsOf) between (0 .. ${allocationSnapshotMaxAgeDays});'
var callerOverrideRows = map(callerMonthlyOverrides, item => '"${replace(item.callerKey, '"', '\\"')}", ${string(item.usdTarget)}')
var callerOverrideTable = 'let CallerOverrides = datatable(CallerKey:string, OverrideUsdTarget:real) [\n${join(callerOverrideRows, ',\n')}\n];'
func kustoString(value string) string => '@\'${replace(value, '\'', '\'\'')}\''
var scopedQueryTemplate = '''
let Usage = AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Completion Tokens")
| extend Tier = tostring(Properties["tier"])
| where isnotempty(Tier)
| summarize TotalTokens = sumif(Sum, isnotnull(Sum) and isfinite(Sum) and Sum >= 0)
            by Tier
| lookup kind=inner Catalog on Tier;
let CombinedWarningRows = Usage
| extend WarningThreshold = iff(todouble(TotalTokens) * 100 >= todouble(MonthlyAllowance) * 95, 95,
                        iff(todouble(TotalTokens) * 100 >= todouble(MonthlyAllowance) * 85, 85,
                        iff(todouble(TotalTokens) * 100 >= todouble(MonthlyAllowance) * 75, 75, 0)))
| where WarningThreshold > 0
| project group = Tier, used_tokens = tolong(TotalTokens), token_limit = tolong(MonthlyAllowance), warning_threshold_percent = WarningThreshold;
let CombinedBlocked = CombinedWarningRows
| where used_tokens >= token_limit
| summarize Blocked = make_list(group);
let CombinedWarnings = CombinedWarningRows
| summarize Warnings = make_list(bag_pack("group", group, "used_tokens", used_tokens,
                                          "token_limit", token_limit, "warning_threshold_percent", warning_threshold_percent));
let CallerUsage = AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Prompt Cached Tokens", "Completion Tokens")
| extend Tier = tostring(Properties["tier"]), Model = tolower(tostring(Properties["deployment_name"])),
         CallerKey = tostring(Properties["developer_oid"]), ExplicitAuthMethod = tostring(Properties["auth_method"]),
         Metric = Name
| extend AuthMethod = iff(isnotempty(ExplicitAuthMethod), ExplicitAuthMethod,
                        iff(CallerKey startswith "byok-" or CallerKey startswith "vscode-", "subscriptionKey", "entraJwt"))
| where isnotempty(Tier) and isnotempty(CallerKey) and AuthMethod in ("subscriptionKey", "entraJwt", "oktaJwt")
| summarize PromptTokens = sumif(Sum, Metric == "Prompt Tokens"),
            CachedPromptTokens = sumif(Sum, Metric == "Prompt Cached Tokens"),
            CompletionTokens = sumif(Sum, Metric == "Completion Tokens"),
            InvalidValues = countif(isnull(Sum) or not(isfinite(Sum)) or Sum < 0),
            ObservedMetrics = make_set(Metric)
            by CallerKey, Tier, AuthMethod, Model
| extend CachedMetricObserved = set_has_element(ObservedMetrics, "Prompt Cached Tokens"),
         CachedExceedsPrompt = CachedPromptTokens > PromptTokens,
         UncachedPromptTokens = iff(CachedPromptTokens > PromptTokens, PromptTokens, PromptTokens - CachedPromptTokens)
| lookup kind=leftouter ReferenceRates on Model
| extend RateCovered = isnotnull(UncachedInputUsdPerMillion) and isnotnull(CachedInputUsdPerMillion) and isnotnull(OutputUsdPerMillion) and CostManagementAllocationFactor > 0,
         ReferenceEquivalentUsd = iff(RateCovered and CachedMetricObserved and not(CachedExceedsPrompt) and InvalidValues == 0,
            (todouble(UncachedPromptTokens) * UncachedInputUsdPerMillion + todouble(CachedPromptTokens) * CachedInputUsdPerMillion + todouble(CompletionTokens) * OutputUsdPerMillion) / 1000000.0,
            real(null))
| extend AllocatedActualUsd = iff(isnotnull(ReferenceEquivalentUsd) and AllocationSnapshotFresh, ReferenceEquivalentUsd * CostManagementAllocationFactor, real(null))
| summarize ReferenceEquivalentUsd = sum(ReferenceEquivalentUsd), AllocatedActualUsd = sum(AllocatedActualUsd),
            InvalidMetricRows = sum(InvalidValues), CachedOverageRows = countif(CachedExceedsPrompt),
            MissingRateRows = countif(not(RateCovered)), MissingCachedMetricRows = countif(not(CachedMetricObserved))
            by CallerKey, AuthMethod
| lookup kind=leftouter CallerOverrides on CallerKey
| extend MonthlyUsdTarget = coalesce(OverrideUsdTarget, todouble(__BYOK_CALLER_MONTHLY_USD_TARGET__)),
         AllocationComplete = InvalidMetricRows == 0 and CachedOverageRows == 0 and MissingRateRows == 0 and MissingCachedMetricRows == 0 and AllocationSnapshotFresh and isnotnull(AllocatedActualUsd)
| where AllocationComplete and AllocatedActualUsd >= MonthlyUsdTarget;
let JwtCallerStateData = CallerUsage
| where AuthMethod in ("entraJwt", "oktaJwt")
| summarize BlockedCallers = make_list(CallerKey);
let NativeCallerStateData = CallerUsage
| where AuthMethod == "subscriptionKey"
| summarize BlockedCallers = make_list(CallerKey);
let Surfaces = datatable(PoolSurface:string, SortOrder:int) ["native", 1, "jwt", 2];
let GroupState = Surfaces
| extend Blocked = toscalar(CombinedBlocked), Warnings = toscalar(CombinedWarnings)
| project PoolSurface, SortOrder, State = tostring(bag_pack("version", 1,
          "period", format_datetime(now(), "yyyy-MM"), "pool_surface", PoolSurface,
          "blocked", Blocked, "warnings", Warnings));
let JwtCallerState = datatable(PoolSurface:string, SortOrder:int) ["jwtCaller", 3]
| extend Blocked = toscalar(JwtCallerStateData)
| project PoolSurface, SortOrder, State = tostring(bag_pack("version", 1,
          "period", iff(__BYOK_CALLER_ENABLED__, format_datetime(now(), "yyyy-MM"), "disabled"),
          "blocked", iff(__BYOK_CALLER_ENABLED__, Blocked, dynamic([])),
          "observed_blocked_count", array_length(Blocked)));
let NativeCallerState = datatable(PoolSurface:string, SortOrder:int) ["nativeCaller", 4]
| extend Blocked = toscalar(NativeCallerStateData)
| project PoolSurface, SortOrder, State = tostring(bag_pack("version", 1,
          "period", iff(__BYOK_CALLER_ENABLED__, format_datetime(now(), "yyyy-MM"), "disabled"),
          "blocked", iff(__BYOK_CALLER_ENABLED__, Blocked, dynamic([])),
          "observed_blocked_count", array_length(Blocked)));
union GroupState, JwtCallerState, NativeCallerState
| order by SortOrder asc
'''
var scopedQueryWithContext = replace(replace(scopedQueryTemplate, '__BYOK_INSIGHTS_ID__', kustoString(applicationInsightsResourceId)), '__BYOK_ROLE__', kustoString(appRoleName))
var scopedQueryWithTarget = replace(scopedQueryWithContext, '__BYOK_CALLER_MONTHLY_USD_TARGET__', string(callerMonthlyUsdTarget))
var scopedQuery = replace(scopedQueryWithTarget, '__BYOK_CALLER_ENABLED__', toLower(string(callerCutoffEnabled)))
var cutoffQuery = join([catalogTable, referenceRateTable, callerOverrideTable, scopedQuery], '\n')
var stateNamedValueNames = [
  'byok-group-monthly-cutoff-native-state'
  'byok-group-monthly-cutoff-jwt-state'
  'byok-group-monthly-caller-state'
  'byok-group-monthly-native-caller-state'
]

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource cutoffStates 'Microsoft.ApiManagement/service/namedValues@2024-05-01' existing = [for stateName in stateNamedValueNames: {
  parent: apim
  name: stateName
}]

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  scope: resourceGroup(workspaceParts[2], workspaceParts[4])
  name: workspaceName
}

resource reconcilerIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (deployReconciler) {
  name: 'group-monthly-cutoff-reconciler'
  location: location
  tags: tags
}

module queryRole 'modules/group-notification-external-access.bicep' = if (deployReconciler && grantQueryAccess) {
  name: 'group-monthly-cutoff-query-access'
  scope: resourceGroup(workspaceParts[2], workspaceParts[4])
  params: {
    resourceKind: 'workspace'
    resourceName: workspaceName
    principalId: reconcilerIdentity!.properties.principalId
    queryRoleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '73c42c96-874c-492b-b04d-ab87d138a893')
  }
}

resource namedValueWriteRoles 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for (stateName, index) in stateNamedValueNames: if (deployReconciler && grantNamedValueWrite) {
  name: guid(cutoffStates[index].id, reconcilerIdentity!.id, 'group-monthly-cutoff-state-write')
  scope: cutoffStates[index]
  properties: {
    principalId: reconcilerIdentity!.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '312a565d-c81f-4fd8-895a-4e21e48d571c')
  }
}]

resource reconciler 'Microsoft.Logic/workflows@2019-05-01' = if (deployReconciler) {
  name: 'group-monthly-cutoff-reconciler'
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${reconcilerIdentity!.id}': {}
    }
  }
  tags: tags
  properties: {
    state: workflowEnabled ? 'Enabled' : 'Disabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      parameters: {}
      triggers: {
        fiveMinuteCutoffScan: {
          type: 'Recurrence'
          recurrence: {
            frequency: 'Minute'
            interval: recurrenceMinutes
            timeZone: 'UTC'
          }
          runtimeConfiguration: {
            concurrency: {
              runs: 1
            }
          }
        }
      }
      actions: {
        QueryUsage: {
          type: 'Http'
          inputs: {
            method: 'POST'
            uri: '${logAnalyticsAudience}/v1/workspaces/${workspace.properties.customerId}/query'
            headers: { 'Content-Type': 'application/json' }
            body: { query: cutoffQuery }
            authentication: {
              type: 'ManagedServiceIdentity'
              audience: logAnalyticsAudience
              identity: reconcilerIdentity!.id
            }
            retryPolicy: {
              type: 'None'
            }
          }
          runAfter: {}
        }
        EncodeNativeState: {
          type: 'Compose'
          inputs: '@{base64(string(body(\'QueryUsage\')?[\'tables\']?[0]?[\'rows\']?[0]?[2]))}'
          runAfter: { QueryUsage: ['Succeeded'] }
        }
        EncodeJwtState: {
          type: 'Compose'
          inputs: '@{base64(string(body(\'QueryUsage\')?[\'tables\']?[0]?[\'rows\']?[1]?[2]))}'
          runAfter: { QueryUsage: ['Succeeded'] }
        }
        EncodeJwtCallerState: {
          type: 'Compose'
          inputs: '@{base64(string(body(\'QueryUsage\')?[\'tables\']?[0]?[\'rows\']?[2]?[2]))}'
          runAfter: { QueryUsage: ['Succeeded'] }
        }
        EncodeNativeCallerState: {
          type: 'Compose'
          inputs: '@{base64(string(body(\'QueryUsage\')?[\'tables\']?[0]?[\'rows\']?[3]?[2]))}'
          runAfter: { QueryUsage: ['Succeeded'] }
        }
        UpdateNativeCutoffState: {
          type: 'Http'
          inputs: {
            method: 'PUT'
            uri: '${armAudience}${apim.id}/namedValues/${stateNamedValueNames[0]}?api-version=2024-05-01'
            headers: { 'Content-Type': 'application/json' }
            body: {
              properties: {
                displayName: stateNamedValueNames[0]
                value: '@{outputs(\'EncodeNativeState\')}'
                secret: false
              }
            }
            authentication: {
              type: 'ManagedServiceIdentity'
              audience: armAudience
              identity: reconcilerIdentity!.id
            }
            retryPolicy: {
              type: 'None'
            }
          }
          runAfter: { EncodeNativeState: ['Succeeded'] }
        }
        UpdateJwtCutoffState: {
          type: 'Http'
          inputs: {
            method: 'PUT'
            uri: '${armAudience}${apim.id}/namedValues/${stateNamedValueNames[1]}?api-version=2024-05-01'
            headers: { 'Content-Type': 'application/json' }
            body: {
              properties: {
                displayName: stateNamedValueNames[1]
                value: '@{outputs(\'EncodeJwtState\')}'
                secret: false
              }
            }
            authentication: {
              type: 'ManagedServiceIdentity'
              audience: armAudience
              identity: reconcilerIdentity!.id
            }
            retryPolicy: {
              type: 'None'
            }
          }
          runAfter: {
            EncodeJwtState: ['Succeeded']
            UpdateNativeCutoffState: ['Succeeded']
          }
        }
        UpdateJwtCallerCutoffState: {
          type: 'Http'
          inputs: {
            method: 'PUT'
            uri: '${armAudience}${apim.id}/namedValues/${stateNamedValueNames[2]}?api-version=2024-05-01'
            headers: { 'Content-Type': 'application/json' }
            body: {
              properties: {
                displayName: stateNamedValueNames[2]
                value: '@{outputs(\'EncodeJwtCallerState\')}'
                secret: false
              }
            }
            authentication: {
              type: 'ManagedServiceIdentity'
              audience: armAudience
              identity: reconcilerIdentity!.id
            }
            retryPolicy: {
              type: 'None'
            }
          }
          runAfter: {
            EncodeJwtCallerState: ['Succeeded']
            UpdateJwtCutoffState: ['Succeeded']
          }
        }
        UpdateNativeCallerCutoffState: {
          type: 'Http'
          inputs: {
            method: 'PUT'
            uri: '${armAudience}${apim.id}/namedValues/${stateNamedValueNames[3]}?api-version=2024-05-01'
            headers: { 'Content-Type': 'application/json' }
            body: {
              properties: {
                displayName: stateNamedValueNames[3]
                value: '@{outputs(\'EncodeNativeCallerState\')}'
                secret: false
              }
            }
            authentication: {
              type: 'ManagedServiceIdentity'
              audience: armAudience
              identity: reconcilerIdentity!.id
            }
            retryPolicy: {
              type: 'None'
            }
          }
          runAfter: {
            EncodeNativeCallerState: ['Succeeded']
            UpdateJwtCallerCutoffState: ['Succeeded']
          }
        }
      }
      outputs: {}
    }
    parameters: {}
  }
}

output stateNamedValueResourceIds array = [for (stateName, index) in stateNamedValueNames: cutoffStates[index].id]
output identityResourceId string = deployReconciler ? reconcilerIdentity!.id : ''
output workflowResourceId string = deployReconciler ? reconciler!.id : ''
output workflowState string = deployReconciler ? reconciler!.properties.state : 'NotDeployed'
output recurrenceMinutes int = recurrenceMinutes
output queryRoleGranted bool = deployReconciler && grantQueryAccess
output namedValueWriteGranted bool = deployReconciler && grantNamedValueWrite
