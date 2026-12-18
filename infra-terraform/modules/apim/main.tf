data "azurerm_subscription" "current" {}

data "azurerm_resource_group" "current" {
  name = var.resource_group_name
}

locals {
  apim_name          = substr("apim-${var.name_prefix}-${var.env_name}-${var.suffix}", 0, 50)
  entra_openid_url   = "https://${var.entra_login_host}/${var.entra.tenant_id}/v2.0/.well-known/openid-configuration"
  foundry_backend_id = var.deploy_foundry ? (var.deploy_backend_pool ? "foundry-pool" : "foundry") : ""
  aoai_backend_id    = var.deploy_aoai ? (var.deploy_backend_pool ? "aoai-pool" : "aoai") : ""
  api_names = compact([
    var.deploy_foundry ? "copilot-byok-foundry" : "",
    var.deploy_aoai ? "copilot-byok-aoai" : "",
    var.deploy_anthropic_route ? "copilot-byok-anthropic" : ""
  ])

  named_values = {
    "entra-openid-config-url"              = { value = local.entra_openid_url, secret = false }
    "api-app-id-uri"                       = { value = var.entra.api_app_id_uri, secret = false }
    "api-audience"                         = { value = var.entra.api_audience, secret = false }
    "required-scope"                       = { value = var.entra.required_scope, secret = false }
    "aoai-default-api-version"             = { value = "2025-04-01-preview", secret = false }
    "aoai-private-base-url"                = { value = var.aoai_private_base_url != "" ? var.aoai_private_base_url : "https://unset.invalid", secret = false }
    "aoai-mi-audience"                     = { value = var.cognitive_audience, secret = false }
    "foundry-private-base-url"             = { value = var.foundry_private_base_url != "" ? var.foundry_private_base_url : "https://unset.invalid", secret = false }
    "foundry-mi-audience"                  = { value = var.cognitive_audience, secret = false }
    "aoai-pinned-models"                   = { value = var.routing.aoai_pinned_models != "" ? var.routing.aoai_pinned_models : "__none__", secret = false }
    "commercial-models"                    = { value = var.routing.commercial_models != "" ? var.routing.commercial_models : "__none__", secret = false }
    "jwt-calls-per-minute"                 = { value = tostring(var.jwt_limits.calls_per_minute), secret = false }
    "jwt-tokens-per-minute"                = { value = tostring(var.jwt_limits.tokens_per_minute), secret = false }
    "jwt-monthly-call-quota"               = { value = tostring(var.jwt_limits.monthly_call_quota), secret = false }
    "auto-route-sentinel"                  = { value = var.routing.auto_sentinel, secret = false }
    "auto-route-mini-deployment"           = { value = var.mini_exposed_name, secret = false }
    "auto-route-full-deployment"           = { value = var.full_exposed_name, secret = false }
    "auto-route-length-threshold"          = { value = tostring(var.routing.length_threshold), secret = false }
    "auto-route-ambiguous-band"            = { value = tostring(var.routing.ambiguous_band), secret = false }
    "auto-route-classifier-enabled"        = { value = tostring(var.routing.classifier_enabled), secret = false }
    "auto-route-classifier-deployment"     = { value = var.mini_exposed_name, secret = false }
    "foundry-backend-id"                   = { value = local.foundry_backend_id != "" ? local.foundry_backend_id : "foundry", secret = false }
    "aoai-backend-id"                      = { value = local.aoai_backend_id != "" ? local.aoai_backend_id : "aoai", secret = false }
    "foundry-commercial-base-url"          = { value = var.commercial_foundry.base_url != "" ? var.commercial_foundry.base_url : "https://unset.invalid", secret = false }
    "foundry-commercial-mi-audience"       = { value = var.commercial_foundry.audience != "" ? var.commercial_foundry.audience : "https://unset.invalid", secret = false }
    "foundry-commercial-backend-id"        = { value = "foundry-commercial", secret = false }
    "foundry-commercial-api-version"       = { value = var.commercial_foundry.api_version, secret = false }
    "foundry-commercial-auth-mode"         = { value = var.commercial_foundry.auth_mode, secret = false }
    "foundry-commercial-api-key"           = { value = var.commercial_foundry.api_key != "" ? var.commercial_foundry.api_key : " ", secret = true }
    "foundry-commercial-tenant-id"         = { value = var.commercial_foundry.tenant_id != "" ? var.commercial_foundry.tenant_id : "organizations", secret = false }
    "foundry-commercial-client-id"         = { value = var.commercial_foundry.client_id, secret = false }
    "foundry-commercial-client-secret"     = { value = var.commercial_foundry.client_secret != "" ? var.commercial_foundry.client_secret : " ", secret = true }
    "foundry-commercial-token-resource"    = { value = var.commercial_foundry.token_resource, secret = false }
    "foundry-commercial-authority-host"    = { value = var.commercial_foundry.authority_host, secret = false }
    "foundry-commercial-anthropic-models"  = { value = var.deploy_foundry_commercial && var.commercial_foundry.anthropic_models != "" ? var.commercial_foundry.anthropic_models : "__none__", secret = false }
    "foundry-commercial-anthropic-version" = { value = var.commercial_foundry.anthropic_version, secret = false }
    "foundry-commercial-anthropic-path"    = { value = var.commercial_foundry.anthropic_path, secret = false }
    "foundry-model-types"                  = { value = var.routing.foundry_model_types != "" ? var.routing.foundry_model_types : "{}", secret = false }
    "aoai-model-types"                     = { value = var.routing.aoai_model_types != "" ? var.routing.aoai_model_types : "{}", secret = false }
    "foundry-commercial-model-types"       = { value = var.deploy_foundry_commercial && var.routing.commercial_model_types != "" ? var.routing.commercial_model_types : "{}", secret = false }
  }

  usage_tier_xml = trimspace(replace(replace(file("${path.module}/../../../policies/fragments/byok-observe-token-tier.xml"), "<fragment>", ""), "</fragment>", ""))
  usage_tier_raw = replace(replace(local.usage_tier_xml, "&quot;", "\""), "&amp;", "&")
  prompt_prepare_raw = replace(replace(replace(replace(
    replace(
      replace(trimspace(replace(replace(file("${path.module}/../../../policies/fragments/byok-prompt-telemetry-prepare.xml"), "<fragment>", ""), "</fragment>", "")), "__BYOK_PROMPT_TIER_OBSERVER__", replace(local.usage_tier_xml, "byokUsageTier", "byokPromptObservedTier")),
      "__BYOK_PROMPT_ALLOWED_TIERS__", base64encode(jsonencode([for tier in var.product_tiers : tier.name]))
    ),
  "&quot;", "\""), "&lt;", "<"), "&gt;", ">"), "&amp;", "&")
  prompt_dispatch_raw   = replace(replace(replace(replace(trimspace(replace(replace(file("${path.module}/../../../policies/fragments/byok-prompt-telemetry-dispatch.xml"), "<fragment>", ""), "</fragment>", "")), "&quot;", "\""), "&lt;", "<"), "&gt;", ">"), "&amp;", "&")
  prompt_dispatched_raw = replace(replace(replace(replace(trimspace(replace(replace(file("${path.module}/../../../policies/fragments/byok-prompt-telemetry-dispatched.xml"), "<fragment>", ""), "</fragment>", "")), "&quot;", "\""), "&lt;", "<"), "&gt;", ">"), "&amp;", "&")
  prompt_accepted_raw   = replace(replace(replace(replace(trimspace(replace(replace(file("${path.module}/../../../policies/fragments/byok-prompt-telemetry-accepted.xml"), "<fragment>", ""), "</fragment>", "")), "&quot;", "\""), "&lt;", "<"), "&gt;", ">"), "&amp;", "&")

  foundry_base_policy  = file("${path.module}/../../../policies/${var.auth_mode == "subscriptionKey" ? "byok-foundry-policy-subkey.xml" : "byok-foundry-policy.xml"}")
  aoai_base_policy     = file("${path.module}/../../../policies/${var.auth_mode == "subscriptionKey" ? "byok-aoai-policy-subkey.xml" : "byok-aoai-policy.xml"}")
  foundry_group_policy = var.routing.group_usage_telemetry ? replace(local.foundry_base_policy, "<llm-emit-token-metric namespace=\"copilot.byok\">", "${local.usage_tier_raw}\n<llm-emit-token-metric namespace=\"copilot.byok\">\n      <dimension name=\"tier\" value=\"@((string)context.Variables[\"byokUsageTier\"])\" />") : local.foundry_base_policy
  aoai_group_policy    = var.routing.group_usage_telemetry ? replace(local.aoai_base_policy, "<llm-emit-token-metric namespace=\"copilot.byok\">", "${local.usage_tier_raw}\n<llm-emit-token-metric namespace=\"copilot.byok\">\n      <dimension name=\"tier\" value=\"@((string)context.Variables[\"byokUsageTier\"])\" />") : local.aoai_base_policy
  foundry_policy = var.routing.prompt_telemetry ? replace(replace(replace(replace(local.foundry_group_policy,
    "</inbound>", "${local.prompt_prepare_raw}\n</inbound>"),
    "<forward-request buffer-request-body=\"true\" />", "${local.prompt_dispatch_raw}\n<forward-request buffer-request-body=\"true\" />"),
    "<outbound>", "<outbound>\n${local.prompt_dispatched_raw}\n${local.prompt_accepted_raw}"),
  "<on-error>", "<on-error>\n${local.prompt_dispatched_raw}") : local.foundry_group_policy
  aoai_policy = var.routing.prompt_telemetry ? replace(replace(replace(replace(local.aoai_group_policy,
    "</inbound>", "${local.prompt_prepare_raw}\n</inbound>"),
    "<forward-request buffer-request-body=\"true\" />", "${local.prompt_dispatch_raw}\n<forward-request buffer-request-body=\"true\" />"),
    "<outbound>", "<outbound>\n${local.prompt_dispatched_raw}\n${local.prompt_accepted_raw}"),
  "<on-error>", "<on-error>\n${local.prompt_dispatched_raw}") : local.aoai_group_policy

  fragments = {
    "byok-auto-model-routing"          = file("${path.module}/../../../policies/fragments/byok-auto-model-routing.xml")
    "byok-credential-source"           = file("${path.module}/../../../policies/fragments/byok-credential-source.xml")
    "byok-validate-entra"              = file("${path.module}/../../../policies/fragments/byok-validate-entra.xml")
    "byok-validate-okta"               = file("${path.module}/../../../policies/fragments/byok-validate-okta.xml")
    "byok-strip-caller-credentials"    = file("${path.module}/../../../policies/fragments/byok-strip-caller-credentials.xml")
    "byok-authenticate"                = file("${path.module}/../../../policies/fragments/byok-authenticate.xml")
    "byok-apply-caller-limits"         = file("${path.module}/../../../policies/fragments/byok-apply-caller-limits.xml")
    "byok-select-caller-tier"          = replace(file("${path.module}/../../../policies/fragments/byok-select-caller-tier.xml"), "__BYOK_JWT_TIERING_CONFIG__", base64encode(jsonencode({ tiers = [] })))
    "byok-locate-response-owner"       = file("${path.module}/../../../policies/fragments/byok-locate-response-owner.xml")
    "byok-response-backend-credential" = file("${path.module}/../../../policies/fragments/byok-response-backend-credential.xml")
    "byok-read-response-owner"         = file("${path.module}/../../../policies/fragments/byok-read-response-owner.xml")
    "byok-verify-response-owner"       = file("${path.module}/../../../policies/fragments/byok-verify-response-owner.xml")
    "byok-response-owner-context"      = file("${path.module}/../../../policies/fragments/byok-response-owner-context.xml")
    "byok-prepare-responses-request"   = file("${path.module}/../../../policies/fragments/byok-prepare-responses-request.xml")
  }

  operations = {
    "chat-completions"            = { method = "POST", path = "/v1/chat/completions", parameter = "" }
    "completions"                 = { method = "POST", path = "/v1/completions", parameter = "" }
    "embeddings"                  = { method = "POST", path = "/v1/embeddings", parameter = "" }
    "responses"                   = { method = "POST", path = "/v1/responses", parameter = "" }
    "chat-completions-deployment" = { method = "POST", path = "/deployments/{deployment}/chat/completions", parameter = "deployment" }
    "completions-deployment"      = { method = "POST", path = "/deployments/{deployment}/completions", parameter = "deployment" }
    "embeddings-deployment"       = { method = "POST", path = "/deployments/{deployment}/embeddings", parameter = "deployment" }
    "responses-get"               = { method = "GET", path = "/v1/responses/{response_id}", parameter = "response_id" }
    "responses-delete"            = { method = "DELETE", path = "/v1/responses/{response_id}", parameter = "response_id" }
    "responses-cancel"            = { method = "POST", path = "/v1/responses/{response_id}/cancel", parameter = "response_id" }
    "responses-input-items"       = { method = "GET", path = "/v1/responses/{response_id}/input_items", parameter = "response_id" }
    "list-models"                 = { method = "GET", path = "/v1/models", parameter = "" }
  }
}

