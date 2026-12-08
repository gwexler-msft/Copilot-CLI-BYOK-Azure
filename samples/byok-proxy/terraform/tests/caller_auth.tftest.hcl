mock_provider "azurerm" {
  mock_data "azurerm_api_management" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/fixture/providers/Microsoft.ApiManagement/service/fixture", sku_name = "Developer_1" }
  }
}
mock_provider "azapi" {}

variables {
  apim_resource_group         = "fixture"
  apim_name                   = "fixture"
  existing_backend_name       = "foundry"
  app_insights_name           = "fixture"
  app_insights_resource_group = "fixture"
  location                    = "usgovvirginia"
  vm_resource_group           = "fixture"
  proxy_static_private_ip     = "192.0.2.1"
  apim_private_ip             = "192.0.2.2"
  apim_gateway_host           = "gateway.example.test"
  vm_admin_ssh_public_key     = "fixture-unused-by-target"
  foundry_auth_mode           = "managedIdentity"
  existing_backend_origin     = "https://backend.example.test"
  response_owner_key          = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="
  response_owner_previous_key = "__none__"
  entra_tenant_id             = uuidv5("dns", "tenant.fixture.example.test")
  api_audience                = uuidv5("dns", "audience.fixture.example.test")
  product_tiers = [
    { name = "byok-standard", callsPerMinute = 60, tokensPerMinute = 100000, monthlyCallQuota = 50000 },
    { name = "byok-power", callsPerMinute = 120, tokensPerMinute = 200000, monthlyCallQuota = 200000 }
  ]
}

run "legacy_default" {
  command = plan
  plan_options { target = [terraform_data.caller_contract, azurerm_api_management_api.proxy, azapi_resource.caller_fragment] }
  assert {
    condition     = azurerm_api_management_api.proxy.subscription_required && length(azapi_resource.caller_fragment) == 0
    error_message = "Default native admission must not create shared fragments."
  }
  assert {
    condition     = azurerm_api_management_api.proxy.name == "byok-proxy" && azurerm_api_management_api.proxy.path == "proxy"
    error_message = "The shared proxy must use generic API and route names."
  }
}

run "shared_key_only" {
  command = plan
  variables {
    arm_environment     = "usgovernment"
    caller_auth_rollout = "shared"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
  }
  plan_options { target = [azurerm_api_management_product_api.jwt, azurerm_api_management_api_operation_policy.responses] }
  assert {
    condition     = length(azapi_resource.caller_fragment) == 8 && length(azurerm_api_management_api_operation_policy.responses) == 4 && length(azurerm_api_management_product_api.jwt) == 0
    error_message = "Shared key-only mode must prepare all ownership components without open-product admission."
  }
  assert {
    condition     = alltrue([for fragment in azapi_resource.caller_fragment : startswith(fragment.name, "proxy-byok-") && !strcontains(fragment.body.properties.value, "include-fragment")])
    error_message = "Terraform fragments must remain namespaced and flat."
  }
  assert {
    condition     = local.caller_limits_policy == local.caller_package.fragments["byok-apply-caller-limits"]
    error_message = "Disabled JWT tiering must preserve the flat limiter exactly."
  }
}

run "coexistence_okta_fixture" {
  command = plan
  variables {
    caller_auth_rollout = "coexistence"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = true, issuer = "https://issuer.example.test/oauth2/fixture", openIdConfigUrl = "https://issuer.example.test/oauth2/fixture/.well-known/openid-configuration", audience = "api://fixture", requiredScope = "cli.invoke", clientIds = ["fixture-client"] }
    }
  }
  plan_options { target = [azurerm_api_management_product_api.jwt] }
  assert {
    condition     = length(azurerm_api_management_product_api.jwt) == 1 && azurerm_api_management_api.proxy.subscription_required
    error_message = "Coexistence links the guarded product without disabling native key admission."
  }
}

