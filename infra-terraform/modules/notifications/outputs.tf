output "job_id" { value = azapi_resource.job.id }
output "workload_identity_id" { value = azurerm_user_assigned_identity.workload.id }
output "health_identity_id" { value = azurerm_user_assigned_identity.health.id }
output "health_rule_id" { value = try(azapi_resource.health_alert[0].id, "") }