resource "azapi_resource" "service" {
  type      = "Microsoft.ApiManagement/service@2024-05-01"
  name      = local.apim_name
  parent_id = data.azurerm_resource_group.current.id
  location  = var.location
  tags      = var.tags

  identity {
    type = "SystemAssigned"
  }

  body = {
    sku = {
      name     = var.apim_sku
      capacity = 1
    }
    properties = {
      publisherEmail     = var.apim_publisher_email
      publisherName      = var.apim_publisher_name
      virtualNetworkType = "Internal"
      virtualNetworkConfiguration = {
        subnetResourceId = var.apim_subnet_id
      }
    }
  }

  response_export_values = ["properties.gatewayUrl", "properties.privateIPAddresses", "identity.principalId"]
}

resource "azurerm_role_assignment" "apim_cognitive" {
  for_each             = var.assign_cognitive_rbac ? toset(var.cognitive_account_ids) : []
  scope                = each.value
  role_definition_name = "Cognitive Services OpenAI User"
  principal_id         = azapi_resource.service.output.identity.principalId
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "playground_cognitive" {
  for_each = toset(flatten([
    for account_id in var.cognitive_account_ids : [
      for principal_id in var.playground_principal_ids : "${account_id}|${principal_id}"
    ]
  ]))

  scope                = split("|", each.value)[0]
  role_definition_name = "Cognitive Services OpenAI User"
  principal_id         = split("|", each.value)[1]
  principal_type       = var.playground_principal_type
}

resource "azurerm_role_assignment" "deployer_cognitive" {
  for_each             = var.deployer_principal_id != "" ? toset(var.cognitive_account_ids) : []
  scope                = each.value
  role_definition_name = "Cognitive Services OpenAI Contributor"
  principal_id         = var.deployer_principal_id
  principal_type       = "User"
}

resource "azapi_resource" "logger" {
  type      = "Microsoft.ApiManagement/service/loggers@2024-05-01"
  name      = "appinsights"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      loggerType = "applicationInsights"
      resourceId = var.app_insights_id
      credentials = {
        connectionString = var.app_insights_connection_string
      }
      isBuffered = true
    }
  }
}

