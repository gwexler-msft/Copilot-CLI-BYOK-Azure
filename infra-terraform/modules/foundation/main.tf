resource "azurerm_log_analytics_workspace" "main" {
  name                = substr("log-${var.name_prefix}-${var.env_name}-${var.suffix}", 0, 63)
  location            = var.location
  resource_group_name = var.resource_group_name
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = var.tags
}

resource "azurerm_application_insights" "main" {
  name                       = substr("appi-${var.name_prefix}-${var.env_name}-${var.suffix}", 0, 63)
  location                   = var.location
  resource_group_name        = var.resource_group_name
  workspace_id               = azurerm_log_analytics_workspace.main.id
  application_type           = "web"
  internet_ingestion_enabled = true
  internet_query_enabled     = true
  tags                       = var.tags
}

resource "azurerm_network_security_group" "apim" {
  name                = "nsg-apim-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_network_security_rule" "apim_inbound" {
  for_each = {
    management      = { priority = 100, source = "ApiManagement", destination = "VirtualNetwork", port = "3443" }
    load_balancer   = { priority = 110, source = "AzureLoadBalancer", destination = "VirtualNetwork", port = "6390" }
    virtual_network = { priority = 120, source = "VirtualNetwork", destination = "VirtualNetwork", port = "*" }
  }

  name                        = each.key
  priority                    = each.value.priority
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = each.value.port
  source_address_prefix       = each.value.source
  destination_address_prefix  = each.value.destination
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.apim.name
}

resource "azurerm_network_security_rule" "apim_outbound" {
  for_each = var.network_options.restrict_apim_egress ? {
    vnet          = { priority = 100, destination = "VirtualNetwork", port = "*" }
    storage       = { priority = 110, destination = "Storage", port = "443" }
    key_vault     = { priority = 120, destination = "AzureKeyVault", port = "443" }
    monitor       = { priority = 130, destination = "AzureMonitor", port = "443" }
    entra         = { priority = 140, destination = "AzureActiveDirectory", port = "443" }
    sql           = { priority = 150, destination = "Sql", port = "443" }
    deny_internet = { priority = 4096, destination = "Internet", port = "*" }
  } : {}

  name                        = each.key
  priority                    = each.value.priority
  direction                   = "Outbound"
  access                      = each.key == "deny_internet" ? "Deny" : "Allow"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = each.value.port
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = each.value.destination
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.apim.name
}

resource "azurerm_network_security_group" "vm" {
  count               = var.network_options.deploy_test_vm && var.network_options.restrict_vm_egress ? 1 : 0
  name                = "nsg-vm-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_network_security_rule" "vm_deny_internet" {
  count                       = var.network_options.deploy_test_vm && var.network_options.restrict_vm_egress ? 1 : 0
  name                        = "deny-other-internet"
  priority                    = 4096
  direction                   = "Outbound"
  access                      = "Deny"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = "Internet"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm[0].name
}

resource "azurerm_network_security_group" "runner" {
  count               = var.network_options.deploy_gh_runner && var.network_options.restrict_runner_egress ? 1 : 0
  name                = "nsg-runner-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_public_ip" "nat" {
  count               = (var.network_options.deploy_test_vm && var.network_options.deploy_nat_gateway) || var.network_options.restrict_apim_egress || var.network_options.deploy_gh_runner ? 1 : 0
  name                = "pip-nat-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_nat_gateway" "main" {
  count                   = length(azurerm_public_ip.nat)
  name                    = "nat-${var.env_name}-${var.suffix}"
  location                = var.location
  resource_group_name     = var.resource_group_name
  sku_name                = "Standard"
  idle_timeout_in_minutes = 4
  tags                    = var.tags
}

resource "azurerm_nat_gateway_public_ip_association" "main" {
  count                = length(azurerm_nat_gateway.main)
  nat_gateway_id       = azurerm_nat_gateway.main[0].id
  public_ip_address_id = azurerm_public_ip.nat[0].id
}

resource "azurerm_virtual_network" "main" {
  name                = "vnet-${var.name_prefix}-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  address_space       = [var.vnet_cidr]
  tags                = var.tags
}

resource "azurerm_virtual_network_peering" "peer" {
  count                        = var.network_options.peer_vnet_resource_id != "" ? 1 : 0
  name                         = "peer-${var.env_name}-${var.suffix}"
  resource_group_name          = var.resource_group_name
  virtual_network_name         = azurerm_virtual_network.main.name
  remote_virtual_network_id    = var.network_options.peer_vnet_resource_id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = false
  allow_gateway_transit        = false
  use_remote_gateways          = false
}

resource "azurerm_subnet" "apim" {
  name                              = "snet-apim"
  resource_group_name               = var.resource_group_name
  virtual_network_name              = azurerm_virtual_network.main.name
  address_prefixes                  = ["${var.vnet_base}.1.0/27"]
  private_endpoint_network_policies = "Enabled"
  default_outbound_access_enabled   = !var.network_options.restrict_apim_egress
}

resource "azurerm_subnet_nat_gateway_association" "apim" {
  count          = var.network_options.restrict_apim_egress ? 1 : 0
  subnet_id      = azurerm_subnet.apim.id
  nat_gateway_id = azurerm_nat_gateway.main[0].id
}

resource "azurerm_subnet_network_security_group_association" "apim" {
  subnet_id                 = azurerm_subnet.apim.id
  network_security_group_id = azurerm_network_security_group.apim.id
}

resource "azurerm_subnet" "private_endpoints" {
  name                              = "snet-pe"
  resource_group_name               = var.resource_group_name
  virtual_network_name              = azurerm_virtual_network.main.name
  address_prefixes                  = ["${var.vnet_base}.2.0/24"]
  private_endpoint_network_policies = "Disabled"
  default_outbound_access_enabled   = !var.network_options.pin_subnet_private_outbound
}

resource "azurerm_subnet" "dns_inbound" {
  name                            = "snet-dns-in"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = ["${var.vnet_base}.3.0/28"]
  default_outbound_access_enabled = !var.network_options.pin_subnet_private_outbound

  delegation {
    name = "Microsoft.Network.dnsResolvers"
    service_delegation {
      name    = "Microsoft.Network/dnsResolvers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet" "vm" {
  count                           = var.network_options.deploy_test_vm ? 1 : 0
  name                            = "snet-vm"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = ["${var.vnet_base}.5.0/27"]
  default_outbound_access_enabled = !var.network_options.restrict_vm_egress
}

resource "azurerm_subnet_network_security_group_association" "vm" {
  count                     = var.network_options.deploy_test_vm && var.network_options.restrict_vm_egress ? 1 : 0
  subnet_id                 = azurerm_subnet.vm[0].id
  network_security_group_id = azurerm_network_security_group.vm[0].id
}

resource "azurerm_subnet_nat_gateway_association" "vm" {
  count          = var.network_options.deploy_test_vm && var.network_options.deploy_nat_gateway ? 1 : 0
  subnet_id      = azurerm_subnet.vm[0].id
  nat_gateway_id = azurerm_nat_gateway.main[0].id
}

resource "azurerm_subnet" "bastion" {
  count                           = var.network_options.deploy_test_vm ? 1 : 0
  name                            = "AzureBastionSubnet"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = ["${var.vnet_base}.6.0/26"]
  default_outbound_access_enabled = !var.network_options.pin_subnet_private_outbound
}

resource "azurerm_subnet" "runner" {
  count                           = var.network_options.deploy_gh_runner ? 1 : 0
  name                            = "snet-runner"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = [var.network_options.runner_subnet_cidr != "" ? var.network_options.runner_subnet_cidr : "${var.vnet_base}.4.0/27"]
  default_outbound_access_enabled = false

  delegation {
    name = "Microsoft.App.environments"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet_nat_gateway_association" "runner" {
  count          = var.network_options.deploy_gh_runner && !var.network_options.deploy_runner_firewall ? 1 : 0
  subnet_id      = azurerm_subnet.runner[0].id
  nat_gateway_id = azurerm_nat_gateway.main[0].id
}

resource "azurerm_subnet" "firewall" {
  count                = (var.network_options.deploy_gh_runner && var.network_options.deploy_runner_firewall) || var.network_options.deploy_apim_egress_firewall ? 1 : 0
  name                 = "AzureFirewallSubnet"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["${var.vnet_base}.7.0/26"]
}

resource "azurerm_subnet" "firewall_management" {
  count                = length(azurerm_subnet.firewall)
  name                 = "AzureFirewallManagementSubnet"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["${var.vnet_base}.8.0/26"]
}

resource "azurerm_subnet" "aci" {
  count                           = var.network_options.deploy_foundry_subkey_proxy ? 1 : 0
  name                            = "snet-aci"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = ["${var.vnet_base}.9.0/27"]
  default_outbound_access_enabled = true

  delegation {
    name = "Microsoft.ContainerInstance.containerGroups"
    service_delegation {
      name    = "Microsoft.ContainerInstance/containerGroups"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet" "register_environment" {
  count                           = var.network_options.deploy_register_environment_subnet ? 1 : 0
  name                            = "snet-cae-register"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = ["${var.vnet_base}.10.0/27"]
  default_outbound_access_enabled = !var.network_options.pin_subnet_private_outbound

  delegation {
    name = "Microsoft.App.environments"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet_nat_gateway_association" "register_environment" {
  count          = length(azurerm_subnet.register_environment)
  subnet_id      = azurerm_subnet.register_environment[0].id
  nat_gateway_id = azurerm_nat_gateway.main[0].id
}

resource "azurerm_subnet" "gateway" {
  count                           = var.network_options.deploy_vpn_gateway ? 1 : 0
  name                            = "GatewaySubnet"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = ["${var.vnet_base}.255.0/27"]
  default_outbound_access_enabled = !var.network_options.pin_subnet_private_outbound
}

resource "azurerm_public_ip" "vpn_gateway" {
  count               = var.network_options.deploy_vpn_gateway ? 1 : 0
  name                = "pip-vgw-${var.name_prefix}-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_virtual_network_gateway" "vpn" {
  count               = var.network_options.deploy_vpn_gateway ? 1 : 0
  name                = "vng-${var.name_prefix}-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  type                = "Vpn"
  vpn_type            = "RouteBased"
  active_active       = false
  bgp_enabled         = false
  sku                 = "VpnGw1"

  ip_configuration {
    name                          = "default"
    public_ip_address_id          = azurerm_public_ip.vpn_gateway[0].id
    private_ip_address_allocation = "Dynamic"
    subnet_id                     = azurerm_subnet.gateway[0].id
  }

  dynamic "vpn_client_configuration" {
    for_each = var.network_options.vpn_root_cert_public_data != "" ? [1] : []
    content {
      address_space        = ["172.16.0.0/24"]
      vpn_client_protocols = ["OpenVPN"]
      root_certificate {
        name             = "client-root"
        public_cert_data = var.network_options.vpn_root_cert_public_data
      }
    }
  }
}

resource "azurerm_private_dns_zone" "openai" {
  name                = var.cloud.openai_dns_zone
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone" "cognitive" {
  name                = var.cloud.cognitive_dns_zone
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone" "ai" {
  count               = var.cloud.ai_dns_zone != "" ? 1 : 0
  name                = var.cloud.ai_dns_zone
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "cognitive_zones" {
  for_each = merge({
    openai    = azurerm_private_dns_zone.openai.id
    cognitive = azurerm_private_dns_zone.cognitive.id
  }, var.cloud.ai_dns_zone != "" ? { ai = azurerm_private_dns_zone.ai[0].id } : {})

  name                  = "${each.key}-${var.suffix}"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = split("/", each.value)[8]
  virtual_network_id    = azurerm_virtual_network.main.id
}

resource "azurerm_private_dns_zone_virtual_network_link" "peer_cognitive_zones" {
  for_each = var.network_options.peer_vnet_resource_id != "" ? merge({
    openai    = azurerm_private_dns_zone.openai.name
    cognitive = azurerm_private_dns_zone.cognitive.name
  }, var.cloud.ai_dns_zone != "" ? { ai = azurerm_private_dns_zone.ai[0].name } : {}) : {}

  name                  = "${each.key}-peer-${var.suffix}"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = each.value
  virtual_network_id    = var.network_options.peer_vnet_resource_id
  registration_enabled  = false
}

resource "azurerm_private_dns_zone" "vault" {
  count               = var.network_options.deploy_gh_runner || var.network_options.deploy_register_environment_subnet ? 1 : 0
  name                = var.cloud.vault_dns_zone
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "vault" {
  count                 = length(azurerm_private_dns_zone.vault)
  name                  = "vault-${var.suffix}"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.vault[0].name
  virtual_network_id    = azurerm_virtual_network.main.id
}

resource "azurerm_private_dns_zone" "internal" {
  name                = "byok.internal"
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "internal" {
  name                  = "byok-internal-${var.suffix}"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.internal.name
  virtual_network_id    = azurerm_virtual_network.main.id
}

resource "azurerm_public_ip" "firewall_data" {
  count               = length(azurerm_subnet.firewall)
  name                = "pip-fw-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_public_ip" "firewall_management" {
  count               = var.network_options.runner_firewall_tier == "Basic" ? length(azurerm_subnet.firewall) : 0
  name                = "pip-fw-mgmt-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_firewall_policy" "main" {
  count               = length(azurerm_subnet.firewall)
  name                = "afwp-${var.name_prefix}-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  sku                 = var.network_options.runner_firewall_tier
  tags                = var.tags
}

resource "azurerm_firewall" "main" {
  count               = length(azurerm_subnet.firewall)
  name                = "afw-${var.name_prefix}-${var.env_name}-${var.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  sku_name            = "AZFW_VNet"
  sku_tier            = var.network_options.runner_firewall_tier
  firewall_policy_id  = azurerm_firewall_policy.main[0].id

  ip_configuration {
    name                 = "data-plane"
    subnet_id            = azurerm_subnet.firewall[0].id
    public_ip_address_id = azurerm_public_ip.firewall_data[0].id
  }

  dynamic "management_ip_configuration" {
    for_each = length(azurerm_public_ip.firewall_management) > 0 ? [1] : []
    content {
      name                 = "management"
      subnet_id            = azurerm_subnet.firewall_management[0].id
      public_ip_address_id = azurerm_public_ip.firewall_management[0].id
    }
  }
}

resource "azurerm_firewall_policy_rule_collection_group" "egress" {
  count              = length(azurerm_firewall_policy.main)
  name               = "byok-egress"
  firewall_policy_id = azurerm_firewall_policy.main[0].id
  priority           = 200

  application_rule_collection {
    name     = "application-egress"
    priority = 100
    action   = "Allow"

    rule {
      name = "approved-azure-github-fqdns"
      source_addresses = compact(concat(
        var.network_options.deploy_gh_runner && var.network_options.deploy_runner_firewall ? [var.network_options.runner_subnet_cidr != "" ? var.network_options.runner_subnet_cidr : "${var.vnet_base}.4.0/27"] : [],
        var.network_options.deploy_apim_egress_firewall ? ["${var.vnet_base}.1.0/27"] : []
      ))
      destination_fqdns = concat([
        "*.github.com",
        "github.com",
        "*.githubusercontent.com",
        "*.actions.githubusercontent.com",
        "*.blob.core.windows.net",
        "*.blob.core.usgovcloudapi.net",
        "*.mcr.microsoft.com",
        "mcr.microsoft.com",
        "*.npmjs.org",
        "nodejs.org"
      ], var.network_options.runner_firewall_additional_fqdns)
      protocols {
        type = "Https"
        port = 443
      }
      protocols {
        type = "Http"
        port = 80
      }
    }
  }

  network_rule_collection {
    name     = "dns"
    priority = 110
    action   = "Allow"

    rule {
      name                  = "azure-dns"
      protocols             = ["UDP"]
      source_addresses      = ["${var.vnet_base}.0.0/16"]
      destination_addresses = ["168.63.129.16"]
      destination_ports     = ["53"]
    }
  }
}

resource "azurerm_route_table" "firewall" {
  count                         = (var.network_options.deploy_gh_runner && var.network_options.deploy_runner_firewall) || var.network_options.route_apim_egress_through_firewall ? 1 : 0
  name                          = "rt-firewall-${var.env_name}-${var.suffix}"
  location                      = var.location
  resource_group_name           = var.resource_group_name
  bgp_route_propagation_enabled = false
  tags                          = var.tags
}

resource "azurerm_route" "firewall_default" {
  count                  = length(azurerm_route_table.firewall)
  name                   = "default-to-firewall"
  resource_group_name    = var.resource_group_name
  route_table_name       = azurerm_route_table.firewall[0].name
  address_prefix         = "0.0.0.0/0"
  next_hop_type          = "VirtualAppliance"
  next_hop_in_ip_address = azurerm_firewall.main[0].ip_configuration[0].private_ip_address
}

resource "azurerm_subnet_route_table_association" "apim_firewall" {
  count          = var.network_options.route_apim_egress_through_firewall ? 1 : 0
  subnet_id      = azurerm_subnet.apim.id
  route_table_id = azurerm_route_table.firewall[0].id
}

resource "azurerm_subnet_route_table_association" "runner_firewall" {
  count          = var.network_options.deploy_gh_runner && var.network_options.deploy_runner_firewall ? 1 : 0
  subnet_id      = azurerm_subnet.runner[0].id
  route_table_id = azurerm_route_table.firewall[0].id
}
