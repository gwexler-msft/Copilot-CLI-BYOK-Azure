data "azurerm_subscription" "current" {}

data "azurerm_resource_group" "current" {
  name = var.resource_group_name
}

locals {
  active         = var.notifications.job_mode != "Disabled"
  mail_active    = local.active && var.notifications.mail_sending_enabled
  job_name       = substr("${var.name_prefix}-report-job", 0, 32)
  registry_parts = split("/", var.notifications.registry_id)
  registry_name  = local.registry_parts[length(local.registry_parts) - 1]
  registry_rg    = local.registry_parts[4]
}

data "azurerm_container_registry" "external" {
  name                = local.registry_name
  resource_group_name = local.registry_rg
}

resource "azurerm_user_assigned_identity" "workload" {
  name                = "${var.name_prefix}-report-mail"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_user_assigned_identity" "health" {
  name                = "${var.name_prefix}-report-health"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_role_definition" "query" {
  name        = "${var.name_prefix}-report-query"
  description = "Read-only query access for group usage notification reporting"
  scope       = data.azurerm_subscription.current.id

  permissions {
    actions = [
      "Microsoft.OperationalInsights/workspaces/read",
      "Microsoft.OperationalInsights/workspaces/query/AppMetrics/read"
    ]
    not_actions = []
  }

  assignable_scopes = [data.azurerm_subscription.current.id]
}

resource "azurerm_role_definition" "health_query" {
  name        = "${var.name_prefix}-report-health-query"
  description = "Read-only health log query access for group usage notification jobs"
  scope       = data.azurerm_subscription.current.id

  permissions {
    actions = [
      "Microsoft.OperationalInsights/workspaces/read",
      "Microsoft.OperationalInsights/workspaces/query/ContainerAppConsoleLogs_CL/read",
      "Microsoft.OperationalInsights/workspaces/query/ContainerAppSystemLogs_CL/read"
    ]
    not_actions = []
  }

  assignable_scopes = [data.azurerm_subscription.current.id]
}

resource "azurerm_role_assignment" "registry" {
  scope                = var.notifications.registry_id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.workload.principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "query" {
  scope              = var.notifications.workspace_id
  role_definition_id = azurerm_role_definition.query.role_definition_resource_id
  principal_id       = azurerm_user_assigned_identity.workload.principal_id
  principal_type     = "ServicePrincipal"
}

resource "azurerm_role_assignment" "health_query" {
  scope              = var.notifications.workspace_id
  role_definition_id = azurerm_role_definition.health_query.role_definition_resource_id
  principal_id       = azurerm_user_assigned_identity.health.principal_id
  principal_type     = "ServicePrincipal"
}

resource "azapi_resource" "job" {
  type      = "Microsoft.App/jobs@2025-01-01"
  name      = local.job_name
  parent_id = data.azurerm_resource_group.current.id
  location  = var.location
  tags      = var.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.workload.id]
  }

  body = {
    properties = {
      environmentId       = var.notifications.managed_environment_id
      workloadProfileName = "Consumption"
      configuration = {
        triggerType       = var.notifications.job_mode == "Scheduled" ? "Schedule" : "Manual"
        replicaTimeout    = 10800
        replicaRetryLimit = 0
        manualTriggerConfig = var.notifications.job_mode == "Scheduled" ? null : {
          parallelism            = 1
          replicaCompletionCount = 1
        }
        scheduleTriggerConfig = var.notifications.job_mode == "Scheduled" ? {
          cronExpression         = "0 12,13 * * *"
          parallelism            = 1
          replicaCompletionCount = 1
        } : null
        registries = [{
          server   = data.azurerm_container_registry.external.login_server
          identity = azurerm_user_assigned_identity.workload.id
        }]
        secrets = [
          { name = "report-configuration", value = var.notifications.configuration_base64 },
          { name = "report-catalog", value = var.notifications.catalog_base64 },
          { name = "report-pricing", value = var.notifications.pricing_base64 }
        ]
      }
      template = {
        containers = [{
          name      = "notification"
          image     = var.notifications.job_image
          command   = ["pwsh"]
          args      = ["-NoLogo", "-NoProfile", "-NonInteractive", "-File", "/opt/worker/scripts/run-apim-group-notification-job.ps1"]
          resources = { cpu = 0.5, memory = "1Gi" }
          env = [
            { name = "REPORT_CLOUD", value = "AzureUSGovernment" },
            { name = "AZURE_SUBSCRIPTION_ID", value = data.azurerm_subscription.current.subscription_id },
            { name = "AZURE_CLIENT_ID", value = azurerm_user_assigned_identity.workload.client_id },
            { name = "REPORT_SCOPE_ALIAS", value = var.notifications.scope_alias },
            { name = "REPORT_JOB_RESOURCE_ID", value = "${data.azurerm_resource_group.current.id}/providers/Microsoft.App/jobs/${local.job_name}" },
            { name = "REPORT_CONFIG_SHA256", value = var.notifications.configuration_sha256 },
            { name = "REPORT_IMAGE_DIGEST", value = split("@", var.notifications.job_image)[length(split("@", var.notifications.job_image)) - 1] },
            { name = "REPORT_JOB_ENABLED", value = tostring(local.active) },
            { name = "REPORT_MAIL_ENABLED", value = tostring(local.mail_active) },
            { name = "REPORT_LAG_MINUTES", value = tostring(var.notifications.ingestion_lag_minutes) },
            { name = "REPORT_DEADLINE_MINUTES", value = tostring(var.notifications.completion_deadline_minutes) },
            { name = "REPORT_FIRST_BUSINESS_DATE", value = var.notifications.first_business_date },
            { name = "REPORT_CONFIGURATION_BASE64", secretRef = "report-configuration" },
            { name = "REPORT_CATALOG_BASE64", secretRef = "report-catalog" },
            { name = "REPORT_PRICING_BASE64", secretRef = "report-pricing" }
          ]
        }]
      }
    }
  }

  depends_on = [azurerm_role_assignment.registry, azurerm_role_assignment.query]
}

resource "azapi_resource" "health_alert" {
  count = local.active && var.notifications.health_monitoring_enabled && var.notifications.health_action_group_name != "" ? 1 : 0

  type      = "Microsoft.Insights/scheduledQueryRules@2023-12-01"
  name      = "${var.name_prefix}-report-health"
  parent_id = data.azurerm_resource_group.current.id
  location  = var.location
  tags      = var.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.health.id]
  }

  body = {
    properties = {
      description         = "BYOK group notification reporting and mail submission health"
      displayName         = "${var.name_prefix}-report-health"
      enabled             = true
      evaluationFrequency = "PT5M"
      windowSize          = "P2D"
      severity            = 2
      autoMitigate        = true
      scopes              = [var.notifications.workspace_id]
      criteria = {
        allOf = [{
          query           = "AppMetrics | where Name has 'group-report' | summarize reportCount=count()"
          timeAggregation = "Count"
          operator        = "LessThan"
          threshold       = 1
          failingPeriods  = { numberOfEvaluationPeriods = 1, minFailingPeriodsToAlert = 1 }
        }]
      }
      actions = {
        actionGroups = ["/subscriptions/${data.azurerm_subscription.current.subscription_id}/resourceGroups/${var.notifications.health_action_group_rg != "" ? var.notifications.health_action_group_rg : var.resource_group_name}/providers/Microsoft.Insights/actionGroups/${var.notifications.health_action_group_name}"]
      }
    }
  }

  depends_on = [azurerm_role_assignment.health_query]
}