resource "azapi_resource" "diagnostic" {
  type      = "Microsoft.ApiManagement/service/diagnostics@2024-05-01"
  name      = "applicationinsights"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      loggerId                = azapi_resource.logger.id
      alwaysLog               = "allErrors"
      metrics                 = true
      httpCorrelationProtocol = "W3C"
      verbosity               = "information"
      logClientIp             = true
      sampling = {
        samplingType = "fixed"
        percentage   = 100
      }
      frontend = {
        request  = { headers = [], body = { bytes = 0 } }
        response = { headers = [], body = { bytes = 0 } }
      }
      backend = {
        request  = { headers = [], body = { bytes = 0 } }
        response = { headers = [], body = { bytes = 0 } }
      }
    }
  }
}

resource "azapi_resource" "diagnostic_setting" {
  type      = "Microsoft.Insights/diagnosticSettings@2021-05-01-preview"
  name      = "to-log-analytics"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      workspaceId                 = var.log_analytics_id
      logAnalyticsDestinationType = "Dedicated"
      logs                        = [{ category = "GatewayLogs", enabled = true }]
      metrics                     = [{ category = "AllMetrics", enabled = true }]
    }
  }
}

resource "azapi_resource" "named_values" {
  for_each  = local.named_values
  type      = "Microsoft.ApiManagement/service/namedValues@2024-05-01"
  name      = each.key
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      displayName = each.key
      value       = each.value.value
      secret      = each.value.secret
      tags        = ["terraform"]
    }
  }
}

