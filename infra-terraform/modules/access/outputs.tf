output "vm_name" { value = try(azurerm_windows_virtual_machine.test[0].name, "") }
output "vm_private_ip" { value = try(azurerm_network_interface.vm[0].private_ip_address, "") }
output "runner_identity_principal_id" { value = try(azurerm_user_assigned_identity.runner[0].principal_id, "") }
output "runner_job_name" { value = try(azapi_resource.runner_job[0].name, "") }
output "subkey_proxy_base_url" { value = var.network_options.deploy_foundry_subkey_proxy ? "http://proxy.${var.internal_dns_zone_name}:8080/openai/v1" : "" }
