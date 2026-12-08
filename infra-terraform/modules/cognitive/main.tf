locals {
  foundry_accounts = var.deploy_foundry ? merge({
    primary = {
      location      = var.location
      region_tag    = ""
      capacity      = coalesce(var.model.foundry_capacity, var.model.capacity)
      mini_capacity = var.mini_model.capacity
    }
    }, var.deploy_backend_pool ? {
    for i, region in var.foundry_regions : "r${i + 1}" => {
      location      = region.location
      region_tag    = "r${i + 1}"
      capacity      = region.model_capacity
      mini_capacity = region.mini_model_capacity
    }
  } : {}) : {}

  aoai_accounts = var.deploy_aoai ? merge({
    primary = {
      location      = var.location
      region_tag    = ""
      capacity      = var.model.capacity
      mini_capacity = var.mini_model.capacity
    }
    }, var.deploy_backend_pool ? {
    for i, region in var.aoai_regions : "r${i + 1}" => {
      location      = region.location
      region_tag    = "r${i + 1}"
      capacity      = region.model_capacity
      mini_capacity = region.mini_model_capacity
    }
  } : {}) : {}

  coding_rai = jsondecode(file("${path.module}/../../../scripts/content-filter.byok-coding.json"))
  strict_rai = jsondecode(file("${path.module}/../../../scripts/content-filter.byok-strict.json"))
  rai_spec   = var.rai_policy_name == "byok-coding" ? local.coding_rai : local.strict_rai
}

resource "azapi_resource" "aoai" {
  for_each  = local.aoai_accounts
  type      = "Microsoft.CognitiveServices/accounts@2024-10-01"
  name      = "aoai${substr(replace(lower("${var.name_prefix}${var.env_name}${var.suffix}${each.value.region_tag}"), "-", ""), 0, 56)}"
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = each.value.location
  tags      = var.tags

  identity {
    type = "SystemAssigned"
  }

  body = {
    kind = "OpenAI"
    sku = {
      name = "S0"
    }
    properties = {
      customSubDomainName = "aoai${substr(replace(lower("${var.name_prefix}${var.env_name}${var.suffix}${each.value.region_tag}"), "-", ""), 0, 56)}"
      publicNetworkAccess = "Disabled"
      disableLocalAuth    = true
      networkAcls = {
        defaultAction       = "Deny"
        virtualNetworkRules = []
        ipRules             = []
      }
    }
  }
}

resource "azapi_resource" "foundry" {
  for_each  = local.foundry_accounts
  type      = "Microsoft.CognitiveServices/accounts@2025-06-01"
  name      = "aif${substr(replace(lower("${var.name_prefix}${var.env_name}${var.suffix}${each.value.region_tag}"), "-", ""), 0, 56)}"
  parent_id = "/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.resource_group_name}"
  location  = each.value.location
  tags      = var.tags

  identity {
    type = "SystemAssigned"
  }

  body = {
    kind = "AIServices"
    sku = {
      name = "S0"
    }
    properties = {
      allowProjectManagement = var.foundry_allow_project_management
      customSubDomainName    = "aif${substr(replace(lower("${var.name_prefix}${var.env_name}${var.suffix}${each.value.region_tag}"), "-", ""), 0, 56)}"
      publicNetworkAccess    = "Disabled"
      disableLocalAuth       = true
      networkAcls = {
        defaultAction       = "Deny"
        virtualNetworkRules = []
        ipRules             = []
      }
    }
  }
}

resource "azapi_resource" "aoai_rai_policy" {
  for_each  = startswith(var.rai_policy_name, "Microsoft.") ? {} : azapi_resource.aoai
  type      = "Microsoft.CognitiveServices/accounts/raiPolicies@2024-10-01"
  name      = var.rai_policy_name
  parent_id = each.value.id

  body = {
    properties = {
      basePolicyName = local.rai_spec.basePolicyName
      mode           = local.rai_spec.mode
      contentFilters = local.rai_spec.contentFilters
    }
  }
}

resource "azapi_resource" "foundry_rai_policy" {
  for_each  = startswith(var.rai_policy_name, "Microsoft.") ? {} : azapi_resource.foundry
  type      = "Microsoft.CognitiveServices/accounts/raiPolicies@2024-10-01"
  name      = var.rai_policy_name
  parent_id = each.value.id

  body = {
    properties = {
      basePolicyName = local.rai_spec.basePolicyName
      mode           = local.rai_spec.mode
      contentFilters = local.rai_spec.contentFilters
    }
  }
}