resource "azapi_resource" "backend_foundry" {
  count     = var.deploy_foundry ? 1 : 0
  type      = "Microsoft.ApiManagement/service/backends@2024-06-01-preview"
  name      = "foundry"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      protocol = "http"
      url      = var.foundry_private_base_url
      circuitBreaker = var.backend_pool.circuit_breaker ? {
        rules = [{
          name = "capacity-and-5xx"
          failureCondition = {
            count            = var.backend_pool.failure_count
            interval         = var.backend_pool.breaker_interval
            statusCodeRanges = [{ min = 429, max = 429 }, { min = 500, max = 599 }]
          }
          tripDuration     = var.backend_pool.trip_duration
          acceptRetryAfter = true
        }]
      } : null
    }
  }
}

resource "azapi_resource" "backend_aoai" {
  count     = var.deploy_aoai ? 1 : 0
  type      = "Microsoft.ApiManagement/service/backends@2024-06-01-preview"
  name      = "aoai"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      protocol = "http"
      url      = var.aoai_private_base_url
    }
  }
}

resource "azapi_resource" "backend_commercial" {
  type      = "Microsoft.ApiManagement/service/backends@2024-06-01-preview"
  name      = "foundry-commercial"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      protocol = "http"
      url      = var.commercial_foundry.base_url != "" ? var.commercial_foundry.base_url : "https://unset.invalid"
    }
  }
}

