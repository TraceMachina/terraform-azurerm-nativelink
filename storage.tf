# ─────────────────────────────────────────────────────────────────────────────
# Azure Blob Storage as the durable CAS backend (tier = "full").
#
# NativeLink ships a first-class Azure Blob Storage backend configured via
# cas.cloudProvider = "azure" with cas.azure.{accountName,container,
# storeNumShards,storageKeySecret}.
#
# Two authentication modes are supported via var.blob_auth_mode:
#   - "workload_identity" (default, recommended): AKS OIDC issuer + a
#     User-Assigned Managed Identity holding `Storage Blob Data Contributor`
#     on the Storage Account. No static storage account key ever enters the
#     cluster, and `shared_access_key_enabled` is disabled on the account.
#   - "storage_key": projects the Storage Account access key into Kubernetes
#     Secrets (AZURE_STORAGE_KEY) for environments where Workload Identity is
#     not desired.
# ─────────────────────────────────────────────────────────────────────────────

locals {
  is_full                 = var.tier == "full"
  use_workload_identity   = local.is_full && var.blob_auth_mode == "workload_identity"
  use_storage_key         = local.is_full && var.blob_auth_mode == "storage_key"
  sanitized_storage_base  = substr(lower(replace(var.name_prefix, "/[^a-zA-Z0-9]/", "")), 0, 14)
  derived_storage_account = "${local.sanitized_storage_base}cas${try(random_string.storage_suffix[0].result, "")}"
  storage_account_name    = var.storage_account_name != "" ? var.storage_account_name : local.derived_storage_account
}

# Azure Storage Account names must be globally unique, 3-24 lowercase
# alphanumeric characters.
resource "random_string" "storage_suffix" {
  count   = local.is_full && var.storage_account_name == "" ? 1 : 0
  length  = 6
  upper   = false
  special = false
}

resource "azurerm_storage_account" "cas" {
  count = local.is_full ? 1 : 0

  name                            = local.storage_account_name
  resource_group_name             = azurerm_resource_group.this.name
  location                        = azurerm_resource_group.this.location
  account_tier                    = "Standard"
  account_replication_type        = var.storage_replication
  account_kind                    = "StorageV2"
  access_tier                     = "Hot"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = local.use_storage_key || var.storage_shared_access_key_enabled
  allow_nested_items_to_be_public = false
  tags                            = var.tags
}

resource "azurerm_storage_container" "cas" {
  count = local.is_full ? 1 : 0

  name                  = var.cas_container_name
  storage_account_id    = azurerm_storage_account.cas[0].id
  container_access_type = "private"
}

# ── Azure Workload Identity (blob_auth_mode = "workload_identity") ──────────

resource "azurerm_user_assigned_identity" "cas" {
  count = local.use_workload_identity ? 1 : 0

  name                = "${var.name_prefix}-cas-mi"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = var.tags
}

resource "azurerm_role_assignment" "cas_blob" {
  count = local.use_workload_identity ? 1 : 0

  scope                = azurerm_storage_account.cas[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.cas[0].principal_id
}

# Bind the NativeLink Kubernetes ServiceAccount to the managed identity via the
# AKS OIDC issuer. Both the CAS and workers (static or provisioned) run under
# this ServiceAccount and inherit keyless Blob access.
resource "azurerm_federated_identity_credential" "cas" {
  count = local.use_workload_identity ? 1 : 0

  name      = "${var.name_prefix}-cas-fed"
  parent_id = azurerm_user_assigned_identity.cas[0].id
  issuer    = azurerm_kubernetes_cluster.this.oidc_issuer_url
  subject   = "system:serviceaccount:${var.kubernetes_namespace}:nativelink"
  audience  = ["api://AzureADTokenExchange"]
}
