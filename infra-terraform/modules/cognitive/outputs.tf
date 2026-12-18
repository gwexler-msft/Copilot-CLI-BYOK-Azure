output "aoai_account_id" { value = try(azapi_resource.aoai["primary"].id, "") }
output "foundry_account_id" { value = try(azapi_resource.foundry["primary"].id, "") }
output "account_ids" { value = compact(concat(values(azapi_resource.aoai)[*].id, values(azapi_resource.foundry)[*].id)) }
output "aoai_private_base_url" { value = var.deploy_aoai ? "https://${azapi_resource.aoai["primary"].name}.${var.openai_public_suffix}" : "" }
output "foundry_private_base_url" { value = var.deploy_foundry ? "https://${azapi_resource.foundry["primary"].name}.${var.openai_public_suffix}" : "" }
output "foundry_base_urls" { value = [for account in values(azapi_resource.foundry) : "https://${account.name}.${var.openai_public_suffix}"] }
output "aoai_base_urls" { value = [for account in values(azapi_resource.aoai) : "https://${account.name}.${var.openai_public_suffix}"] }
