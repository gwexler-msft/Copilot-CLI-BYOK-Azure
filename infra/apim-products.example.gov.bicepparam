using './modules/apim-products.bicep'

param apimName = readEnvironmentVariable('APIM_NAME')
param productTiers = loadJsonContent('./apim-tier-catalog.example.json')
param apiNames = [
  'copilot-byok-foundry'
]
