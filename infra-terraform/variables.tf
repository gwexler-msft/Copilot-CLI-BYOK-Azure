variable "name_prefix" {
  type    = string
  default = "copilot-byok"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,39}$", var.name_prefix))
    error_message = "name_prefix must be lowercase alphanumeric/hyphen text."
  }
}

variable "env_name" {
  type    = string
  default = "gov-pilot"
}

variable "location" {
  type    = string
  default = "usgovvirginia"
}

variable "cloud_env" {
  type    = string
  default = "AzureUSGovernment"
  validation {
    condition     = contains(["AzureCloud", "AzureUSGovernment"], var.cloud_env)
    error_message = "cloud_env must be AzureCloud or AzureUSGovernment."
  }
}

variable "vnet_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "resource_group_name" {
  type    = string
  default = ""
}

variable "apim_publisher_email" {
  type = string
}

variable "apim_publisher_name" {
  type    = string
  default = "Copilot BYOK Gateway"
}

variable "apim_sku" {
  type    = string
  default = "Developer"
  validation {
    condition     = contains(["Developer", "Premium"], var.apim_sku)
    error_message = "apim_sku must be Developer or Premium."
  }
}

variable "deploy_aoai" {
  type    = bool
  default = false
}

variable "deploy_foundry" {
  type    = bool
  default = true
}

variable "deploy_foundry_commercial" {
  type    = bool
  default = false
}

variable "deploy_backend_pool" {
  type    = bool
  default = false
}

variable "model" {
  type = object({
    name                 = string
    version              = string
    sku                  = string
    capacity             = number
    exposed_name         = string
    foundry_name         = optional(string)
    foundry_version      = optional(string)
    foundry_sku          = optional(string)
    foundry_capacity     = optional(number)
    foundry_exposed_name = optional(string)
  })
  default = {
    name         = "gpt-5.6-sol"
    version      = "2026-07-09"
    sku          = "DataZoneStandard"
    capacity     = 250
    exposed_name = "gpt-5.6-sol"
  }
}

variable "mini_model" {
  type = object({
    enabled      = bool
    name         = string
    version      = string
    sku          = string
    capacity     = number
    exposed_name = string
  })
  default = {
    enabled      = true
    name         = "gpt-5.6-luna"
    version      = "2026-07-09"
    sku          = "DataZoneStandard"
    capacity     = 250
    exposed_name = "gpt-5.6-luna"
  }
}

variable "additional_models" {
  type = list(object({
    name            = string
    version         = string
    sku             = string
    capacity        = number
    exposed_name    = string
    rai_policy_name = optional(string)
  }))
  default = []
}

variable "rai_policy_name" {
  type    = string
  default = "byok-coding"
}

variable "foundry_allow_project_management" {
  type    = bool
  default = true
}

variable "foundry_regions" {
  type = list(object({
    location            = string
    model_capacity      = number
    mini_model_capacity = number
  }))
  default = []
}

variable "aoai_regions" {
  type = list(object({
    location            = string
    model_capacity      = number
    mini_model_capacity = number
  }))
  default = []
}

variable "auth_mode" {
  type    = string
  default = "subscriptionKey"
  validation {
    condition     = contains(["subscriptionKey", "jwt"], var.auth_mode)
    error_message = "auth_mode must be subscriptionKey or jwt."
  }
}

variable "entra" {
  type = object({
    tenant_id      = string
    api_app_id_uri = string
    api_audience   = string
    required_scope = optional(string, "cli.invoke")
  })
}

variable "caller_auth" {
  type = object({
    preparation_enabled = optional(bool, false)
    key_enabled         = optional(bool, true)
    entra_enabled       = optional(bool, false)
    entra_client_ids    = optional(list(string), [])
    okta = optional(object({
      enabled            = bool
      issuer             = string
      open_id_config_url = string
      audience           = string
      required_scope     = string
      client_ids         = list(string)
      }), {
      enabled            = false
      issuer             = ""
      open_id_config_url = ""
      audience           = ""
      required_scope     = ""
      client_ids         = []
    })
    rollout = optional(string, "legacy")
  })
  default = {}
}

