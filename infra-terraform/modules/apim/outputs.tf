output "apim_id" { value = azapi_resource.service.id }
output "apim_name" { value = azapi_resource.service.name }
output "apim_gateway_url" { value = azapi_resource.service.output.properties.gatewayUrl }
output "apim_gateway_host" { value = replace(azapi_resource.service.output.properties.gatewayUrl, "https://", "") }
output "apim_principal_id" { value = azapi_resource.service.output.identity.principalId }
output "apim_private_ip" { value = azapi_resource.service.output.properties.privateIPAddresses[0] }
output "test_subscription_ids" { value = keys(azapi_resource.subscriptions) }
