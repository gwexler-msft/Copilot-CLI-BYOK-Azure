data "azurerm_client_config" "current" {}

data "azurerm_subscription" "current" {}

data "azurerm_log_analytics_workspace" "main" {
  name                = regex("/workspaces/([^/]+)$", var.log_analytics_id)[0]
  resource_group_name = var.resource_group_name
}

resource "random_password" "vm" {
  count   = var.network_options.deploy_test_vm && var.test_vm.admin_password == "" ? 1 : 0
  length  = 24
  special = true
}

resource "azurerm_network_interface" "vm" {
  count               = var.network_options.deploy_test_vm ? 1 : 0
  name                = "nic-${var.name_prefix}-test-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = var.vm_subnet_id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_windows_virtual_machine" "test" {
  count                 = var.network_options.deploy_test_vm ? 1 : 0
  name                  = substr("vm-${var.name_prefix}-test-${var.suffix}", 0, 15)
  location              = var.location
  resource_group_name   = var.resource_group_name
  size                  = var.test_vm.vm_size
  admin_username        = var.test_vm.admin_username
  admin_password        = var.test_vm.admin_password != "" ? var.test_vm.admin_password : random_password.vm[0].result
  network_interface_ids = [azurerm_network_interface.vm[0].id]

  identity {
    type = "SystemAssigned"
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
  }

  source_image_reference {
    publisher = "MicrosoftWindowsServer"
    offer     = "WindowsServer"
    sku       = "2022-datacenter-g2"
    version   = "latest"
  }

  tags = var.tags
}

resource "azurerm_virtual_machine_extension" "aad_login" {
  count                      = var.network_options.deploy_test_vm ? 1 : 0
  name                       = "AADLoginForWindows"
  virtual_machine_id         = azurerm_windows_virtual_machine.test[0].id
  publisher                  = "Microsoft.Azure.ActiveDirectory"
  type                       = "AADLoginForWindows"
  type_handler_version       = "2.0"
  auto_upgrade_minor_version = true
}

resource "azurerm_role_assignment" "vm_admin" {
  count                = var.network_options.deploy_test_vm && var.test_vm.aad_login_principal_id != "" ? 1 : 0
  scope                = azurerm_windows_virtual_machine.test[0].id
  role_definition_name = "Virtual Machine Administrator Login"
  principal_id         = var.test_vm.aad_login_principal_id
  principal_type       = var.test_vm.aad_login_principal_type
}

resource "azurerm_public_ip" "bastion" {
  count               = var.network_options.deploy_test_vm ? 1 : 0
  name                = "pip-bas-${var.name_prefix}-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azapi_resource" "bastion" {
  count     = var.network_options.deploy_test_vm ? 1 : 0
  type      = "Microsoft.Network/bastionHosts@2024-01-01"
  name      = "bas-${var.name_prefix}-${var.env_name}-${var.suffix}"
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = var.location

  body = {
    sku = { name = "Basic" }
    properties = {
      ipConfigurations = [{
        name = "IpConf"
        properties = {
          subnet          = { id = "${split("/subnets/", var.vm_subnet_id)[0]}/subnets/AzureBastionSubnet" }
          publicIPAddress = { id = azurerm_public_ip.bastion[0].id }
        }
      }]
    }
  }
}

resource "azurerm_user_assigned_identity" "runner" {
  count               = var.network_options.deploy_gh_runner ? 1 : 0
  name                = "uami-gh-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_federated_identity_credential" "runner" {
  for_each = var.network_options.deploy_gh_runner ? toset(length(nonsensitive(var.github_runner.fic_env_subjects)) > 0 ? nonsensitive(var.github_runner.fic_env_subjects) : [var.env_name]) : []

  name                = "gh-${replace(each.key, "/", "-")}-${var.suffix}"
  resource_group_name = var.resource_group_name
  parent_id           = azurerm_user_assigned_identity.runner[0].id
  audience            = ["api://AzureADTokenExchange"]
  issuer              = "https://token.actions.githubusercontent.com"
  subject             = "repo:${var.github_runner.repository}:environment:${each.key}"
}

resource "azurerm_key_vault" "runner" {
  count                         = var.network_options.deploy_gh_runner ? 1 : 0
  name                          = substr("kvrun${replace(var.env_name, "-", "")}${var.suffix}", 0, 24)
  location                      = var.location
  resource_group_name           = var.resource_group_name
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true
  purge_protection_enabled      = false
  soft_delete_retention_days    = 7
  public_network_access_enabled = !var.github_runner.deploy_kv_private_endpoint
  tags                          = var.tags

  network_acls {
    default_action = var.github_runner.deploy_kv_private_endpoint ? "Deny" : "Allow"
    bypass         = "AzureServices"
  }
}

resource "azurerm_role_assignment" "runner_kv_user" {
  count                = var.network_options.deploy_gh_runner ? 1 : 0
  scope                = azurerm_key_vault.runner[0].id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.runner[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "runner_kv_deployer" {
  count                = var.network_options.deploy_gh_runner && var.deployer_principal_id != "" ? 1 : 0
  scope                = azurerm_key_vault.runner[0].id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = var.deployer_principal_id
}

resource "azurerm_key_vault_secret" "runner" {
  count        = var.network_options.deploy_gh_runner && (var.github_runner.app_private_key != "" || var.github_runner.pat != "") ? 1 : 0
  name         = var.github_runner.auth_mode == "app" ? "gh-app-key" : "gh-pat"
  value        = var.github_runner.auth_mode == "app" ? var.github_runner.app_private_key : var.github_runner.pat
  key_vault_id = azurerm_key_vault.runner[0].id
  depends_on   = [azurerm_role_assignment.runner_kv_deployer]
}

resource "azurerm_private_endpoint" "runner_kv" {
  count               = var.network_options.deploy_gh_runner && var.github_runner.deploy_kv_private_endpoint ? 1 : 0
  name                = "pe-${azurerm_key_vault.runner[0].name}"
  location            = var.location
  resource_group_name = var.resource_group_name
  subnet_id           = var.private_endpoint_subnet_id

  private_service_connection {
    name                           = "vault"
    private_connection_resource_id = azurerm_key_vault.runner[0].id
    subresource_names              = ["vault"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [var.vault_dns_zone_id]
  }
}

resource "azapi_resource" "runner_environment" {
  count     = var.network_options.deploy_gh_runner ? 1 : 0
  type      = "Microsoft.App/managedEnvironments@2024-10-02-preview"
  name      = "cae-runner-${var.env_name}-${var.suffix}"
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = var.location

  body = {
    properties = {
      workloadProfiles  = [{ name = "Consumption", workloadProfileType = "Consumption" }]
      vnetConfiguration = { infrastructureSubnetId = var.runner_subnet_id }
      appLogsConfiguration = {
        destination = "log-analytics"
        logAnalyticsConfiguration = {
          customerId = data.azurerm_log_analytics_workspace.main.workspace_id
          sharedKey  = data.azurerm_log_analytics_workspace.main.primary_shared_key
        }
      }
    }
  }
}

resource "azapi_resource" "runner_job" {
  count     = var.network_options.deploy_gh_runner ? 1 : 0
  type      = "Microsoft.App/jobs@2024-10-02-preview"
  name      = "caj-ghrunner-${var.env_name}-${var.suffix}"
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = var.location

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.runner[0].id]
  }

  body = {
    properties = {
      environmentId       = azapi_resource.runner_environment[0].id
      workloadProfileName = "Consumption"
      configuration = {
        triggerType       = "Event"
        replicaTimeout    = 21600
        replicaRetryLimit = 0
        eventTriggerConfig = {
          parallelism            = 1
          replicaCompletionCount = 1
          scale = {
            minExecutions   = 0
            maxExecutions   = var.github_runner.max_runners
            pollingInterval = 30
            rules = [{ name = "github-runner", type = "github-runner", metadata = {
              runnerScope = "repo"
              owner       = split("/", var.github_runner.repository)[0]
              repos       = split("/", var.github_runner.repository)[1]
              labels      = var.github_runner.labels != "" ? var.github_runner.labels : var.env_name
            }, auth = [{ secretRef = "gh-token", triggerParameter = "personalAccessToken" }] }]
          }
        }
        registries = var.shared_acr_login_server != "" ? [{ server = var.shared_acr_login_server, identity = azurerm_user_assigned_identity.runner[0].id }] : []
        secrets = var.github_runner.secret_from_key_vault ? [{
          name        = "gh-token"
          keyVaultUrl = var.github_runner.auth_mode == "app" ? "https://${azurerm_key_vault.runner[0].name}.${var.vault_hostname_suffix}/secrets/gh-app-key" : "https://${azurerm_key_vault.runner[0].name}.${var.vault_hostname_suffix}/secrets/gh-pat"
          identity    = azurerm_user_assigned_identity.runner[0].id
        }] : [{ name = "gh-token", value = var.github_runner.auth_mode == "app" ? var.github_runner.app_private_key : var.github_runner.pat }]
      }
      template = {
        containers = [{
          name      = "github-runner"
          image     = var.github_runner.use_acr_runner_image ? "${var.shared_acr_login_server}/github-runner:${var.github_runner.image_tag}" : var.github_runner.image
          resources = { cpu = 0.5, memory = "1Gi" }
          env = [
            { name = "REPO_URL", value = "https://github.com/${var.github_runner.repository}" },
            { name = "RUNNER_SCOPE", value = "repo" },
            { name = "LABELS", value = var.github_runner.labels != "" ? var.github_runner.labels : var.env_name },
            { name = "EPHEMERAL", value = "true" }
          ]
        }]
      }
    }
  }

  depends_on = [azurerm_role_assignment.runner_kv_user, azurerm_key_vault_secret.runner]
}

resource "azurerm_role_assignment" "runner_acr" {
  count                = var.network_options.deploy_gh_runner && var.shared_acr_id != "" ? 1 : 0
  scope                = var.shared_acr_id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.runner[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "runner_apim" {
  count                = var.network_options.deploy_gh_runner ? 1 : 0
  scope                = var.apim_id
  role_definition_name = "API Management Service Reader"
  principal_id         = azurerm_user_assigned_identity.runner[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "runner_log_analytics" {
  count                = var.network_options.deploy_gh_runner ? 1 : 0
  scope                = var.log_analytics_id
  role_definition_name = "Log Analytics Reader"
  principal_id         = azurerm_user_assigned_identity.runner[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "runner_cognitive" {
  for_each             = var.network_options.deploy_gh_runner ? toset(var.cognitive_account_ids) : []
  scope                = each.value
  role_definition_name = "Cognitive Services User"
  principal_id         = azurerm_user_assigned_identity.runner[0].principal_id
  principal_type       = "ServicePrincipal"
}

locals {
  nginx_conf = replace(replace(replace(file("${path.module}/../../../samples/byok-proxy/nginx.containerapp.conf"), "    location / {\n        return 404;\n    }", ""), "__APIM_PRIVATE_IP__", var.apim_gateway_host), "__APIM_GATEWAY_HOST__", var.apim_gateway_host)
}

resource "azapi_resource" "subkey_proxy" {
  count     = var.network_options.deploy_foundry_subkey_proxy ? 1 : 0
  type      = "Microsoft.ContainerInstance/containerGroups@2023-05-01"
  name      = substr("aci-${var.name_prefix}-subkeyproxy-${var.env_name}-${var.suffix}", 0, 63)
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = var.location

  body = {
    properties = {
      osType        = "Linux"
      restartPolicy = "Always"
      subnetIds     = [{ id = var.aci_subnet_id }]
      ipAddress = {
        type  = "Private"
        ports = [{ protocol = "TCP", port = 8080 }]
      }
      volumes = [{
        name = "nginxconf"
        secret = {
          "default.conf"          = base64encode(local.nginx_conf)
          "nginx-credentials.mjs" = base64encode(file("${path.module}/../../../samples/byok-proxy/nginx-credentials.mjs"))
        }
      }]
      containers = [{
        name = "nginx"
        properties = {
          image        = var.subkey_proxy_image
          command      = ["nginx", "-g", "load_module /usr/lib/nginx/modules/ngx_http_js_module.so; daemon off;"]
          ports        = [{ protocol = "TCP", port = 8080 }]
          resources    = { requests = { cpu = 0.5, memoryInGB = 0.5 } }
          volumeMounts = [{ name = "nginxconf", mountPath = "/etc/nginx/conf.d", readOnly = true }]
        }
      }]
    }
  }

  response_export_values = ["properties.ipAddress.ip"]
}

resource "azurerm_private_dns_a_record" "proxy" {
  count               = var.network_options.deploy_foundry_subkey_proxy ? 1 : 0
  name                = "proxy"
  zone_name           = var.internal_dns_zone_name
  resource_group_name = var.resource_group_name
  ttl                 = 60
  records             = [azapi_resource.subkey_proxy[0].output.properties.ipAddress.ip]
}

resource "azurerm_user_assigned_identity" "proxy_dns_reconciler" {
  count               = var.network_options.deploy_foundry_subkey_proxy && var.network_options.deploy_proxy_dns_reconciler && var.network_options.deploy_gh_runner && var.shared_acr_id != "" ? 1 : 0
  name                = substr("id-${var.name_prefix}-proxydnsjob-${var.env_name}-${var.suffix}", 0, 128)
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_role_assignment" "proxy_dns_acr" {
  count                = length(azurerm_user_assigned_identity.proxy_dns_reconciler)
  scope                = var.shared_acr_id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.proxy_dns_reconciler[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "proxy_dns_aci" {
  count                = length(azurerm_user_assigned_identity.proxy_dns_reconciler)
  scope                = azapi_resource.subkey_proxy[0].id
  role_definition_name = "Reader"
  principal_id         = azurerm_user_assigned_identity.proxy_dns_reconciler[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "proxy_dns_zone" {
  count                = length(azurerm_user_assigned_identity.proxy_dns_reconciler)
  scope                = var.internal_dns_zone_id
  role_definition_name = "Private DNS Zone Contributor"
  principal_id         = azurerm_user_assigned_identity.proxy_dns_reconciler[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azapi_resource" "proxy_dns_job" {
  count     = length(azurerm_user_assigned_identity.proxy_dns_reconciler)
  type      = "Microsoft.App/jobs@2024-10-02-preview"
  name      = substr("caj-proxydns-${var.env_name}-${var.suffix}", 0, 32)
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = var.location
  tags      = var.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.proxy_dns_reconciler[0].id]
  }

  body = {
    properties = {
      environmentId       = azapi_resource.runner_environment[0].id
      workloadProfileName = "Consumption"
      configuration = {
        triggerType       = "Schedule"
        replicaTimeout    = 300
        replicaRetryLimit = 1
        scheduleTriggerConfig = {
          cronExpression         = "*/15 * * * *"
          parallelism            = 1
          replicaCompletionCount = 1
        }
        registries = [{ server = var.shared_acr_login_server, identity = azurerm_user_assigned_identity.proxy_dns_reconciler[0].id }]
      }
      template = {
        containers = [{
          name      = "reconcile"
          image     = "${var.shared_acr_login_server}/proxy-dns-reconciler:latest"
          resources = { cpu = 0.25, memory = "0.5Gi" }
          env = [
            { name = "AZ_CLOUD", value = var.cloud_env },
            { name = "MI_CLIENT_ID", value = azurerm_user_assigned_identity.proxy_dns_reconciler[0].client_id },
            { name = "SUBSCRIPTION_ID", value = data.azurerm_subscription.current.subscription_id },
            { name = "RG", value = var.resource_group_name },
            { name = "CG", value = azapi_resource.subkey_proxy[0].name },
            { name = "ZONE", value = var.internal_dns_zone_name },
            { name = "LABEL", value = "proxy" }
          ]
        }]
      }
    }
  }

  depends_on = [azurerm_role_assignment.proxy_dns_acr, azurerm_role_assignment.proxy_dns_aci, azurerm_role_assignment.proxy_dns_zone]
}

data "azurerm_virtual_network" "preview_client" {
  count               = var.private_client_access.deploy ? 1 : 0
  name                = var.private_client_access.client_vnet_name
  resource_group_name = var.private_client_access.client_resource_group
}

resource "azurerm_virtual_network_peering" "preview_client_to_gateway" {
  count                        = var.private_client_access.deploy ? 1 : 0
  name                         = "byok-client-to-gateway"
  resource_group_name          = var.private_client_access.client_resource_group
  virtual_network_name         = var.private_client_access.client_vnet_name
  remote_virtual_network_id    = var.gateway_vnet_id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
  allow_gateway_transit        = false
  use_remote_gateways          = false
}

resource "azurerm_virtual_network_peering" "preview_gateway_to_client" {
  count                        = var.private_client_access.deploy ? 1 : 0
  name                         = "byok-gateway-to-client"
  resource_group_name          = var.private_client_access.gateway_resource_group != "" ? var.private_client_access.gateway_resource_group : var.resource_group_name
  virtual_network_name         = var.private_client_access.gateway_vnet_name != "" ? var.private_client_access.gateway_vnet_name : split("/", var.gateway_vnet_id)[8]
  remote_virtual_network_id    = data.azurerm_virtual_network.preview_client[0].id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
  allow_gateway_transit        = false
  use_remote_gateways          = false
}

resource "azurerm_network_security_rule" "preview_client_apim" {
  count                       = var.private_client_access.deploy && var.private_client_access.client_nsg_name != "" ? 1 : 0
  name                        = "allow-byok-gateway"
  priority                    = 900
  direction                   = "Outbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_ranges     = ["443"]
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = var.apim_private_ip
  resource_group_name         = var.private_client_access.client_resource_group
  network_security_group_name = var.private_client_access.client_nsg_name
}

resource "azapi_update_resource" "preview_gateway_subnet_nsg" {
  for_each = var.private_client_access.deploy ? toset(var.private_client_access.gateway_subnet_names) : []

  type        = "Microsoft.Network/virtualNetworks/subnets@2024-05-01"
  resource_id = "${var.gateway_vnet_id}/subnets/${each.key}"

  body = {
    properties = {
      networkSecurityGroup = {
        id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.private_client_access.gateway_resource_group != "" ? var.private_client_access.gateway_resource_group : var.resource_group_name}/providers/Microsoft.Network/networkSecurityGroups/${var.private_client_access.gateway_nsg_name}"
      }
    }
  }
}

resource "azurerm_private_dns_a_record" "preview_client_apim" {
  count               = var.private_client_access.deploy && var.private_client_access.client_dns_zone != "" ? 1 : 0
  name                = split(".", var.apim_gateway_host)[0]
  zone_name           = var.private_client_access.client_dns_zone
  resource_group_name = var.private_client_access.client_resource_group
  ttl                 = 60
  records             = [var.apim_private_ip]
}