variable "routing" {
  type = object({
    aoai_pinned_models     = optional(string, "")
    commercial_models      = optional(string, "")
    foundry_model_types    = optional(string, "{}")
    aoai_model_types       = optional(string, "{}")
    commercial_model_types = optional(string, "{}")
    auto_sentinel          = optional(string, "auto,byok-auto")
    length_threshold       = optional(number, 2000)
    ambiguous_band         = optional(number, 1500)
    classifier_enabled     = optional(bool, false)
    group_usage_telemetry  = optional(bool, false)
    prompt_telemetry       = optional(bool, false)
  })
  default = {}
}

variable "commercial_foundry" {
  type = object({
    base_url            = optional(string, "")
    api_version         = optional(string, "2025-04-01-preview")
    auth_mode           = optional(string, "servicePrincipalFederated")
    audience            = optional(string, "")
    api_key             = optional(string, "")
    tenant_id           = optional(string, "")
    client_id           = optional(string, "")
    client_secret       = optional(string, "")
    token_resource      = optional(string, "https://cognitiveservices.azure.com")
    authority_host      = optional(string, "login.microsoftonline.com")
    anthropic_models    = optional(string, "")
    anthropic_version   = optional(string, "2023-06-01")
    anthropic_path      = optional(string, "/v1/messages")
    egress_destinations = optional(list(string), [])
  })
  default   = {}
  sensitive = true
}

variable "product_tiers" {
  type = list(object({
    name                      = string
    display_name              = string
    description               = string
    calls_per_minute          = number
    tokens_per_minute         = number
    monthly_call_quota        = number
    monthly_group_token_quota = optional(number)
  }))
  default = [
    {
      name               = "byok-standard"
      display_name       = "BYOK Standard"
      description        = "Standard developer tier"
      calls_per_minute   = 60
      tokens_per_minute  = 100000
      monthly_call_quota = 50000
    },
    {
      name               = "byok-power"
      display_name       = "BYOK Power"
      description        = "Power developer tier"
      calls_per_minute   = 120
      tokens_per_minute  = 200000
      monthly_call_quota = 200000
    }
  ]
}

variable "test_subscriptions" {
  type = list(object({ name = string, product = string }))
  default = [
    { name = "dev1", product = "byok-standard" },
    { name = "dev2", product = "byok-power" }
  ]
}

variable "deploy_test_subscriptions" {
  type    = bool
  default = true
}

variable "jwt_limits" {
  type = object({
    calls_per_minute   = optional(number, 120)
    tokens_per_minute  = optional(number, 200000)
    monthly_call_quota = optional(number, 200000)
  })
  default = {}
}

variable "network_options" {
  type = object({
    deploy_vpn_gateway                 = optional(bool, false)
    vpn_root_cert_public_data          = optional(string, "")
    peer_vnet_resource_id              = optional(string, "")
    deploy_test_vm                     = optional(bool, false)
    deploy_nat_gateway                 = optional(bool, true)
    restrict_vm_egress                 = optional(bool, true)
    restrict_apim_egress               = optional(bool, true)
    pin_subnet_private_outbound        = optional(bool, false)
    deploy_apim_private_dns            = optional(bool, true)
    deploy_gh_runner                   = optional(bool, false)
    runner_subnet_cidr                 = optional(string, "")
    restrict_runner_egress             = optional(bool, false)
    runner_image_registry_cidrs        = optional(list(string), [])
    deploy_runner_firewall             = optional(bool, false)
    deploy_apim_egress_firewall        = optional(bool, false)
    route_apim_egress_through_firewall = optional(bool, false)
    runner_firewall_tier               = optional(string, "Basic")
    runner_firewall_additional_fqdns   = optional(list(string), [])
    deploy_foundry_subkey_proxy        = optional(bool, false)
    deploy_proxy_dns_reconciler        = optional(bool, true)
    deploy_register_environment_subnet = optional(bool, false)
  })
  default   = {}
  sensitive = true
}

variable "deploy_test_stack" {
  type    = bool
  default = false
}

variable "deployer_principal_id" {
  type    = string
  default = ""
}

variable "assign_aoai_rbac" {
  type    = bool
  default = true
}

variable "playground_principal_ids" {
  type    = list(string)
  default = []
}

variable "playground_principal_type" {
  type    = string
  default = "User"
}

variable "test_vm" {
  type = object({
    admin_username           = optional(string, "byokadmin")
    admin_password           = optional(string, "")
    aad_login_principal_id   = optional(string, "")
    aad_login_principal_type = optional(string, "Group")
    vm_size                  = optional(string, "Standard_D2as_v6")
  })
  default   = {}
  sensitive = true
}

