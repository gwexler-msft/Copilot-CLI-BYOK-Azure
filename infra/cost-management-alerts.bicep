targetScope = 'subscription'

param resourceGroupName string
param actionGroupId string
param subscriptionBudgetAmount int
param resourceGroupBudgetAmount int
param startDate string
param endDate string

resource subscriptionBudget 'Microsoft.Consumption/budgets@2023-11-01' = {
  name: 'subscription-monthly-cost'
  properties: {
    category: 'Cost'
    amount: subscriptionBudgetAmount
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: startDate
      endDate: endDate
    }
    notifications: {
      Actual80: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 80
        contactEmails: []
        contactGroups: [actionGroupId]
        thresholdType: 'Actual'
      }
      Actual100: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        contactEmails: []
        contactGroups: [actionGroupId]
        thresholdType: 'Actual'
      }
      Actual110: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 110
        contactEmails: []
        contactGroups: [actionGroupId]
        thresholdType: 'Actual'
      }
      Forecast100: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        contactEmails: []
        contactGroups: [actionGroupId]
        thresholdType: 'Forecasted'
      }
    }
  }
}

module resourceGroupBudget 'modules/cost-management-resource-group-budget.bicep' = {
  name: 'resource-group-monthly-cost'
  scope: resourceGroup(resourceGroupName)
  params: {
    budgetName: 'resource-group-monthly-cost'
    amount: resourceGroupBudgetAmount
    startDate: startDate
    endDate: endDate
    actionGroupId: actionGroupId
  }
}

output subscriptionBudgetId string = subscriptionBudget.id
output resourceGroupBudgetId string = resourceGroupBudget.outputs.budgetId
