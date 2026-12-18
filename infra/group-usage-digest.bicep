targetScope = 'resourceGroup'

param location string = resourceGroup().location
param workspaceResourceId string
param applicationInsightsResourceId string
param appRoleName string
param tierCatalog array
@secure()
param senderMailbox string
param recipients array
param workbookUrl string
param logAnalyticsAudience string = 'https://api.loganalytics.us'
param graphAudience string = 'https://graph.microsoft.us'
param digestEnabled bool = false
param grantQueryAccess bool = false
@description('Reviewed per-model token rates supplied explicitly by the digest deployment caller. Empty keeps reference-cost rows partial rather than applying a single-model rate to mixed-model usage.')
param effectiveModelRates array = []
param mailSendingEnabled bool = false
param nativeAlertsEnabled bool = false
param actionGroupName string = ''
param alertNamePrefix string = 'alert-byok-group-monthly'
param tags object = {}

var workspaceParts = split(workspaceResourceId, '/')
var workspaceName = last(workspaceParts)
var senderUri = '${graphAudience}/v1.0/users/${uriComponent(senderMailbox)}/sendMail'
var recipientObjects = map(recipients, recipient => { emailAddress: { address: recipient } })
var catalog = tierCatalog
var pools = filter(catalog, tier => contains(tier, 'monthlyGroupTokenQuota'))
var catalogRows = map(pools, tier => '"${replace(tier.name, '"', '\\"')}", ${string(tier.monthlyGroupTokenQuota)}')
var catalogTable = 'let Catalog = datatable(Tier:string, MonthlyAllowance:long) [\n${join(catalogRows, ',\n')}\n];'
var referenceRateRows = map(effectiveModelRates, model => '"${replace(model.model, '"', '\\"')}", ${model.uncachedInputUsdPerMillion}, ${model.cachedInputUsdPerMillion}, ${model.outputUsdPerMillion}')
var referenceRateTable = 'let ReferenceRates = datatable(Model:string, UncachedInputUsdPerMillion:real, CachedInputUsdPerMillion:real, OutputUsdPerMillion:real) [\n${join(referenceRateRows, ',\n')}\n];'
var logAnalyticsQueryTemplate = '''AppMetrics
| where _ResourceId =~ __BYOK_INSIGHTS_ID__ and AppRoleName == __BYOK_ROLE__
| where TimeGenerated >= startofmonth(now()) and TimeGenerated < now()
| where Name in ("Prompt Tokens", "Prompt Cached Tokens", "Completion Tokens", "Completion Reasoning Tokens")
| extend Tier = tostring(Properties["tier"]), Model = tolower(tostring(Properties["deployment_name"])), Metric = Name,
         CallerId = tostring(coalesce(Properties["developer_oid"], Properties["caller_id"]))
| extend PoolSurface = iff(CallerId startswith "byok-", "Native product", "JWT shared")
| summarize PromptTokens = sumif(Sum, Metric == "Prompt Tokens"),
            CachedPromptTokens = sumif(Sum, Metric == "Prompt Cached Tokens"),
            CompletionTokens = sumif(Sum, Metric == "Completion Tokens"),
            ReasoningCompletionTokens = sumif(Sum, Metric == "Completion Reasoning Tokens"),
            InvalidValues = countif(isnull(Sum) or not(isfinite(Sum)) or Sum < 0),
            ObservedMetrics = make_set(Metric)
            by Tier, PoolSurface, Model
| extend CachedMetricObserved = set_has_element(ObservedMetrics, "Prompt Cached Tokens"),
         CachedExceedsPrompt = CachedPromptTokens > PromptTokens,
         UncachedPromptTokens = iff(CachedPromptTokens > PromptTokens, PromptTokens, PromptTokens - CachedPromptTokens)
| lookup kind=leftouter ReferenceRates on Model
| lookup kind=leftouter Catalog on Tier
| extend ReferenceEquivalentUsd = iff(isnotnull(UncachedInputUsdPerMillion) and isnotnull(CachedInputUsdPerMillion) and isnotnull(OutputUsdPerMillion) and not(CachedExceedsPrompt) and InvalidValues == 0,
             round((todouble(UncachedPromptTokens) * UncachedInputUsdPerMillion + todouble(CachedPromptTokens) * CachedInputUsdPerMillion + todouble(CompletionTokens) * OutputUsdPerMillion) / 1000000.0, 4), real(null))
| summarize PromptTokens = sum(PromptTokens), CachedPromptTokens = sum(CachedPromptTokens), UncachedPromptTokens = sum(UncachedPromptTokens),
            CompletionTokens = sum(CompletionTokens), ReasoningCompletionTokens = sum(ReasoningCompletionTokens),
            TotalTokens = sum(PromptTokens + CompletionTokens), MonthlyAllowance = take_any(MonthlyAllowance),
            ReferenceEquivalentUsd = iff(countif(isnull(ReferenceEquivalentUsd)) == 0, round(sum(ReferenceEquivalentUsd), 4), real(null)),
            InvalidValues = sum(InvalidValues), MissingRateModels = countif(isnull(UncachedInputUsdPerMillion) or isnull(CachedInputUsdPerMillion) or isnull(OutputUsdPerMillion)),
            MissingCachedMetricModels = countif(not(CachedMetricObserved)), InvalidModelRows = countif(CachedExceedsPrompt)
            by Tier, PoolSurface
| extend UtilizationPercent = round(100.0 * todouble(TotalTokens) / todouble(MonthlyAllowance), 2),
         Coverage = case(InvalidValues > 0 or InvalidModelRows > 0, "Invalid token metrics",
                         MissingRateModels > 0, "Partial - missing reviewed model rate",
                         MissingCachedMetricModels > 0, "Partial - missing cached metric treated as uncached",
                         "Observed")
| project Tier, PoolSurface, PromptTokens, CachedPromptTokens, UncachedPromptTokens,
          CompletionTokens, ReasoningCompletionTokens, TotalTokens, MonthlyAllowance,
          UtilizationPercent, ReferenceEquivalentUsd, InvalidValues, Coverage
| order by TotalTokens desc'''
func kustoString(value string) string => '@\'${replace(value, '\'', '\'\'')}\''
var scopedDigestQuery = replace(replace(logAnalyticsQueryTemplate, '__BYOK_INSIGHTS_ID__', kustoString(applicationInsightsResourceId)), '__BYOK_ROLE__', kustoString(appRoleName))
var logAnalyticsQuery = join([catalogTable, referenceRateTable, scopedDigestQuery], '\n')