variable "github_runner" {
  type = object({
    image                      = optional(string, "mcr.microsoft.com/azure-cli:latest")
    event_image                = optional(string, "myoung34/github-runner:latest")
    repository                 = optional(string, "<OWNER>/<REPO>")
    fic_env_subjects           = optional(list(string), [])
    auth_mode                  = optional(string, "app")
    app_id                     = optional(string, "")
    app_installation_id        = optional(string, "")
    app_private_key            = optional(string, "")
    pat                        = optional(string, "")
    secret_from_key_vault      = optional(bool, false)
    use_acr_runner_image       = optional(bool, false)
    image_tag                  = optional(string, "latest")
    labels                     = optional(string, "")
    max_runners                = optional(number, 5)
    deploy_kv_private_endpoint = optional(bool, false)
  })
  default   = {}
  sensitive = true
}

variable "backend_pool" {
  type = object({
    strategy         = optional(string, "priority")
    circuit_breaker  = optional(bool, true)
    failure_count    = optional(number, 5)
    breaker_interval = optional(string, "PT1M")
    trip_duration    = optional(string, "PT1M")
  })
  default = {}
}

variable "register" {
  type = object({
    deploy                  = optional(bool, false)
    image                   = optional(string, "mcr.microsoft.com/dotnet/samples:aspnetapp")
    easy_auth_client_id     = optional(string, "")
    easy_auth_client_secret = optional(string, "")
    easy_auth_secret_kv_uri = optional(string, "")
    admin_group_id          = optional(string, "")
    power_group_id          = optional(string, "")
    tier_map                = optional(list(object({ group_id = string, product_id = string })), [])
    private_networking      = optional(bool, true)
    vnet_integrated         = optional(bool, false)
    acr_agent_pool = optional(object({
      mode  = string
      tier  = optional(string, "S1")
      count = optional(number, 1)
    }), { mode = "Disabled", tier = "S1", count = 0 })
    existing_role_assignment_id = optional(string, "")
  })
  default   = {}
  sensitive = true
}

variable "notifications" {
  type = object({
    deploy                      = optional(bool, false)
    job_image                   = optional(string, "")
    managed_environment_id      = optional(string, "")
    registry_id                 = optional(string, "")
    workspace_id                = optional(string, "")
    job_log_schema              = optional(string, "ContainerAppConsoleLogs_CL")
    scope_alias                 = optional(string, "")
    configuration_sha256        = optional(string, "")
    configuration_base64        = optional(string, "")
    catalog_base64              = optional(string, "")
    pricing_base64              = optional(string, "")
    ingestion_lag_minutes       = optional(number, 30)
    completion_deadline_minutes = optional(number, 60)
    first_business_date         = optional(string, "")
    job_mode                    = optional(string, "Disabled")
    mail_sending_enabled        = optional(bool, false)
    health_monitoring_enabled   = optional(bool, false)
    health_action_group_name    = optional(string, "")
    health_action_group_rg      = optional(string, "")
  })
  default   = {}
  sensitive = true
}

variable "group_quota_monitoring" {
  type = object({
    deploy            = optional(bool, false)
    enabled           = optional(bool, false)
    action_group_name = optional(string, "byok-group-quota")
    email_receivers   = optional(list(object({ name = string, email_address = string })), [])
  })
  default = {}
}

variable "private_client_access" {
  type = object({
    deploy                 = optional(bool, false)
    client_resource_group  = optional(string, "")
    client_vnet_name       = optional(string, "")
    client_nsg_name        = optional(string, "")
    client_gateway_address = optional(string, "")
    client_dns_zone        = optional(string, "")
    gateway_resource_group = optional(string, "")
    gateway_vnet_name      = optional(string, "")
    gateway_subnet_names   = optional(list(string), [])
    gateway_nsg_name       = optional(string, "")
  })
  default = {}
}

variable "deploy_anthropic_route" {
  type    = bool
  default = false
}

variable "subkey_proxy_image" {
  type    = string
  default = "mcr.microsoft.com/mirror/docker/library/nginx:1.25"
}

variable "response_owner_keys" {
  type      = object({ current = optional(string, ""), previous = optional(string, "") })
  default   = {}
  sensitive = true
}

variable "tags" {
  type    = map(string)
  default = {}
}
