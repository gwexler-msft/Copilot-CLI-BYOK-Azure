variable "name_prefix" { type = string }
variable "env_name" { type = string }
variable "suffix" { type = string }
variable "location" { type = string }
variable "resource_group_name" { type = string }
variable "apim_sku" { type = string }
variable "apim_publisher_email" { type = string }
variable "apim_publisher_name" { type = string }
variable "apim_subnet_id" { type = string }
variable "vnet_id" { type = string }
variable "apim_dns_zone" { type = string }
variable "app_insights_id" { type = string }
variable "app_insights_connection_string" {
  type      = string
  sensitive = true
}
variable "log_analytics_id" { type = string }
variable "deploy_aoai" { type = bool }
variable "deploy_foundry" { type = bool }
variable "deploy_anthropic_route" { type = bool }
variable "deploy_test_subscriptions" { type = bool }
variable "deploy_backend_pool" { type = bool }
variable "aoai_private_base_url" { type = string }
variable "foundry_private_base_url" { type = string }
variable "cognitive_audience" { type = string }
variable "cognitive_account_ids" { type = list(string) }
variable "assign_cognitive_rbac" { type = bool }
variable "playground_principal_ids" { type = list(string) }
variable "playground_principal_type" { type = string }
variable "deployer_principal_id" { type = string }
variable "entra" { type = any }
variable "entra_login_host" { type = string }
variable "auth_mode" { type = string }
variable "caller_auth" { type = any }
variable "routing" { type = any }
variable "commercial_foundry" {
  type      = any
  sensitive = true
}
variable "deploy_foundry_commercial" { type = bool }
variable "product_tiers" { type = list(any) }
variable "test_subscriptions" { type = list(any) }
variable "jwt_limits" { type = any }
variable "mini_exposed_name" { type = string }
variable "full_exposed_name" { type = string }
variable "backend_pool" { type = any }
variable "response_owner_keys" {
  type      = any
  sensitive = true
}
variable "group_quota_monitoring" { type = any }
variable "tags" { type = map(string) }