resource digestIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (digestEnabled) {
  name: 'group-usage-digest'
  location: location
  tags: tags
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  scope: resourceGroup(workspaceParts[2], workspaceParts[4])
  name: workspaceName
}

module queryRole 'modules/group-notification-external-access.bicep' = if (digestEnabled && grantQueryAccess) {
  name: 'group-usage-digest-query-access'
  scope: resourceGroup(workspaceParts[2], workspaceParts[4])
  params: {
    resourceKind: 'workspace'
    resourceName: workspaceName
    principalId: digestIdentity!.properties.principalId
    queryRoleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '73c42c96-874c-492b-b04d-ab87d138a893')
  }
}

resource digest 'Microsoft.Logic/workflows@2019-05-01' = if (digestEnabled) {
  name: 'group-usage-digest'
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${digestIdentity!.id}': {}
    }
  }
  tags: tags
  properties: {
    state: 'Disabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      parameters: {
        mailSendingEnabled: {
          type: 'Bool'
          defaultValue: mailSendingEnabled
        }
      }
      triggers: {
        dailyEastern: {
          type: 'Recurrence'
          recurrence: {
            frequency: 'Day'
            interval: 1
            timeZone: 'Eastern Standard Time'
            schedule: {
              hours: ['8']
              minutes: ['0']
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
            body: { query: logAnalyticsQuery }
            authentication: {
              type: 'ManagedServiceIdentity'
              audience: logAnalyticsAudience
              identity: digestIdentity!.id
            }
          }
          runAfter: {}
        }
        ComposeMail: {
          type: 'Compose'
          inputs: '@{concat(\'Approved group token usage summary. Open the interactive dashboard: \', \'${workbookUrl}\', \'\\n\\nQuery result: \', string(body(\'QueryUsage\')))}'
          runAfter: { QueryUsage: ['Succeeded'] }
        }
        SendWhenApproved: {
          type: 'If'
          expression: { equals: ['@parameters(\'mailSendingEnabled\')', true] }
          actions: {
            SendGraphMail: {
              type: 'Http'
              inputs: {
                method: 'POST'
                uri: senderUri
                headers: { 'Content-Type': 'application/json' }
                body: {
                  message: {
                    subject: 'BYOK group token usage summary'
                    body: {
                      contentType: 'Text'
                      content: '@{outputs(\'ComposeMail\')}'
                    }
                    toRecipients: recipientObjects
                  }
                  saveToSentItems: true
                }
                authentication: {
                  type: 'ManagedServiceIdentity'
                  audience: graphAudience
                  identity: digestIdentity!.id
                }
              }
            }
          }
          else: { actions: {} }
          runAfter: { ComposeMail: ['Succeeded'] }
        }
      }
      outputs: {}
    }
    parameters: {}
  }
}


module quotaAlerts 'modules/apim-group-quota-alerts.bicep' = if (nativeAlertsEnabled) {
  name: 'group-usage-quota-alerts'
  params: {
    location: location
    workspaceResourceId: workspaceResourceId
    applicationInsightsResourceId: applicationInsightsResourceId
    appRoleName: appRoleName
    actionGroupName: actionGroupName
    alertNamePrefix: alertNamePrefix
    enabled: nativeAlertsEnabled
    tags: tags
  }
}

output digestResourceId string = digestEnabled ? digest!.id : ''
output digestIdentityResourceId string = digestEnabled ? digestIdentity!.id : ''
output workflowState string = digestEnabled ? digest!.properties.state : 'NotDeployed'
output workflowMailDefault bool = mailSendingEnabled
output nativeAlertsRequested bool = nativeAlertsEnabled