run "reject_unprepared_rollout" {
  command = plan
  variables { caller_auth_rollout = "shared" }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_missing_owner_state" {
  command = plan
  variables {
    caller_auth_rollout         = "shared"
    response_owner_previous_key = ""
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_coexistence_without_issuer" {
  command = plan
  variables {
    caller_auth_rollout = "coexistence"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_numeric_backend_origin" {
  command = plan
  variables {
    caller_auth_rollout     = "shared"
    existing_backend_origin = "https://127.0.0.1"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_zero_owner_key" {
  command = plan
  variables {
    caller_auth_rollout = "shared"
    response_owner_key  = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_native_product_collision" {
  command = plan
  variables {
    caller_auth_rollout   = "shared"
    existing_product_name = "proxy-jwt"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_unsupported_cloud" {
  command = plan
  variables {
    arm_environment     = "china"
    caller_auth_rollout = "shared"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "tiers_entra" {
  command = plan
  variables {
    caller_auth_rollout = "coexistence"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [{ claimValue = "Byok.Standard", tier = "byok-standard" }, { claimValue = "Byok.Power", tier = "byok-power" }] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [azurerm_api_management_product_api.jwt, azurerm_api_management_api_operation_policy.responses] }
  assert {
    condition = (azurerm_api_management_api.proxy.subscription_required && length(azapi_resource.caller_fragment) == 8 &&
      length(azurerm_api_management_api_operation_policy.responses) == 4 && length(azurerm_api_management_product_api.jwt) == 1 &&
      strcontains(azapi_resource.caller_fragment["byok-apply-caller-limits"].body.properties.value, "byokCallerTier") &&
    !strcontains(local.caller_limits_policy, "__BYOK_") && !strcontains(local.caller_limits_policy, "<include-fragment"))
    error_message = "Entra tiers must preserve native admission/ownership and render the flat inline tier selector."
  }
  assert {
    condition = (length(regexall("counter-key=\"@\\(\\(string\\)context.Variables\\[&quot;callerPrincipalKey&quot;\\]\\)\"", local.caller_limits_policy)) == 9 &&
      strcontains(local.caller_tier_branches[0], "calls=\"50000\"") && strcontains(local.caller_tier_branches[1], "calls=\"200000\"") &&
    alltrue([for branch in local.caller_tier_branches : strcontains(branch, "renewal-period=\"2592000\"")]))
    error_message = "All flat/selected-tier counters must share the immutable caller key with literal quota ceilings and unchanged windows."
  }
  assert {
    condition = (local.caller_package.tiering.version == 2 &&
      strcontains(local.caller_tier_branches[0], "<!-- Tier/group: Byok.Standard -->") &&
      strcontains(local.caller_tier_branches[0], "== &quot;byok-standard&quot;") &&
      strcontains(local.caller_tier_branches[1], "<!-- Tier/group: Byok.Power -->") &&
    !strcontains(local.caller_tier_branches[0], "Convert.FromBase64String"))
    error_message = "Version 2 branches must expose exact mapped labels and canonical tier literals without changing authorization."
  }
}

run "tiers_okta" {
  command = plan
  variables {
    arm_environment     = "public"
    caller_auth_rollout = "coexistence"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = false, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = true, issuer = "https://issuer.example.test/oauth2/fixture", openIdConfigUrl = "https://issuer.example.test/oauth2/fixture/.well-known/openid-configuration", audience = "api://fixture", requiredScope = "cli.invoke", clientIds = ["fixture-client"] }
    }
    caller_jwt_tiering = {
      entra = { enabled = false, mappings = [{ claimValue = "Disabled.Entra", tier = "byok-standard" }] }
      okta  = { enabled = true, claimName = "byok_tier", mappings = [{ claimValue = "standard", tier = "byok-standard" }] }
    }
  }
  plan_options { target = [azapi_resource.caller_fragment] }
  assert {
    condition = (jsondecode(base64decode(local.caller_tier_configuration)).okta.enabled &&
      !jsondecode(base64decode(local.caller_tier_configuration)).entra.enabled &&
      jsondecode(base64decode(local.caller_tier_configuration)).okta.mappings[0].tier == "byok-standard" &&
    strcontains(local.caller_limits_policy, "byokCallerTier"))
    error_message = "Okta tier claims must use the shared catalog without silently enabling Entra tiering."
  }
  assert {
    condition     = strcontains(local.caller_tier_branches[0], "<!-- Tier/group: standard -->")
    error_message = "An Okta-only tier must use its enabled issuer's exact label."
  }
}

run "tiers_monthly_groups" {
  command = plan
  variables {
    caller_auth_rollout = "coexistence"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
    product_tiers = [
      { name = "byok-standard", callsPerMinute = 60, tokensPerMinute = 150000, monthlyCallQuota = 50000 },
      { name = "byok-agentic", callsPerMinute = 120, tokensPerMinute = 900000, monthlyCallQuota = 200000 },
      { name = "byok-group-one-std", callsPerMinute = 60, tokensPerMinute = 150000, monthlyCallQuota = 50000, monthlyGroupTokenQuota = 90000000 },
      { name = "byok-group-one-pw", callsPerMinute = 120, tokensPerMinute = 600000, monthlyCallQuota = 200000, monthlyGroupTokenQuota = 80000000 }
    ]
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [
        { claimValue = "Fixture.Standard", tier = "byok-standard" },
        { claimValue = "Fixture.Group.STD", tier = "byok-group-one-std" },
        { claimValue = "Fixture.Group.PW", tier = "byok-group-one-pw" }
      ] }
      okta = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [azapi_resource.caller_fragment] }
  assert {
    condition = (length(local.caller_tier_catalog) == 3 &&
      length(regexall("<llm-token-limit ", local.caller_limits_policy)) == 2 &&
      length(regexall("token-quota-period=\"Monthly\"", local.caller_limits_policy)) == 2 &&
      strcontains(local.caller_tier_branches[1], "token-quota=\"90000000\"") &&
      strcontains(local.caller_tier_branches[2], "token-quota=\"80000000\"") &&
      strcontains(local.caller_group_monthly_policies["byok-group-one-std"], base64encode("byok:group-monthly-tokens:byok-group-one-std")) &&
      strcontains(local.caller_group_monthly_policies["byok-group-one-pw"], base64encode("byok:group-monthly-tokens:byok-group-one-pw")) &&
      strcontains(local.caller_group_monthly_policies["byok-group-one-std"], "<!-- Pool byok-group-one-std;") &&
      strcontains(local.caller_group_monthly_policies["byok-group-one-pw"], "<!-- Pool byok-group-one-pw;") &&
      strcontains(local.caller_limits_policy, "4 devs x USD25.00 = USD100.00/mo.") &&
      strcontains(local.caller_limits_policy, "N>0 devs x1000000 shared tokens/mo") &&
      length(regexall("Shared group monthly sizing;", local.caller_limits_policy)) == 1 &&
      !strcontains(local.caller_group_monthly_policies["byok-group-one-std"], "callerPrincipalKey") &&
    !strcontains(local.caller_limits_policy, "__BYOK_"))
    error_message = "Monthly group pools require distinct canonical group keys, explicit Monthly periods and independent amounts without enabling native-only tiers."
  }
}

run "monthly_group_comment_safe_name" {
  command = plan
  variables {
    caller_auth_rollout = "coexistence"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
    product_tiers = [{ name = "byok-group--it--pw", callsPerMinute = 120, tokensPerMinute = 600000, monthlyCallQuota = 200000, monthlyGroupTokenQuota = 90000000 }]
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [{ claimValue = "Fixture--Group", tier = "byok-group--it--pw" }] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [azapi_resource.caller_fragment] }
  assert {
    condition = (
      strcontains(local.caller_group_monthly_policies["byok-group--it--pw"], "<!-- Pool base64:${base64encode("byok-group--it--pw")};") &&
      strcontains(local.caller_group_monthly_policies["byok-group--it--pw"], base64encode("byok:group-monthly-tokens:byok-group--it--pw")) &&
      strcontains(local.caller_tier_branches[0], "<!-- Tier/group: base64:${base64encode("Fixture--Group")} -->") &&
      strcontains(local.caller_tier_branches[0], "== &quot;byok-group--it--pw&quot;") &&
      !strcontains(local.caller_limits_policy, "__BYOK_")
    )
    error_message = "XML-comment safety must not alter the canonical group counter or leave template markers unresolved."
  }
}

run "tiers_full_monthly_catalog" {
  command = plan
  variables {
    caller_auth_rollout = "coexistence"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = true, issuer = "https://issuer.example.test/oauth2/fixture", openIdConfigUrl = "https://issuer.example.test/oauth2/fixture/.well-known/openid-configuration", audience = "api://fixture", requiredScope = "cli.invoke", clientIds = ["fixture-client"] }
    }
    product_tiers = jsondecode(file("../../../infra/apim-tier-catalog.example.json"))
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [
        for ordinal, tier in jsondecode(file("../../../infra/apim-tier-catalog.example.json")) :
        { claimValue = "Fixture.Tier.${ordinal}", tier = tier.name } if tier.name != "byok-agentic"
      ] }
      okta = { enabled = true, claimName = "byok_tier", mappings = [
        for ordinal, tier in jsondecode(file("../../../infra/apim-tier-catalog.example.json")) :
        { claimValue = "Fixture.Tier.${ordinal}", tier = tier.name } if tier.name != "byok-agentic"
      ] }
    }
  }
  plan_options { target = [azapi_resource.caller_fragment] }
  assert {
    condition = (length(var.product_tiers) == length(jsondecode(file("../../../infra/apim-tier-catalog.example.json"))) &&
      length(local.caller_tier_catalog) == length([for tier in jsondecode(file("../../../infra/apim-tier-catalog.example.json")) : tier if tier.name != "byok-agentic"]) &&
      length(jsondecode(base64decode(local.caller_tier_configuration)).tiers) == length(local.caller_tier_catalog) &&
      alltrue([for tier in local.caller_tier_catalog :
        tier.monthlyGroupTokenQuota == null ? true :
      strcontains(local.caller_group_monthly_policies[tier.name], "token-quota=\"${tier.monthlyGroupTokenQuota}\"")]) &&
      length(regexall("token-quota-period=\"Monthly\"", local.caller_limits_policy)) == length([for tier in local.caller_tier_catalog : tier if tier.monthlyGroupTokenQuota != null]) &&
      length(regexall("Shared group monthly sizing;", local.caller_limits_policy)) == 1 &&
      !strcontains(local.caller_limits_policy, "__BYOK_") &&
    local.caller_limits_bytes <= 131072)
    error_message = "The full reviewed catalog must project every non-agentic JWT tier with independently configured monthly pools within the unchanged caller-only budget."
  }
}

