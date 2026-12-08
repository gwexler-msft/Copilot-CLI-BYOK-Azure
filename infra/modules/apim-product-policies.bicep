import { configureNativeMonthlyQuotas, nativeProductTierConfig, renderNativeProductPolicy } from './apim-products.bicep'

param apimName string
param monthlyGroupQuotasEnabled bool = true

@description('Exact existing products whose policies are approved for update. Does not create/update products, subscriptions or API links.')
param productTiers nativeProductTierConfig[]

resource apim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: apimName
}

resource products 'Microsoft.ApiManagement/service/products@2024-05-01' existing = [for tier in productTiers: {
  parent: apim
  name: tier.name
}]

@batchSize(1)
resource policies 'Microsoft.ApiManagement/service/products/policies@2024-05-01' = [for (tier, index) in productTiers: {
  parent: products[index]
  name: 'policy'
  properties: {
    format: 'xml'
    value: renderNativeProductPolicy(configureNativeMonthlyQuotas([tier], monthlyGroupQuotasEnabled)[0])
  }
}]

output productNames array = [for tier in productTiers: tier.name]
