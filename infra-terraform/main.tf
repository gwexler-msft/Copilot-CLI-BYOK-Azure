data "azurerm_client_config" "current" {}

data "azurerm_subscription" "current" {
  subscription_id = data.azurerm_client_config.current.subscription_id
}

locals {
  cloud = {
    openai_dns_zone    = var.cloud_env == "AzureUSGovernment" ? "privatelink.openai.azure.us" : "privatelink.openai.azure.com"
    cognitive_dns_zone = var.cloud_env == "AzureUSGovernment" ? "privatelink.cognitiveservices.azure.us" : "privatelink.cognitiveservices.azure.com"
    ai_dns_zone        = var.cloud_env == "AzureUSGovernment" ? "" : "privatelink.services.ai.azure.com"
    openai_suffix      = var.cloud_env == "AzureUSGovernment" ? "openai.azure.us" : "openai.azure.com"
    audience           = var.cloud_env == "AzureUSGovernment" ? "https://cognitiveservices.azure.us" : "https://cognitiveservices.azure.com"
    entra_login_host   = var.cloud_env == "AzureUSGovernment" ? "login.microsoftonline.us" : "login.microsoftonline.com"
    apim_dns_zone      = var.cloud_env == "AzureUSGovernment" ? "azure-api.us" : "azure-api.net"
    vault_dns_zone     = var.cloud_env == "AzureUSGovernment" ? "privatelink.vaultcore.usgovcloudapi.net" : "privatelink.vaultcore.azure.net"
    aca_dns_zone       = var.cloud_env == "AzureUSGovernment" ? "azurecontainerapps.us" : "azurecontainerapps.io"
  }
  suffix              = substr(random_string.suffix.result, 0, 6)
  resource_group_name = var.resource_group_name != "" ? var.resource_group_name : "rg-${var.name_prefix}-${var.env_name}"
  vnet_base           = join(".", slice(split(".", var.vnet_cidr), 0, 2))
  effective_network_options = merge(var.network_options, {
    deploy_test_vm     = var.deploy_test_stack && var.network_options.deploy_test_vm
    deploy_nat_gateway = var.deploy_test_stack && var.network_options.deploy_nat_gateway
    restrict_vm_egress = var.deploy_test_stack && var.network_options.restrict_vm_egress
  })
}

resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
  keepers = {
    subscription = data.azurerm_subscription.current.subscription_id
    environment  = var.env_name
    location     = var.location
  }
}

resource "azurerm_resource_group" "main" {
  name     = local.resource_group_name
  location = var.location
  tags     = var.tags
}

module "foundation" {
  source = "./modules/foundation"

  name_prefix         = var.name_prefix
  env_name            = var.env_name
  suffix              = local.suffix
  location            = var.location
  resource_group_name = azurerm_resource_group.main.name
  vnet_cidr           = var.vnet_cidr
  vnet_base           = local.vnet_base
  cloud               = local.cloud
  network_options = merge(local.effective_network_options, {
    deploy_register_environment_subnet = var.register.vnet_integrated
  })
  tags = var.tags
}

module "cognitive" {
  source = "./modules/cognitive"

  deploy_aoai                      = var.deploy_aoai
  deploy_foundry                   = var.deploy_foundry
  deploy_backend_pool              = var.deploy_backend_pool
  name_prefix                      = var.name_prefix
  env_name                         = var.env_name
  suffix                           = local.suffix
  location                         = var.location
  resource_group_name              = azurerm_resource_group.main.name
  private_endpoint_subnet_id       = module.foundation.private_endpoint_subnet_id
  openai_dns_zone_id               = module.foundation.openai_dns_zone_id
  cognitive_dns_zone_id            = module.foundation.cognitive_dns_zone_id
  ai_dns_zone_id                   = module.foundation.ai_dns_zone_id
  openai_public_suffix             = local.cloud.openai_suffix
  model                            = var.model
  mini_model                       = var.mini_model
  additional_models                = var.additional_models
  rai_policy_name                  = var.rai_policy_name
  foundry_allow_project_management = var.foundry_allow_project_management
  foundry_regions                  = var.foundry_regions
  aoai_regions                     = var.aoai_regions
  tags                             = var.tags
}

module "apim" {
  source = "./modules/apim"