run "readable_named_group_label_precedence" {
  command = plan
  variables {
    caller_auth_rollout = "coexistence"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = true, issuer = "https://issuer.example.test/oauth2/fixture", openIdConfigUrl = "https://issuer.example.test/oauth2/fixture/.well-known/openid-configuration", audience = "api://fixture", requiredScope = "cli.invoke", clientIds = ["fixture-client"] }
    }
    product_tiers = [{ name = "byok-group-other-pw", callsPerMinute = 120, tokensPerMinute = 600000, monthlyCallQuota = 200000, monthlyGroupTokenQuota = 90000000 }]
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [{ claimValue = "BYOK-GROUP-OTHER-PW", tier = "byok-group-other-pw" }] }
      okta  = { enabled = true, claimName = "byok_tier", mappings = [{ claimValue = "Okta.Space", tier = "byok-group-other-pw" }] }
    }
  }
  plan_options { target = [azapi_resource.caller_fragment] }
  assert {
    condition = (
      strcontains(local.caller_tier_branches[0], "<!-- Tier/group: BYOK-GROUP-OTHER-PW -->") &&
      strcontains(local.caller_tier_branches[0], "== &quot;byok-group-other-pw&quot;") &&
      jsondecode(base64decode(local.caller_tier_configuration)).okta.mappings[0].claimValue == "Okta.Space" &&
      strcontains(local.caller_group_monthly_policies["byok-group-other-pw"], base64encode("byok:group-monthly-tokens:byok-group-other-pw"))
    )
    error_message = "Readable comments must preserve exact group casing and deterministic issuer precedence without rewriting mappings or monthly keys."
  }
}

