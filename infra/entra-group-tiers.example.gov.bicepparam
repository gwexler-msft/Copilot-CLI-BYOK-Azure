using none

var applicationId = toLower(readEnvironmentVariable('BYOK_GATEWAY_API_APP_ID'))
var products = loadJsonContent('./apim-tier-catalog.example.json')
var groupTiers = filter(products, tier => startsWith(tier.name, 'byok-group-'))

param targetApplicationId = applicationId
param tierRoles = map(groupTiers, tier => {
  tier: tier.name
  groupDisplayName: tier.displayName
  role: {
    // Keep the namespace and inputs stable: quota changes must not replace role IDs.
    id: guid(applicationId, tier.name, 'byok-entra-tier-v1')
    allowedMemberTypes: ['User']
    description: 'Gateway tier ${tier.displayName}; limits are managed in the tier catalog.'
    displayName: tier.displayName
    isEnabled: true
    value: tier.displayName
  }
})