resource "azapi_resource" "aoai_primary_deployment" {
  for_each  = azapi_resource.aoai
  type      = "Microsoft.CognitiveServices/accounts/deployments@2024-10-01"
  name      = var.model.exposed_name
  parent_id = each.value.id

  body = {
    sku = {
      name     = var.model.sku
      capacity = local.aoai_accounts[each.key].capacity
    }
    properties = {
      model = {
        format  = "OpenAI"
        name    = var.model.name
        version = var.model.version
      }
      raiPolicyName = var.rai_policy_name
    }
  }

  depends_on = [azapi_resource.aoai_rai_policy]
}

resource "azapi_resource" "foundry_primary_deployment" {
  for_each  = azapi_resource.foundry
  type      = "Microsoft.CognitiveServices/accounts/deployments@2024-10-01"
  name      = coalesce(var.model.foundry_exposed_name, var.model.exposed_name)
  parent_id = each.value.id

  body = {
    sku = {
      name     = coalesce(var.model.foundry_sku, var.model.sku)
      capacity = local.foundry_accounts[each.key].capacity
    }
    properties = {
      model = {
        format  = "OpenAI"
        name    = coalesce(var.model.foundry_name, var.model.name)
        version = coalesce(var.model.foundry_version, var.model.version)
      }
      raiPolicyName = var.rai_policy_name
    }
  }

  depends_on = [azapi_resource.foundry_rai_policy]
}

resource "azapi_resource" "aoai_mini_deployment" {
  for_each  = var.mini_model.enabled ? azapi_resource.aoai : {}
  type      = "Microsoft.CognitiveServices/accounts/deployments@2024-10-01"
  name      = var.mini_model.exposed_name
  parent_id = each.value.id

  body = {
    sku = {
      name     = var.mini_model.sku
      capacity = local.aoai_accounts[each.key].mini_capacity
    }
    properties = {
      model = {
        format  = "OpenAI"
        name    = var.mini_model.name
        version = var.mini_model.version
      }
      raiPolicyName = var.rai_policy_name
    }
  }

  depends_on = [azapi_resource.aoai_primary_deployment]
}

resource "azapi_resource" "foundry_mini_deployment" {
  for_each  = var.mini_model.enabled ? azapi_resource.foundry : {}
  type      = "Microsoft.CognitiveServices/accounts/deployments@2024-10-01"
  name      = var.mini_model.exposed_name
  parent_id = each.value.id

  body = {
    sku = {
      name     = var.mini_model.sku
      capacity = local.foundry_accounts[each.key].mini_capacity
    }
    properties = {
      model = {
        format  = "OpenAI"
        name    = var.mini_model.name
        version = var.mini_model.version
      }
      raiPolicyName = var.rai_policy_name
    }
  }

  depends_on = [azapi_resource.foundry_primary_deployment]
}

resource "azapi_resource" "foundry_additional_deployments" {
  for_each = var.deploy_foundry ? { for model in var.additional_models : model.exposed_name => model } : {}

  type      = "Microsoft.CognitiveServices/accounts/deployments@2024-10-01"
  name      = each.key
  parent_id = azapi_resource.foundry["primary"].id

  body = {
    sku = {
      name     = each.value.sku
      capacity = each.value.capacity
    }
    properties = {
      model = {
        format  = "OpenAI"
        name    = each.value.name
        version = each.value.version
      }
      raiPolicyName = coalesce(each.value.rai_policy_name, var.rai_policy_name)
    }
  }

  depends_on = [azapi_resource.foundry_mini_deployment]
}

resource "azurerm_private_endpoint" "aoai" {
  for_each            = azapi_resource.aoai
  name                = "pe-aoai-${var.env_name}-${var.suffix}${each.key == "primary" ? "" : "-${each.key}"}"
  location            = var.location
  resource_group_name = var.resource_group_name
  subnet_id           = var.private_endpoint_subnet_id
  tags                = var.tags

  private_service_connection {
    name                           = "aoai"
    private_connection_resource_id = each.value.id
    subresource_names              = ["account"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [var.openai_dns_zone_id, var.cognitive_dns_zone_id]
  }

  depends_on = [azapi_resource.aoai_primary_deployment, azapi_resource.aoai_mini_deployment]
}

resource "azurerm_private_endpoint" "foundry" {
  for_each            = azapi_resource.foundry
  name                = "pe-foundry-${var.env_name}-${var.suffix}${each.key == "primary" ? "" : "-${each.key}"}"
  location            = var.location
  resource_group_name = var.resource_group_name
  subnet_id           = var.private_endpoint_subnet_id
  tags                = var.tags

  private_service_connection {
    name                           = "foundry"
    private_connection_resource_id = each.value.id
    subresource_names              = ["account"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = compact([var.openai_dns_zone_id, var.cognitive_dns_zone_id, var.ai_dns_zone_id])
  }

  depends_on = [azapi_resource.foundry_primary_deployment, azapi_resource.foundry_mini_deployment, azapi_resource.foundry_additional_deployments]
}

data "azurerm_subscription" "current" {}