resource "azapi_resource" "policy_fragments" {
  for_each  = local.fragments
  type      = "Microsoft.ApiManagement/service/policyFragments@2024-05-01"
  name      = each.key
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      format = "rawxml"
      value  = each.value
    }
  }

  depends_on = [azapi_resource.named_values]
}

resource "azapi_resource" "foundry_api" {
  count     = var.deploy_foundry ? 1 : 0
  type      = "Microsoft.ApiManagement/service/apis@2024-05-01"
  name      = "copilot-byok-foundry"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      displayName          = "Copilot BYOK Foundry API"
      path                 = "openai"
      protocols            = ["https"]
      apiType              = "http"
      subscriptionRequired = var.auth_mode == "subscriptionKey"
      serviceUrl           = var.foundry_private_base_url
    }
  }
}

resource "azapi_resource" "aoai_api" {
  count     = var.deploy_aoai ? 1 : 0
  type      = "Microsoft.ApiManagement/service/apis@2024-05-01"
  name      = "copilot-byok-aoai"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      displayName          = "Copilot BYOK AOAI API"
      path                 = "aoai"
      protocols            = ["https"]
      apiType              = "http"
      subscriptionRequired = var.auth_mode == "subscriptionKey"
      serviceUrl           = var.aoai_private_base_url
    }
  }
}

