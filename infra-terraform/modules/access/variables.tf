variable "name_prefix" { type = string }
variable "env_name" { type = string }
variable "suffix" { type = string }
variable "location" { type = string }
variable "resource_group_name" { type = string }
variable "network_options" { type = any }
variable "vm_subnet_id" { type = string }
variable "runner_subnet_id" { type = string }
variable "internal_dns_zone_id" { type = string }
variable "internal_dns_zone_name" { type = string }
variable "log_analytics_id" { type = string }
variable "apim_id" { type = string }
variable "cognitive_account_ids" { type = list(string) }
variable "test_vm" {
  type      = any
  sensitive = true
}
variable "github_runner" {
  type      = any
  sensitive = true
}
variable "entra_tenant_id" { type = string }
variable "cloud_env" { type = string }
variable "vault_hostname_suffix" { type = string }
variable "deployer_principal_id" { type = string }
variable "apim_gateway_host" { type = string }
variable "aci_subnet_id" { type = string }
variable "subkey_proxy_image" { type = string }
variable "shared_acr_id" { type = string }
variable "shared_acr_login_server" { type = string }
variable "private_endpoint_subnet_id" { type = string }
variable "vault_dns_zone_id" { type = string }
variable "private_client_access" { type = any }
variable "gateway_vnet_id" { type = string }
variable "apim_private_ip" { type = string }
variable "tags" { type = map(string) }
