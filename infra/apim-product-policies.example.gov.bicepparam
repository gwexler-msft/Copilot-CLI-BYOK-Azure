using './modules/apim-product-policies.bicep'

var catalog = loadJsonContent('./apim-tier-catalog.example.json')

param apimName = readEnvironmentVariable('APIM_NAME')
param productTiers = filter(catalog, tier => startsWith(tier.name, 'byok-group-') || (contains(['byok-standard', 'byok-power'], tier.name) && tier.?monthlyGroupTokenQuota != null))
