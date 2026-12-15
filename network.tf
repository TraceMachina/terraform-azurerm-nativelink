# ─────────────────────────────────────────────────────────────────────────────
# Resource group, VNet, NAT gateway and subnets
# ─────────────────────────────────────────────────────────────────────────────

locals {
  resource_group_name = var.resource_group_name != "" ? var.resource_group_name : "${var.name_prefix}-rg"

  # Indexed lists for deterministic Azure NSG priorities (100-4096, unique per
  # direction). Azure rejects duplicate priorities in the same NSG.
  api_allowed_cidrs_indexed = { for i, cidr in var.api_allowed_cidrs : i => cidr }

  reachable_vm_egress_rules = {
    for idx, pair in flatten([
      for cidr in var.reachable_vm_cidrs : [
        for port in var.reachable_vm_ports : {
          key         = "${cidr}-${port.min}-${port.max}"
          cidr        = cidr
          min         = port.min
          max         = port.max
          description = port.description
        }
      ]
    ]) : idx => pair
  }

  client_access_ingress_rules = {
    for idx, pair in flatten([
      for src in [
        { label = "pods", cidr = var.pod_subnet_cidr },
        { label = "nodes", cidr = var.node_subnet_cidr },
        ] : [
        for port in var.reachable_vm_ports : {
          key         = "${src.label}-${port.min}-${port.max}"
          label       = src.label
          cidr        = src.cidr
          min         = port.min
          max         = port.max
          description = port.description
        }
      ]
    ]) : idx => pair
  }
}

resource "azurerm_resource_group" "this" {
  name     = local.resource_group_name
  location = var.location
  tags     = var.tags
}

resource "azurerm_virtual_network" "this" {
  name                = "${var.name_prefix}-vnet"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  address_space       = [var.vnet_cidr]
  tags                = var.tags
}

# Dedicated outbound egress via NAT Gateway. Keeps outbound SNAT deterministic
# and avoids Standard Load Balancer SNAT port exhaustion during large builds or
# concurrent container image pulls.
resource "azurerm_public_ip" "nat" {
  name                = "${var.name_prefix}-nat-pip"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_nat_gateway" "this" {
  name                    = "${var.name_prefix}-nat"
  location                = azurerm_resource_group.this.location
  resource_group_name     = azurerm_resource_group.this.name
  sku_name                = "Standard"
  idle_timeout_in_minutes = 10
  tags                    = var.tags
}

resource "azurerm_nat_gateway_public_ip_association" "this" {
  nat_gateway_id       = azurerm_nat_gateway.this.id
  public_ip_address_id = azurerm_public_ip.nat.id
}

# ─────────────────────────────────────────────────────────────────────────────
# Subnets (Azure CNI Dynamic IP Allocation / Pod Subnet)
#
# Nodes draw addresses from `nodes`; pods draw real, routable VNet addresses
# from `pods`. Unlike overlay networking (kubenet / CNI Overlay), pod traffic
# leaving the cluster keeps its pod IP rather than being SNAT'd to a node IP,
# which makes pods reachable from other VMs in this VNet or a peered VNet.
# ─────────────────────────────────────────────────────────────────────────────

resource "azurerm_subnet" "nodes" {
  name                            = "${var.name_prefix}-snet-nodes"
  resource_group_name             = azurerm_resource_group.this.name
  virtual_network_name            = azurerm_virtual_network.this.name
  address_prefixes                = [var.node_subnet_cidr]
  default_outbound_access_enabled = false
  service_endpoints               = ["Microsoft.Storage"]
}

resource "azurerm_subnet" "pods" {
  name                            = "${var.name_prefix}-snet-pods"
  resource_group_name             = azurerm_resource_group.this.name
  virtual_network_name            = azurerm_virtual_network.this.name
  address_prefixes                = [var.pod_subnet_cidr]
  default_outbound_access_enabled = false
  service_endpoints               = ["Microsoft.Storage"]

  delegation {
    name = "aks-pod-subnet"

    service_delegation {
      name = "Microsoft.ContainerService/managedClusters"
      actions = [
        "Microsoft.Network/virtualNetworks/subnets/join/action",
      ]
    }
  }
}

resource "azurerm_subnet_nat_gateway_association" "nodes" {
  subnet_id      = azurerm_subnet.nodes.id
  nat_gateway_id = azurerm_nat_gateway.this.id
}

resource "azurerm_subnet_nat_gateway_association" "pods" {
  subnet_id      = azurerm_subnet.pods.id
  nat_gateway_id = azurerm_nat_gateway.this.id
}

