targetScope = 'resourceGroup'

param budgetName string
param amount int
param startDate string
param endDate string
param actionGroupId string

resource budget 'Microsoft.Consumption/budgets@2023-11-01' = {
  name: budgetName
  properties: {
    category: 'Cost'
    amount: amount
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

output budgetId string = budget.id
