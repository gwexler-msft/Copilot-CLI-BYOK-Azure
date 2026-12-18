variable "name_prefix" { type = string }
variable "env_name" { type = string }
variable "suffix" { type = string }
variable "location" { type = string }
variable "resource_group_name" { type = string }
variable "register" {
  type      = any
  sensitive = true
}
variable "entra" { type = any }
variable "cloud_env" { type = string }
variable "entra_login_host" { type = string }
variable "apim_id" { type = string }
variable "apim_name" { type = string }
variable "apim_gateway_url" { type = string }
variable "log_analytics_name" { type = string }
variable "vnet_id" { type = string }
variable "pe_subnet_id" { type = string }
variable "infrastructure_subnet_id" { type = string }
variable "vault_dns_zone_id" { type = string }
variable "aca_dns_suffix" { type = string }
variable "deployer_principal_id" { type = string }
variable "deploy_rbac" { type = bool }
variable "commercial_models" { type = string }
variable "tags" { type = map(string) }