run "legacy_package_contract_without_monthly_quota" {
  command = plan
  variables {
    caller_policy_package = "tests/fixtures/legacy-tier-contract.json"
    caller_auth_rollout   = "shared"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [{ claimValue = "Byok.Standard", tier = "byok-standard" }] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  assert {
    condition     = local.caller_tiering_valid && local.caller_tier_branches[0] == base64encode("byok-standard")
    error_message = "A legacy v1 tier contract must retain its Base64 encoding and not require the optional group template without monthly quotas."
  }
}

run "reject_stale_monthly_package_contract" {
  command = plan
  variables {
    caller_policy_package = "tests/fixtures/legacy-tier-contract.json"
    caller_auth_rollout   = "shared"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
    product_tiers = [{ name = "byok-group-one-std", callsPerMinute = 60, tokensPerMinute = 150000, monthlyCallQuota = 50000, monthlyGroupTokenQuota = 90000000 }]
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [{ claimValue = "Fixture.Group.STD", tier = "byok-group-one-std" }] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_zero_monthly_group_quota" {
  command = plan
  variables {
    product_tiers = [{ name = "byok-group-one-std", callsPerMinute = 60, tokensPerMinute = 150000, monthlyCallQuota = 50000, monthlyGroupTokenQuota = 0 }]
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.product_tiers]
}

run "reject_fractional_monthly_group_quota" {
  command = plan
  variables {
    product_tiers = [{ name = "byok-group-one-std", callsPerMinute = 60, tokensPerMinute = 150000, monthlyCallQuota = 50000, monthlyGroupTokenQuota = 1.5 }]
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.product_tiers]
}

run "reject_negative_monthly_group_quota" {
  command = plan
  variables {
    product_tiers = [{ name = "byok-group-one-std", callsPerMinute = 60, tokensPerMinute = 150000, monthlyCallQuota = 50000, monthlyGroupTokenQuota = -1 }]
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.product_tiers]
}

run "reject_oversized_monthly_group_quota" {
  command = plan
  variables {
    product_tiers = [{ name = "byok-group-one-std", callsPerMinute = 60, tokensPerMinute = 150000, monthlyCallQuota = 50000, monthlyGroupTokenQuota = 2147483648 }]
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.product_tiers]
}

run "reject_over_forty_tier_mappings" {
  command = plan
  variables {
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [
        for ordinal in range(41) : { claimValue = "Fixture.Alias.${ordinal}", tier = "byok-standard" }
      ] }
      okta = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.caller_jwt_tiering]
}

run "reject_over_forty_mapped_tiers" {
  command = plan
  variables {
    caller_auth_rollout = "shared"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = true, issuer = "https://issuer.example.test/oauth2/fixture", openIdConfigUrl = "https://issuer.example.test/oauth2/fixture/.well-known/openid-configuration", audience = "api://fixture", requiredScope = "cli.invoke", clientIds = ["fixture-client"] }
    }
    product_tiers = [
      for ordinal in range(41) : { name = "fixture-tier-${ordinal}", callsPerMinute = 60, tokensPerMinute = 150000, monthlyCallQuota = 50000 }
    ]
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [
        for ordinal in range(40) : { claimValue = "Fixture.Tier.${ordinal}", tier = "fixture-tier-${ordinal}" }
      ] }
      okta = { enabled = true, claimName = "byok_tier", mappings = [{ claimValue = "Fixture.Tier.40", tier = "fixture-tier-40" }] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_tiers_without_shared_trust" {
  command = plan
  variables {
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [{ claimValue = "Byok.Standard", tier = "byok-standard" }] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_unknown_tier" {
  command = plan
  variables {
    caller_auth_rollout = "shared"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [{ claimValue = "Byok.Standard", tier = "not-in-catalog" }] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}

run "reject_empty_tier_mapping" {
  command = plan
  variables {
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.caller_jwt_tiering]
}

run "reject_duplicate_tier_mapping" {
  command = plan
  variables {
    caller_jwt_tiering = {
      entra = { enabled = false, mappings = [{ claimValue = "Byok.Standard", tier = "byok-standard" }, { claimValue = "Byok.Standard", tier = "byok-power" }] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.caller_jwt_tiering]
}

run "reject_reserved_tier_claim" {
  command = plan
  variables {
    caller_jwt_tiering = {
      entra = { enabled = false, mappings = [] }
      okta  = { enabled = false, claimName = "sub", mappings = [] }
    }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.caller_jwt_tiering]
}

run "reject_fractional_tier_quota" {
  command = plan
  variables {
    product_tiers = [{ name = "byok-standard", callsPerMinute = 60, tokensPerMinute = 100000, monthlyCallQuota = 1.5 }]
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.product_tiers]
}

run "reject_duplicate_catalog_tier" {
  command = plan
  variables {
    product_tiers = [
      { name = "byok-standard", callsPerMinute = 60, tokensPerMinute = 100000, monthlyCallQuota = 50000 },
      { name = "byok-standard", callsPerMinute = 120, tokensPerMinute = 200000, monthlyCallQuota = 200000 }
    ]
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [var.product_tiers]
}

run "reject_v2_tier_target" {
  command = plan
  variables {
    caller_auth_rollout = "shared"
    caller_auth_preparation = {
      enabled   = true, keyEnabled = true, entraEnabled = true, entraClientIds = [], jwtProductId = "proxy-jwt"
      oktaTrust = { enabled = false, issuer = "", openIdConfigUrl = "", audience = "", requiredScope = "", clientIds = [] }
    }
    caller_jwt_tiering = {
      entra = { enabled = true, mappings = [{ claimValue = "Byok.Standard", tier = "byok-standard" }] }
      okta  = { enabled = false, claimName = "byok_tier", mappings = [] }
    }
  }
  override_data {
    target = data.azurerm_api_management.apim
    values = { sku_name = "StandardV2_1" }
  }
  plan_options { target = [terraform_data.caller_contract] }
  expect_failures = [terraform_data.caller_contract]
}