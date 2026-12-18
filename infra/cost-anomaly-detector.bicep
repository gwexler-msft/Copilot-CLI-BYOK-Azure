targetScope = 'subscription'

param resourceGroupName string
param workspaceResourceId string
param actionGroupId string
param workflowStartTimeUtc string
param thresholdPercent int
param thresholdAbsolute int
param armAudience string
param monitorAudience string
param workflowEnabled bool = false
param alertEnabled bool = false

module detector 'modules/cost-anomaly-detector.bicep' = {
  name: 'cost-anomaly-detector'
  scope: resourceGroup(resourceGroupName)
  params: {
    subscriptionId: subscription().subscriptionId
    monitoredResourceGroupName: resourceGroupName
    workspaceResourceId: workspaceResourceId
    actionGroupId: actionGroupId
    thresholdPercent: thresholdPercent
    thresholdAbsolute: thresholdAbsolute
    armAudience: armAudience
    monitorAudience: monitorAudience
    workflowStartTimeUtc: workflowStartTimeUtc
    workflowEnabled: workflowEnabled
    alertEnabled: alertEnabled
  }
}

output detectorResourceId string = detector.outputs.detectorResourceId
output detectorPrincipalId string = detector.outputs.detectorPrincipalId
output dataCollectionRuleId string = detector.outputs.dataCollectionRuleId
output alertRuleId string = detector.outputs.alertRuleId