resource "azapi_resource" "anthropic_api" {
  count     = var.deploy_anthropic_route ? 1 : 0
  type      = "Microsoft.ApiManagement/service/apis@2024-05-01"
  name      = "copilot-byok-anthropic"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      displayName          = "Copilot BYOK Anthropic API"
      path                 = "anthropic"
      protocols            = ["https"]
      apiType              = "http"
      subscriptionRequired = var.auth_mode == "subscriptionKey"
      serviceUrl           = var.foundry_private_base_url
    }
  }
}

resource "azapi_resource" "foundry_operations" {
  for_each  = var.deploy_foundry ? local.operations : {}
  type      = "Microsoft.ApiManagement/service/apis/operations@2024-05-01"
  name      = each.key
  parent_id = azapi_resource.foundry_api[0].id

  body = {
    properties = {
      displayName        = each.key
      method             = each.value.method
      urlTemplate        = each.value.path
      templateParameters = each.value.parameter == "" ? [] : [{ name = each.value.parameter, type = "string", required = true }]
      responses          = []
    }
  }

  depends_on = [azapi_resource.backend_foundry, azapi_resource.named_values, azapi_resource.policy_fragments]
}

resource "azapi_resource" "aoai_operations" {
  for_each  = var.deploy_aoai ? { for name, op in local.operations : name => op if name != "list-models" } : {}
  type      = "Microsoft.ApiManagement/service/apis/operations@2024-05-01"
  name      = each.key
  parent_id = azapi_resource.aoai_api[0].id

  body = {
    properties = {
      displayName        = each.key
      method             = each.value.method
      urlTemplate        = each.value.path
      templateParameters = each.value.parameter == "" ? [] : [{ name = each.value.parameter, type = "string", required = true }]
      responses          = []
    }
  }
}

resource "azapi_resource" "anthropic_operation" {
  count     = var.deploy_anthropic_route ? 1 : 0
  type      = "Microsoft.ApiManagement/service/apis/operations@2024-05-01"
  name      = "messages"
  parent_id = azapi_resource.anthropic_api[0].id

  body = {
    properties = {
      displayName = "messages"
      method      = "POST"
      urlTemplate = "/v1/messages"
      responses   = []
    }
  }
}

resource "azapi_resource" "foundry_policy" {
  count     = var.deploy_foundry ? 1 : 0
  type      = "Microsoft.ApiManagement/service/apis/policies@2024-05-01"
  name      = "policy"
  parent_id = azapi_resource.foundry_api[0].id

  body = {
    properties = {
      format = "rawxml"
      value  = local.foundry_policy
    }
  }

  depends_on = [azapi_resource.foundry_operations, azapi_resource.backend_foundry, azapi_resource.policy_fragments]
}

resource "azapi_resource" "foundry_models_policy" {
  count     = var.deploy_foundry ? 1 : 0
  type      = "Microsoft.ApiManagement/service/apis/operations/policies@2024-05-01"
  name      = "policy"
  parent_id = azapi_resource.foundry_operations["list-models"].id

  body = {
    properties = {
      format = "rawxml"
      value  = file("${path.module}/../../../policies/${var.auth_mode == "subscriptionKey" ? "byok-foundry-models-policy-subkey.xml" : "byok-foundry-models-policy.xml"}")
    }
  }
}

resource "azapi_resource" "aoai_policy" {
  count     = var.deploy_aoai ? 1 : 0
  type      = "Microsoft.ApiManagement/service/apis/policies@2024-05-01"
  name      = "policy"
  parent_id = azapi_resource.aoai_api[0].id

  body = {
    properties = {
      format = "rawxml"
      value  = local.aoai_policy
    }
  }

  depends_on = [azapi_resource.aoai_operations, azapi_resource.backend_aoai, azapi_resource.policy_fragments]
}

