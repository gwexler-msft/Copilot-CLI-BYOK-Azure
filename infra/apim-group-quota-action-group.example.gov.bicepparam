using './modules/apim-group-quota-action-group.bicep'

// One-time bootstrap only. Do not redeploy an empty receiver list after admins configure recipients.
param actionGroupName = 'ag-byok-group-quota-prod'
param actionGroupShortName = 'BYOKQuota'
param tags = {
  purpose: 'byok-group-monthly-quota-warnings'
}
