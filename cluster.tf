# ─────────────────────────────────────────────────────────────────────────────
# AKS cluster and node pools
# ─────────────────────────────────────────────────────────────────────────────

locals {
  # AKS rejects "0.0.0.0/0" inside authorized_ip_ranges; omit the block when
  # unrestricted public API access is requested.
  api_restrict_cidrs = (
    var.api_endpoint_is_public
    && length(var.api_allowed_cidrs) > 0
    && !contains(var.api_allowed_cidrs, "0.0.0.0/0")
  )

  dns_prefix = replace("${var.name_prefix}-aks", "_", "-")

  # AKS returns static admin client certificates in kube_config (when Entra ID
  # RBAC is off) or kube_admin_config (when Entra ID RBAC is on with local
  # accounts enabled). The caller configures the kubernetes and helm providers
  # from the cluster_* outputs.
  kube = length(azurerm_kubernetes_cluster.this.kube_admin_config) > 0 ? (
    azurerm_kubernetes_cluster.this.kube_admin_config[0]
  ) : azurerm_kubernetes_cluster.this.kube_config[0]
}

resource "azurerm_kubernetes_cluster" "this" {
  name                = "${var.name_prefix}-aks"
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  dns_prefix          = local.dns_prefix
  kubernetes_version  = var.kubernetes_version != "" ? var.kubernetes_version : null
  sku_tier            = var.sku_tier
  tags                = var.tags

  # OIDC issuer + Workload Identity let NativeLink CAS and worker pods obtain
  # short-lived Azure AD tokens for Blob Storage without static storage keys.
  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  private_cluster_enabled = !var.api_endpoint_is_public

  # Local accounts stay enabled so Terraform's kubernetes/helm providers can
  # bootstrap cleanly from kube_config / kube_admin_config without requiring
  # kubelogin on the operator's host. See providers.tf if your Azure Policy
  # mandates local_account_disabled = true.
  role_based_access_control_enabled = true
  local_account_disabled            = false

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.aks_control_plane.id]
  }

  dynamic "api_server_access_profile" {
    for_each = local.api_restrict_cidrs ? [1] : []
    content {
      # Nodes dial the public API from the NAT gateway. An allowlist that
      # omits that address makes azure-cns time out, the CNI never initializes,
      # and the cluster stays in Creating.
      authorized_ip_ranges = distinct(concat(
        var.api_allowed_cidrs,
        ["${azurerm_public_ip.nat.ip_address}/32"],
      ))
    }
  }

  dynamic "azure_active_directory_role_based_access_control" {
    for_each = length(var.entra_admin_group_object_ids) > 0 ? [1] : []
    content {
      tenant_id              = var.entra_tenant_id != "" ? var.entra_tenant_id : null
      azure_rbac_enabled     = var.entra_azure_rbac_enabled
      admin_group_object_ids = var.entra_admin_group_object_ids
    }
  }

  dynamic "linux_profile" {
    for_each = var.ssh_public_key != "" ? [1] : []
    content {
      admin_username = "azureuser"
      ssh_key {
        key_data = var.ssh_public_key
      }
    }
  }

  # Runs the CAS + RBE scheduler, and in tier "full" the UI, self-service API,
  # BEP ETL, Redis, Postgres and MongoDB.
  default_node_pool {
    name                        = "system"
    vm_size                     = var.system_pool.vm_size
    node_count                  = var.system_pool.size
    os_disk_size_gb             = var.system_pool.os_disk_size_gb
    os_disk_type                = var.system_pool.os_disk_type
    os_sku                      = "Ubuntu"
    max_pods                    = var.max_pods_per_node
    vnet_subnet_id              = azurerm_subnet.nodes.id
    pod_subnet_id               = azurerm_subnet.pods.id
    temporary_name_for_rotation = "systmp"
    zones                       = length(var.availability_zones) > 0 ? var.availability_zones : null

    node_labels = {
      "nativelink.com/pool" = "system"
    }

    upgrade_settings {
      max_surge = "10%"
    }
  }

  # Azure CNI with dedicated pod subnet: every pod gets a first-class VNet IP
  # from var.pod_subnet_cidr so it is routable to other VMs in the VNet/peered
  # VNets without SNAT to the node IP.
  network_profile {
    network_plugin     = "azure"
    network_data_plane = "azure"
    load_balancer_sku  = "standard"
    outbound_type      = "userAssignedNATGateway"
    service_cidr       = "10.96.0.0/16"
    dns_service_ip     = "10.96.0.10"
  }

  auto_scaler_profile {
    expander                      = "random"
    scale_down_unneeded           = "10m"
    scale_down_delay_after_add    = "10m"
    max_node_provisioning_time    = "15m"
    skip_nodes_with_system_pods   = true
    skip_nodes_with_local_storage = false
  }

  node_os_upgrade_channel = "NodeImage"

  depends_on = [
    azurerm_nat_gateway_public_ip_association.this,
    azurerm_subnet_nat_gateway_association.nodes,
    azurerm_subnet_nat_gateway_association.pods,
    azurerm_subnet_network_security_group_association.nodes,
    azurerm_subnet_network_security_group_association.pods,
    azurerm_role_assignment.aks_vnet_network_contributor,
  ]

  lifecycle {
    ignore_changes = [
      kubernetes_version,
    ]
  }
}

# Build worker node pool. Tainted or untainted? Kept untainted with an explicit
# nodeSelector label (`nativelink.com/pool = worker`) matching the oci/ module
# so static workers, provisioned workers and DaemonSets behave identically.
resource "azurerm_kubernetes_cluster_node_pool" "workers" {
  name                  = "workers"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.this.id
  vm_size               = var.worker_pool.vm_size
  os_disk_size_gb       = var.worker_pool.os_disk_size_gb
  os_disk_type          = var.worker_pool.os_disk_type
  os_sku                = "Ubuntu"
  mode                  = "User"
  max_pods              = var.max_pods_per_node
  vnet_subnet_id        = azurerm_subnet.nodes.id
  pod_subnet_id         = azurerm_subnet.pods.id
  zones                 = length(var.availability_zones) > 0 ? var.availability_zones : null

  auto_scaling_enabled = var.worker_pool.autoscaling
  node_count           = var.worker_pool.autoscaling ? null : var.worker_pool.size
  min_count            = var.worker_pool.autoscaling ? var.worker_pool.min_count : null
  max_count            = var.worker_pool.autoscaling ? var.worker_pool.max_count : null

  node_labels = {
    "nativelink.com/pool" = "worker"
  }

  upgrade_settings {
    max_surge                 = "10%"
    undrainable_node_behavior = "Schedule"
  }

  tags = var.tags

  lifecycle {
    # When autoscaling is on, the cluster autoscaler owns node_count between
    # min_count and max_count.
    ignore_changes = [node_count]
  }
}