resource "azapi_resource" "anthropic_policy" {
  count     = var.deploy_anthropic_route ? 1 : 0
  type      = "Microsoft.ApiManagement/service/apis/policies@2024-05-01"
  name      = "policy"
  parent_id = azapi_resource.anthropic_api[0].id

  body = {
    properties = {
      format = "rawxml"
      value  = file("${path.module}/../../../policies/${var.auth_mode == "subscriptionKey" ? "byok-anthropic-policy-subkey.xml" : "byok-anthropic-policy.xml"}")
    }
  }
}

resource "azapi_resource" "products" {
  for_each  = var.auth_mode == "subscriptionKey" && var.deploy_test_subscriptions ? { for tier in var.product_tiers : tier.name => tier } : {}
  type      = "Microsoft.ApiManagement/service/products@2024-05-01"
  name      = each.key
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      displayName          = each.value.display_name
      description          = each.value.description
      subscriptionRequired = true
      approvalRequired     = false
      state                = "published"
    }
  }
}

resource "azapi_resource" "product_policies" {
  for_each  = azapi_resource.products
  type      = "Microsoft.ApiManagement/service/products/policies@2024-05-01"
  name      = "policy"
  parent_id = each.value.id

  body = {
    properties = {
      format = "rawxml"
      value  = "<policies><inbound><base /><rate-limit-by-key calls=\"${var.product_tiers[index([for tier in var.product_tiers : tier.name], each.key)].calls_per_minute}\" renewal-period=\"60\" counter-key=\"@(context.Subscription.Id)\" increment-condition=\"@(context.Response.StatusCode == 200)\" /><azure-openai-token-limit tokens-per-minute=\"${var.product_tiers[index([for tier in var.product_tiers : tier.name], each.key)].tokens_per_minute}\" counter-key=\"@(context.Subscription.Id)\" estimate-prompt-tokens=\"true\" remaining-tokens-header-name=\"x-byok-tokens-remaining\" tokens-consumed-header-name=\"x-byok-tokens-consumed\" /><quota-by-key calls=\"${var.product_tiers[index([for tier in var.product_tiers : tier.name], each.key)].monthly_call_quota}\" renewal-period=\"2592000\" counter-key=\"@(context.Subscription.Id)\" /></inbound><outbound><base /></outbound><backend><base /></backend><on-error><base /></on-error></policies>"
    }
  }
}

resource "azapi_resource" "product_apis" {
  for_each = {
    for pair in setproduct(keys(azapi_resource.products), local.api_names) : "${pair[0]}-${pair[1]}" => {
      product = pair[0]
      api     = pair[1]
    }
  }
  type      = "Microsoft.ApiManagement/service/products/apis@2024-05-01"
  name      = each.value.api
  parent_id = azapi_resource.products[each.value.product].id
  body      = {}

  depends_on = [azapi_resource.product_policies]
}

resource "azapi_resource" "subscriptions" {
  for_each  = var.auth_mode == "subscriptionKey" && var.deploy_test_subscriptions ? { for item in var.test_subscriptions : item.name => item } : {}
  type      = "Microsoft.ApiManagement/service/subscriptions@2024-05-01"
  name      = each.key
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      displayName  = "${each.key} (BYOK ${each.value.product})"
      scope        = "${azapi_resource.service.id}/products/${each.value.product}"
      state        = "active"
      allowTracing = false
    }
  }

  depends_on = [azapi_resource.product_apis]
}

resource "azapi_resource" "jwt_product" {
  count     = var.caller_auth.preparation_enabled ? 1 : 0
  type      = "Microsoft.ApiManagement/service/products@2024-05-01"
  name      = "byok-jwt"
  parent_id = azapi_resource.service.id

  body = {
    properties = {
      displayName          = "BYOK JWT"
      description          = "Entra-token product for shared caller authentication"
      subscriptionRequired = false
      approvalRequired     = false
      state                = "published"
    }
  }
}

