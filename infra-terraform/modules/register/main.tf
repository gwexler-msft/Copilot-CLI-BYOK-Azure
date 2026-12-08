data "azurerm_subscription" "current" {}

data "azurerm_client_config" "current" {}

data "azurerm_log_analytics_workspace" "main" {
  name                = var.log_analytics_name
  resource_group_name = var.resource_group_name
}

locals {
  deploy_app = var.register.deploy
  acr_name   = substr("acr${replace("${var.name_prefix}${var.env_name}${var.suffix}", "-", "")}", 0, 50)
  kv_name    = substr("kvreg${replace(var.env_name, "-", "")}${var.suffix}", 0, 24)
  aca_name   = "cae-reg-${var.env_name}-${var.suffix}"
  app_name   = "ca-reg-${var.env_name}-${var.suffix}"
  tier_env = flatten([for i, mapping in concat([{ group_id = var.register.power_group_id, product_id = "byok-power" }], var.register.tier_map) : [
    { name = "Byok__TierMap__${i}__GroupId", value = mapping.group_id },
    { name = "Byok__TierMap__${i}__ProductId", value = mapping.product_id }
  ]])
}

resource "azurerm_user_assigned_identity" "register" {
  count               = local.deploy_app ? 1 : 0
  name                = "uami-register-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_role_definition" "register" {
  count       = local.deploy_app && var.deploy_rbac ? 1 : 0
  name        = "byok-register-${var.env_name}-${var.suffix}"
  description = "Least-privilege APIM product/subscription management for the BYOK register app"
  scope       = data.azurerm_subscription.current.id

  permissions {
    actions = [
      "Microsoft.ApiManagement/service/read",
      "Microsoft.ApiManagement/service/products/read",
      "Microsoft.ApiManagement/service/subscriptions/read",
      "Microsoft.ApiManagement/service/subscriptions/write",
      "Microsoft.ApiManagement/service/subscriptions/delete",
      "Microsoft.ApiManagement/service/subscriptions/listSecrets/action",
      "Microsoft.ApiManagement/service/subscriptions/regeneratePrimaryKey/action",
      "Microsoft.ApiManagement/service/subscriptions/regenerateSecondaryKey/action"
    ]
    not_actions = []
  }

  assignable_scopes = [data.azurerm_subscription.current.id]
}

resource "azurerm_role_assignment" "register_apim" {
  count              = local.deploy_app && var.deploy_rbac ? 1 : 0
  scope              = var.apim_id
  role_definition_id = azurerm_role_definition.register[0].role_definition_resource_id
  principal_id       = azurerm_user_assigned_identity.register[0].principal_id
  principal_type     = "ServicePrincipal"
}

resource "azurerm_key_vault" "register" {
  count                         = local.deploy_app ? 1 : 0
  name                          = local.kv_name
  location                      = var.location
  resource_group_name           = var.resource_group_name
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true
  soft_delete_retention_days    = 7
  public_network_access_enabled = !var.register.private_networking
  tags                          = var.tags

  network_acls {
    default_action = var.register.private_networking ? "Deny" : "Allow"
    bypass         = "AzureServices"
  }
}

resource "azurerm_role_assignment" "register_kv" {
  count                = local.deploy_app ? 1 : 0
  scope                = azurerm_key_vault.register[0].id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.register[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "register_kv_deployer" {
  count                = local.deploy_app && var.deployer_principal_id != "" ? 1 : 0
  scope                = azurerm_key_vault.register[0].id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = var.deployer_principal_id
}

resource "azurerm_key_vault_secret" "easy_auth" {
  count        = local.deploy_app && var.register.easy_auth_client_id != "" && var.register.easy_auth_client_secret != "" ? 1 : 0
  name         = "easy-auth-client-secret"
  value        = var.register.easy_auth_client_secret
  key_vault_id = azurerm_key_vault.register[0].id
  depends_on   = [azurerm_role_assignment.register_kv_deployer]
}

resource "azurerm_private_endpoint" "key_vault" {
  count               = local.deploy_app && var.register.private_networking ? 1 : 0
  name                = "pe-${local.kv_name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  subnet_id           = var.pe_subnet_id

  private_service_connection {
    name                           = "vault"
    private_connection_resource_id = azurerm_key_vault.register[0].id
    subresource_names              = ["vault"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = var.vault_dns_zone_id != "" ? [var.vault_dns_zone_id] : []
  }
}

resource "azurerm_container_registry" "main" {
  name                          = local.acr_name
  resource_group_name           = var.resource_group_name
  location                      = var.location
  sku                           = var.register.private_networking || var.register.acr_agent_pool.mode != "Disabled" ? "Premium" : "Standard"
  admin_enabled                 = false
  public_network_access_enabled = !(var.register.private_networking || var.register.acr_agent_pool.mode != "Disabled")
  tags                          = var.tags
}

resource "azurerm_private_endpoint" "acr" {
  count               = var.register.private_networking || var.register.acr_agent_pool.mode != "Disabled" ? 1 : 0
  name                = "pe-${local.acr_name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  subnet_id           = var.pe_subnet_id

  private_service_connection {
    name                           = "registry"
    private_connection_resource_id = azurerm_container_registry.main.id
    subresource_names              = ["registry"]
    is_manual_connection           = false
  }
}

resource "azurerm_role_assignment" "acr_pull" {
  count                = local.deploy_app && var.deploy_rbac ? 1 : 0
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.register[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azapi_resource" "acr_agent_pool" {
  count     = var.register.acr_agent_pool.mode != "Disabled" ? 1 : 0
  type      = "Microsoft.ContainerRegistry/registries/agentPools@2025-03-01-preview"
  name      = "agentpool"
  parent_id = azurerm_container_registry.main.id
  location  = var.location

  body = {
    properties = {
      count                          = var.register.acr_agent_pool.mode == "Idle" ? 0 : max(var.register.acr_agent_pool.count, 1)
      tier                           = var.register.acr_agent_pool.tier
      os                             = "Linux"
      virtualNetworkSubnetResourceId = var.pe_subnet_id
    }
  }
}

resource "azapi_resource" "container_environment" {
  count     = local.deploy_app ? 1 : 0
  type      = "Microsoft.App/managedEnvironments@2024-10-02-preview"
  name      = local.aca_name
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = var.location
  tags      = var.tags

  body = {
    properties = {
      workloadProfiles    = [{ name = "Consumption", workloadProfileType = "Consumption" }]
      publicNetworkAccess = var.register.private_networking ? "Disabled" : "Enabled"
      vnetConfiguration = var.register.vnet_integrated && var.infrastructure_subnet_id != "" ? {
        infrastructureSubnetId = var.infrastructure_subnet_id
        internal               = true
      } : null
      appLogsConfiguration = {
        destination = "log-analytics"
        logAnalyticsConfiguration = {
          customerId = data.azurerm_log_analytics_workspace.main.workspace_id
          sharedKey  = data.azurerm_log_analytics_workspace.main.primary_shared_key
        }
      }
    }
  }

  response_export_values = ["properties.defaultDomain", "properties.staticIp"]
}

resource "azurerm_private_dns_zone" "container_apps" {
  count               = local.deploy_app && var.register.private_networking ? 1 : 0
  name                = "privatelink.${var.location}.${var.aca_dns_suffix}"
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "container_apps" {
  count                 = length(azurerm_private_dns_zone.container_apps)
  name                  = "aca-${var.suffix}"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.container_apps[0].name
  virtual_network_id    = var.vnet_id
}

resource "azurerm_private_endpoint" "container_environment" {
  count               = local.deploy_app && var.register.private_networking ? 1 : 0
  name                = "pe-${local.aca_name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  subnet_id           = var.pe_subnet_id

  private_service_connection {
    name                           = "managedEnvironments"
    private_connection_resource_id = azapi_resource.container_environment[0].id
    subresource_names              = ["managedEnvironments"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [azurerm_private_dns_zone.container_apps[0].id]
  }
}

resource "azapi_resource" "container_app" {
  count     = local.deploy_app ? 1 : 0
  type      = "Microsoft.App/containerApps@2024-10-02-preview"
  name      = local.app_name
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = var.location
  tags      = var.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.register[0].id]
  }

  body = {
    properties = {
      managedEnvironmentId = azapi_resource.container_environment[0].id
      workloadProfileName  = "Consumption"
      configuration = {
        activeRevisionsMode = "Single"
        ingress = {
          external      = true
          targetPort    = 8080
          transport     = "auto"
          allowInsecure = false
        }
        registries = [{ server = azurerm_container_registry.main.login_server, identity = azurerm_user_assigned_identity.register[0].id }]
        secrets = var.register.easy_auth_client_id != "" ? [{
          name        = "easy-auth-client-secret"
          value       = var.register.easy_auth_secret_kv_uri == "" && var.register.easy_auth_client_secret != "" ? var.register.easy_auth_client_secret : null
          keyVaultUrl = var.register.easy_auth_secret_kv_uri != "" ? var.register.easy_auth_secret_kv_uri : (length(azurerm_key_vault_secret.easy_auth) > 0 ? "${azurerm_key_vault.register[0].vault_uri}secrets/easy-auth-client-secret" : null)
          identity    = azurerm_user_assigned_identity.register[0].id
        }] : []
      }
      template = {
        scale = { minReplicas = 1, maxReplicas = 3 }
        containers = [{
          name      = "register"
          image     = var.register.image
          resources = { cpu = 0.5, memory = "1Gi" }
          env = concat([
            { name = "ASPNETCORE_URLS", value = "http://+:8080" },
            { name = "Azure__SubscriptionId", value = data.azurerm_subscription.current.subscription_id },
            { name = "Azure__ResourceGroup", value = var.resource_group_name },
            { name = "Byok__ApimName", value = var.apim_name },
            { name = "Byok__GatewayUrl", value = var.apim_gateway_url },
            { name = "AZURE_CLIENT_ID", value = azurerm_user_assigned_identity.register[0].client_id },
            { name = "Azure__Cloud", value = var.cloud_env },
            { name = "Byok__AdminGroupId", value = var.register.admin_group_id },
            { name = "Byok__AutoModelId", value = "auto" },
            { name = "Byok__CommercialModels", value = var.commercial_models }
          ], local.tier_env)
        }]
      }
    }
  }

  depends_on             = [azurerm_role_assignment.acr_pull, azurerm_role_assignment.register_apim, azapi_resource.container_environment]
  response_export_values = ["properties.configuration.ingress.fqdn"]
}

resource "azapi_resource" "container_app_auth" {
  count     = local.deploy_app && var.register.easy_auth_client_id != "" ? 1 : 0
  type      = "Microsoft.App/containerApps/authConfigs@2024-10-02-preview"
  name      = "current"
  parent_id = azapi_resource.container_app[0].id

  body = {
    properties = {
      platform = { enabled = true }
      globalValidation = {
        unauthenticatedClientAction = "RedirectToLoginPage"
        redirectToProvider          = "azureactivedirectory"
      }
      identityProviders = {
        azureActiveDirectory = {
          enabled = true
          registration = {
            clientId                = var.register.easy_auth_client_id
            clientSecretSettingName = "easy-auth-client-secret"
            openIdIssuer            = "https://${var.entra_login_host}/${var.entra.tenant_id}/v2.0"
          }
          validation = {
            allowedAudiences = ["api://${var.register.easy_auth_client_id}"]
          }
        }
      }
      login = {
        tokenStore       = { enabled = true }
        cookieExpiration = { convention = "FixedTime", timeToExpiration = "01:00:00" }
      }
    }
  }
}
