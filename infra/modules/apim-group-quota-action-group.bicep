// Bootstrap only. Quota-alert deployments reference this group without managing its recipients.

@export()
type quotaWarningEmailReceiver = {
  @minLength(1)
  name: string
  @minLength(3)
  emailAddress: string
  useCommonAlertSchema: bool
}

@description('Dedicated customer-managed Azure Monitor action group for monthly group-quota warnings.')
param actionGroupName string

@minLength(1)
@maxLength(12)
param actionGroupShortName string = 'BYOKQuota'

@description('An empty bootstrap creates no notification destination. Customer admins must add recipients before delivery is ready.')
param emailReceivers quotaWarningEmailReceiver[] = []

param enabled bool = true

param tags object = {}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: actionGroupName
  location: 'global'
  tags: tags
  properties: {
    groupShortName: actionGroupShortName
    enabled: enabled
    emailReceivers: emailReceivers
  }
}

output actionGroupId string = actionGroup.id
output notificationDeliveryReady bool = enabled && !empty(emailReceivers)
output configuredEmailReceiverCount int = length(emailReceivers)
