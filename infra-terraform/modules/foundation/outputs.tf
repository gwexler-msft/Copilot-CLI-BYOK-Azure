output "log_analytics_id" { value = azurerm_log_analytics_workspace.main.id }
output "log_analytics_name" { value = azurerm_log_analytics_workspace.main.name }
output "log_analytics_customer_id" { value = azurerm_log_analytics_workspace.main.workspace_id }
output "app_insights_id" { value = azurerm_application_insights.main.id }
output "app_insights_connection_string" {
  value     = azurerm_application_insights.main.connection_string
  sensitive = true
}
output "vnet_id" { value = azurerm_virtual_network.main.id }
output "apim_subnet_id" { value = azurerm_subnet.apim.id }
output "private_endpoint_subnet_id" { value = azurerm_subnet.private_endpoints.id }
output "vm_subnet_id" { value = try(azurerm_subnet.vm[0].id, "") }
output "runner_subnet_id" { value = try(azurerm_subnet.runner[0].id, "") }
output "aci_subnet_id" { value = try(azurerm_subnet.aci[0].id, "") }
output "register_environment_subnet_id" { value = try(azurerm_subnet.register_environment[0].id, "") }
output "openai_dns_zone_id" { value = azurerm_private_dns_zone.openai.id }
output "cognitive_dns_zone_id" { value = azurerm_private_dns_zone.cognitive.id }
output "ai_dns_zone_id" { value = try(azurerm_private_dns_zone.ai[0].id, "") }
output "vault_dns_zone_id" { value = try(azurerm_private_dns_zone.vault[0].id, "") }
output "internal_dns_zone_id" { value = azurerm_private_dns_zone.internal.id }
output "internal_dns_zone_name" { value = azurerm_private_dns_zone.internal.name }