# Optional VNet peering toward a remote VNet holding VMs that NativeLink pods
# must reach. Peering in Azure is bidirectional: the remote VNet must also peer
# back to azurerm_virtual_network.this.id.
resource "azurerm_virtual_network_peering" "to_peer" {
  count = var.peer_vnet_id != "" ? 1 : 0

  name                         = "${var.name_prefix}-to-peer"
  resource_group_name          = azurerm_resource_group.this.name
  virtual_network_name         = azurerm_virtual_network.this.name
  remote_virtual_network_id    = var.peer_vnet_id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

# ─────────────────────────────────────────────────────────────────────────────
# Network security groups
# ─────────────────────────────────────────────────────────────────────────────

resource "azurerm_network_security_group" "nodes" {
  name                = "${var.name_prefix}-nsg-nodes"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  tags                = var.tags
}

resource "azurerm_network_security_group" "pods" {
  name                = "${var.name_prefix}-nsg-pods"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  tags                = var.tags
}

# Attach this NSG to the NICs or subnet of non-AKS VMs that NativeLink pods
# need to reach. It permits ingress from both the pod and node subnets on
# reachable_vm_ports. Its ID is a module output.
resource "azurerm_network_security_group" "client_access" {
  name                = "${var.name_prefix}-nsg-client-access"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  tags                = var.tags
}

resource "azurerm_subnet_network_security_group_association" "nodes" {
  subnet_id                 = azurerm_subnet.nodes.id
  network_security_group_id = azurerm_network_security_group.nodes.id
}

resource "azurerm_subnet_network_security_group_association" "pods" {
  subnet_id                 = azurerm_subnet.pods.id
  network_security_group_id = azurerm_network_security_group.pods.id
}

# ── Node subnet rules ──────────────────────────────────────────────────────

# Azure Standard Load Balancer health probes always originate from the
# AzureLoadBalancer service tag.
resource "azurerm_network_security_rule" "nodes_ingress_azure_lb" {
  name                        = "allow-azure-lb-probes"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "AzureLoadBalancer"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.nodes.name
}

# Allowlisted clients reaching CAS (:50051), BEP (:50081) or ingress (:80/:443)
# via Azure Standard Load Balancer (which preserves client source IPs).
resource "azurerm_network_security_rule" "nodes_ingress_clients" {
  for_each = local.api_allowed_cidrs_indexed

  name                        = "allow-clients-${each.key}"
  priority                    = 200 + each.key
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_ranges     = ["80", "443", "50051", "50052", "50081", "30000-32767"]
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.nodes.name
}

# Let's Encrypt answers HTTP-01 from unpublished addresses. Only the ingress
# HTTP NodePort is open to the internet. 443 and gRPC stay on api_allowed_cidrs.
resource "azurerm_network_security_rule" "nodes_ingress_acme" {
  count = local.acme_requested ? 1 : 0

  name                        = "allow-acme-http01"
  priority                    = 150
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(local.ingress_http_node_port)
  source_address_prefix       = "Internet"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.nodes.name
}

# ── Pod subnet rules ───────────────────────────────────────────────────────

resource "azurerm_network_security_rule" "pods_ingress_azure_lb" {
  name                        = "allow-azure-lb-probes"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "AzureLoadBalancer"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.pods.name
}

resource "azurerm_network_security_rule" "pods_ingress_clients" {
  for_each = local.api_allowed_cidrs_indexed

  name                        = "allow-clients-${each.key}"
  priority                    = 200 + each.key
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_ranges     = ["80", "443", "50051", "50052", "50081"]
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.pods.name
}

resource "azurerm_network_security_rule" "pods_ingress_acme" {
  count = local.acme_requested ? 1 : 0

  name                        = "allow-acme-http01"
  priority                    = 150
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(local.ingress_http_node_port)
  source_address_prefix       = "Internet"
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.pods.name
}

# Explicit auditable egress rules toward non-AKS VMs. Azure's default
# AllowVnetOutBound already permits intra-VNet and peered VNet traffic, so
# these remain the source of truth if you later add a DenyAllOutBound rule.
resource "azurerm_network_security_rule" "pods_egress_vms" {
  for_each = local.reachable_vm_egress_rules

  name                        = "allow-pods-to-vm-${each.key}"
  priority                    = 200 + each.key
  direction                   = "Outbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "${each.value.min}-${each.value.max}"
  source_address_prefix       = var.pod_subnet_cidr
  destination_address_prefix  = each.value.cidr
  description                 = "NativeLink pods to non-AKS VM (${each.value.description})"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.pods.name
}

# ── Reaching non-AKS VMs (receiving side) ──────────────────────────────────
#
# Under Azure CNI Pod Subnet, a pod keeps its own IP from pod_subnet_cidr when
# talking to a VM — there is no source NAT to the node IP — so a firewall rule
# admitting only node_subnet_cidr silently drops pod connections. Both are
# allowed here.
resource "azurerm_network_security_rule" "client_access_ingress" {
  for_each = local.client_access_ingress_rules

  name                        = "allow-nativelink-${each.value.label}-${each.key}"
  priority                    = 200 + each.key
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "${each.value.min}-${each.value.max}"
  source_address_prefix       = each.value.cidr
  destination_address_prefix  = "*"
  description                 = "NativeLink ${each.value.label} to this VM (${each.value.description})"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.client_access.name
}

# ─────────────────────────────────────────────────────────────────────────────
# Control-plane identity for custom VNet management
# ─────────────────────────────────────────────────────────────────────────────

resource "azurerm_user_assigned_identity" "aks_control_plane" {
  name                = "${var.name_prefix}-aks-cp-mi"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = var.tags
}

# AKS needs Network Contributor on the VNet to join subnets, allocate pod IPs
# from the delegated pod subnet, and attach internal/external load balancers.
resource "azurerm_role_assignment" "aks_vnet_network_contributor" {
  scope                            = azurerm_virtual_network.this.id
  role_definition_name             = "Network Contributor"
  principal_id                     = azurerm_user_assigned_identity.aks_control_plane.principal_id
  skip_service_principal_aad_check = true
}