resource "azurerm_private_dns_zone" "apim" {
  name                = var.apim_dns_zone
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "apim" {
  name                  = "apim-${var.suffix}"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.apim.name
  virtual_network_id    = var.vnet_id
}

resource "azurerm_private_dns_a_record" "apim" {
  name                = split(".", replace(azapi_resource.service.output.properties.gatewayUrl, "https://", ""))[0]
  zone_name           = azurerm_private_dns_zone.apim.name
  resource_group_name = var.resource_group_name
  ttl                 = 300
  records             = [azapi_resource.service.output.properties.privateIPAddresses[0]]
}

resource "azurerm_monitor_action_group" "group_quota" {
  count               = var.group_quota_monitoring.deploy ? 1 : 0
  name                = var.group_quota_monitoring.action_group_name
  resource_group_name = var.resource_group_name
  short_name          = substr(replace(var.group_quota_monitoring.action_group_name, "-", ""), 0, 12)
  enabled             = var.group_quota_monitoring.enabled && length(var.group_quota_monitoring.email_receivers) > 0
  tags                = var.tags

  dynamic "email_receiver" {
    for_each = var.group_quota_monitoring.email_receivers
    content {
      name                    = email_receiver.value.name
      email_address           = email_receiver.value.email_address
      use_common_alert_schema = true
    }
  }
}

resource "azapi_resource" "group_quota_alerts" {
  for_each = var.group_quota_monitoring.deploy ? toset(["75", "85", "95"]) : []

  type      = "Microsoft.Insights/scheduledQueryRules@2023-12-01"
  name      = "alert-byok-group-monthly-${each.key}"
  parent_id = data.azurerm_resource_group.current.id
  location  = var.location
  tags      = var.tags

  body = {
    kind = "LogAlert"
    properties = {
      displayName         = "BYOK monthly group token allowance ${each.key}% warning"
      description         = "Estimated shared group token consumption reached at least ${each.key}% of its configured UTC calendar-month allowance. Not billed spend."
      enabled             = var.group_quota_monitoring.enabled && length(var.group_quota_monitoring.email_receivers) > 0
      severity            = 2
      scopes              = [var.log_analytics_id]
      evaluationFrequency = "PT5M"
      windowSize          = "PT15M"
      autoMitigate        = true
      skipQueryValidation = false
      criteria = {
        allOf = [{
          query               = <<-KQL
            AppMetrics
            | where _ResourceId =~ '${var.app_insights_id}' and AppRoleName == 'apim-${var.env_name}'
            | where Name == 'copilot_byok_group_monthly_warning'
            | extend Group = tostring(Properties["group"]), QuotaPeriod = tostring(Properties["quota_period"]), ObservedThreshold = toint(Properties["threshold_percent"]), TokenLimit = tostring(Properties["token_limit"])
            | where QuotaPeriod == format_datetime(now(), "yyyy-MM")
            | where ObservedThreshold in (75, 85, 95) and ObservedThreshold >= ${each.key}
            | where isnotempty(Group) and tolong(TokenLimit) > 0
            | summarize WarningEvents = sum(Sum) by Group, QuotaPeriod, TokenLimit
          KQL
          timeAggregation     = "Total"
          metricMeasureColumn = "WarningEvents"
          operator            = "GreaterThan"
          threshold           = 0
          dimensions = [
            { name = "Group", operator = "Include", values = ["*"] },
            { name = "QuotaPeriod", operator = "Include", values = ["*"] },
            { name = "TokenLimit", operator = "Include", values = ["*"] }
          ]
          failingPeriods = { numberOfEvaluationPeriods = 1, minFailingPeriodsToAlert = 1 }
        }]
      }
      actions = {
        actionGroups = [azurerm_monitor_action_group.group_quota[0].id]
        customProperties = {
          warningThresholdPercent = each.key
          usageBasis              = "APIM remaining-quota token estimate, not invoice spend"
          period                  = "UTC calendar month"
          notificationSemantics   = "Stateful; may re-notify after resolution"
        }
      }
    }
  }
}
