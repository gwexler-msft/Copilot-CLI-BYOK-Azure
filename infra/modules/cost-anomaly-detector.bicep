targetScope = 'resourceGroup'

param location string = resourceGroup().location
param workspaceResourceId string
param subscriptionId string
param monitoredResourceGroupName string
param actionGroupId string
param workflowStartTimeUtc string
param thresholdPercent int
param thresholdAbsolute int
param armAudience string
param monitorAudience string
param workflowEnabled bool = false
param alertEnabled bool = false

var streamName = 'Custom-CostAnomaly_CL'
var tableName = 'CostAnomaly_CL'

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: last(split(workspaceResourceId, '/'))
}

resource anomalyTable 'Microsoft.OperationalInsights/workspaces/tables@2022-10-01' = {
  parent: workspace
  name: tableName
  properties: {
    plan: 'Analytics'
    retentionInDays: 30
    schema: {
      name: tableName
      columns: [
        { name: 'TimeGenerated', type: 'datetime' }
        { name: 'Scope', type: 'string' }
        { name: 'LatestDailyCost', type: 'real' }
        { name: 'BaselineDailyAverage', type: 'real' }
        { name: 'Currency', type: 'string' }
      ]
    }
  }
}

resource dataCollectionEndpoint 'Microsoft.Insights/dataCollectionEndpoints@2023-03-11' = {
  name: 'dce-cost-anomaly'
  location: location
  properties: {
    networkAcls: {
      publicNetworkAccess: 'Enabled'
    }
  }
}

resource dataCollectionRule 'Microsoft.Insights/dataCollectionRules@2023-03-11' = {
  name: 'dcr-cost-anomaly'
  location: location
  properties: {
    dataCollectionEndpointId: dataCollectionEndpoint.id
    streamDeclarations: {
      '${streamName}': {
        columns: [
          { name: 'TimeGenerated', type: 'datetime' }
          { name: 'Scope', type: 'string' }
          { name: 'LatestDailyCost', type: 'real' }
          { name: 'BaselineDailyAverage', type: 'real' }
          { name: 'Currency', type: 'string' }
        ]
      }
    }
    destinations: {
      logAnalytics: [
        {
          name: 'workspace'
          workspaceResourceId: workspaceResourceId
        }
      ]
    }
    dataFlows: [
      {
        streams: [streamName]
        destinations: ['workspace']
        transformKql: 'source'
        outputStream: streamName
      }
    ]
  }
  dependsOn: [anomalyTable]
}

var workflowTemplate = loadTextContent('../logic-apps/cost-management/costAnomalyDetector/workflow.template')
var workflowDefinition = replace(replace(replace(replace(replace(replace(replace(workflowTemplate, '__SUBSCRIPTION_ID__', subscriptionId), '__RESOURCE_GROUP_NAME__', monitoredResourceGroupName), '__DCR_INGEST_ENDPOINT__', dataCollectionEndpoint.properties.logsIngestion.endpoint), '__DCR_IMMUTABLE_ID__', dataCollectionRule.properties.immutableId), '__WORKFLOW_START_TIME_UTC__', workflowStartTimeUtc), '__ARM_AUDIENCE__', armAudience), '__MONITOR_AUDIENCE__', monitorAudience)

resource detector 'Microsoft.Logic/workflows@2019-05-01' = {
  name: 'logic-cost-anomaly'
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    state: workflowEnabled ? 'Enabled' : 'Disabled'
    definition: json(workflowDefinition).definition
  }
}

resource anomalyAlert 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = {
  name: 'alert-cost-anomaly'
  location: location
  properties: {
    displayName: 'Cost anomaly alert'
    description: 'Alerts when latest completed daily cost exceeds the previous seven-day daily average by the configured percentage and absolute amount.'
    severity: 2
    enabled: alertEnabled
    evaluationFrequency: 'PT15M'
    windowSize: 'PT15M'
    muteActionsDuration: 'P1D'
    autoMitigate: false
    scopes: [workspaceResourceId]
    criteria: {
      allOf: [
        {
          query: 'CostAnomaly_CL\n| where TimeGenerated > ago(30m)\n| extend ExcessUsd = LatestDailyCost - BaselineDailyAverage\n| extend IncreasePercent = iff(BaselineDailyAverage > 0, 100.0 * ExcessUsd / BaselineDailyAverage, 100.0)\n| where IncreasePercent >= ${thresholdPercent} and ExcessUsd >= ${thresholdAbsolute}\n| project TimeGenerated, Scope, LatestDailyCost, BaselineDailyAverage, ExcessUsd, IncreasePercent, Currency'
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    actions: {
      actionGroups: [actionGroupId]
    }
  }
}

output detectorPrincipalId string = detector.identity.principalId
output detectorResourceId string = detector.id
output dataCollectionRuleId string = dataCollectionRule.id
output dataCollectionRuleImmutableId string = dataCollectionRule.properties.immutableId
output alertRuleId string = anomalyAlert.id