  name_prefix                    = var.name_prefix
  env_name                       = var.env_name
  suffix                         = local.suffix
  location                       = var.location
  resource_group_name            = azurerm_resource_group.main.name
  apim_sku                       = var.apim_sku
  apim_publisher_email           = var.apim_publisher_email
  apim_publisher_name            = var.apim_publisher_name
  apim_subnet_id                 = module.foundation.apim_subnet_id
  vnet_id                        = module.foundation.vnet_id
  apim_dns_zone                  = local.cloud.apim_dns_zone
  app_insights_id                = module.foundation.app_insights_id
  app_insights_connection_string = module.foundation.app_insights_connection_string
  log_analytics_id               = module.foundation.log_analytics_id
  deploy_aoai                    = var.deploy_aoai
  deploy_foundry                 = var.deploy_foundry
  deploy_anthropic_route         = var.deploy_anthropic_route
  deploy_test_subscriptions      = var.deploy_test_subscriptions
  deploy_backend_pool            = var.deploy_backend_pool
  aoai_private_base_url          = module.cognitive.aoai_private_base_url
  foundry_private_base_url       = module.cognitive.foundry_private_base_url
  cognitive_audience             = local.cloud.audience
  cognitive_account_ids          = module.cognitive.account_ids
  assign_cognitive_rbac          = var.assign_aoai_rbac || var.deploy_backend_pool
  playground_principal_ids       = var.playground_principal_ids
  playground_principal_type      = var.playground_principal_type
  deployer_principal_id          = var.deployer_principal_id
  entra                          = var.entra
  entra_login_host               = local.cloud.entra_login_host
  auth_mode                      = var.auth_mode
  caller_auth                    = var.caller_auth
  routing                        = var.routing
  commercial_foundry             = var.commercial_foundry
  deploy_foundry_commercial      = var.deploy_foundry_commercial
  product_tiers                  = var.product_tiers
  test_subscriptions             = var.test_subscriptions
  jwt_limits                     = var.jwt_limits
  mini_exposed_name              = var.mini_model.exposed_name
  full_exposed_name              = coalesce(var.model.foundry_exposed_name, var.model.exposed_name)
  backend_pool                   = var.backend_pool
  response_owner_keys            = var.response_owner_keys
  group_quota_monitoring         = var.group_quota_monitoring
  tags                           = var.tags
}

module "access" {
  count  = local.effective_network_options.deploy_test_vm || local.effective_network_options.deploy_gh_runner || local.effective_network_options.deploy_foundry_subkey_proxy || var.private_client_access.deploy ? 1 : 0
  source = "./modules/access"

  name_prefix                = var.name_prefix
  env_name                   = var.env_name
  suffix                     = local.suffix
  location                   = var.location
  resource_group_name        = azurerm_resource_group.main.name
  network_options            = local.effective_network_options
  vm_subnet_id               = module.foundation.vm_subnet_id
  runner_subnet_id           = module.foundation.runner_subnet_id
  internal_dns_zone_id       = module.foundation.internal_dns_zone_id
  internal_dns_zone_name     = module.foundation.internal_dns_zone_name
  log_analytics_id           = module.foundation.log_analytics_id
  apim_id                    = module.apim.apim_id
  cognitive_account_ids      = module.cognitive.account_ids
  test_vm                    = var.test_vm
  github_runner              = var.github_runner
  entra_tenant_id            = var.entra.tenant_id
  cloud_env                  = var.cloud_env
  vault_hostname_suffix      = var.cloud_env == "AzureUSGovernment" ? "vault.usgovcloudapi.net" : "vault.azure.net"
  deployer_principal_id      = var.deployer_principal_id
  apim_gateway_host          = module.apim.apim_gateway_host
  aci_subnet_id              = module.foundation.aci_subnet_id
  subkey_proxy_image         = var.subkey_proxy_image
  shared_acr_id              = try(module.register[0].acr_id, "")
  shared_acr_login_server    = try(module.register[0].acr_login_server, "")
  private_endpoint_subnet_id = module.foundation.private_endpoint_subnet_id
  vault_dns_zone_id          = module.foundation.vault_dns_zone_id
  private_client_access      = var.private_client_access
  gateway_vnet_id            = module.foundation.vnet_id
  apim_private_ip            = module.apim.apim_private_ip
  tags                       = var.tags
}

module "register" {
  count  = var.register.deploy || var.github_runner.use_acr_runner_image ? 1 : 0
  source = "./modules/register"

  name_prefix              = var.name_prefix
  env_name                 = var.env_name
  suffix                   = local.suffix
  location                 = var.location
  resource_group_name      = azurerm_resource_group.main.name
  register                 = var.register
  entra                    = var.entra
  cloud_env                = var.cloud_env
  entra_login_host         = local.cloud.entra_login_host
  apim_id                  = module.apim.apim_id
  apim_name                = module.apim.apim_name
  apim_gateway_url         = module.apim.apim_gateway_url
  log_analytics_name       = module.foundation.log_analytics_name
  vnet_id                  = module.foundation.vnet_id
  pe_subnet_id             = module.foundation.private_endpoint_subnet_id
  infrastructure_subnet_id = module.foundation.register_environment_subnet_id
  vault_dns_zone_id        = module.foundation.vault_dns_zone_id
  aca_dns_suffix           = local.cloud.aca_dns_zone
  deployer_principal_id    = var.deployer_principal_id
  deploy_rbac              = true
  commercial_models        = var.routing.commercial_models
  tags                     = var.tags
}

module "notifications" {
  count  = var.notifications.deploy ? 1 : 0
  source = "./modules/notifications"

  name_prefix         = var.name_prefix
  location            = var.location
  resource_group_name = azurerm_resource_group.main.name
  notifications       = var.notifications
  tags                = var.tags
}
