# Tier "full": everything in "mvp", plus the Web UI, self-service API, BEP ETL,
# Redis, Postgres and MongoDB, the worker provisioner, and Azure Blob Storage
# reached through Workload Identity with no storage key in the cluster.

module "nativelink" {
  source  = "TraceMachina/nativelink/azurerm"
  version = "~> 0.1"

  subscription_id   = var.subscription_id
  location          = var.location
  tier              = "full"
  name_prefix       = "nativelink"
  sku_tier          = "Standard"
  api_allowed_cidrs = var.api_allowed_cidrs

  nativelink_license_token = var.nativelink_license_token
  storage_use_azuread      = var.storage_use_azuread

  availability_zones = ["1", "2", "3"]

  # Room for Redis, Postgres, MongoDB, the UI, API, ETL, worker provisioner,
  # Prometheus and ingress-nginx.
  system_pool = {
    vm_size         = "Standard_D8s_v5" # 8 vCPU, 32 GiB
    size            = 3
    os_disk_size_gb = 150
    os_disk_type    = "Managed"
  }

  # The worker provisioner creates worker pods from queued actions, and the
  # node pool autoscaler adds nodes for them, from zero.
  worker_pool = {
    vm_size         = "Standard_D16ds_v5" # 16 vCPU, 64 GiB, NVMe temp disk
    vcpus           = 16
    memory_in_gbs   = 64
    size            = 2
    autoscaling     = true
    min_count       = 0
    max_count       = 8
    os_disk_size_gb = 400
    os_disk_type    = "Ephemeral"
  }

  worker_mode  = "provisioner"
  worker_image = "docker.io/buildpack-deps:bookworm"

  provisioner_mode = "active"
  provisioner_workers = {
    min = 0
    max = 8
  }

  blob_auth_mode      = "workload_identity"
  storage_replication = "ZRS"

  cas_load_balancer = "internal"
  # The UI has no login of its own unless OAuth2 is configured.
  ui_load_balancer = "internal"

  features = {
    monitoring         = true
    dedup              = true
    hints              = true
    hints_sync         = false
    bbbrowser          = true
    cas_hpa            = true
    worker_hpa         = false
    persistent_workers = true
    ingress            = true
  }

  # Ingress needs a domain. ACME also needs ingress_load_balancer = "public".
  # ingress_domain          = "nl.example.com"
  # ingress_acme_email      = "platform@example.com"
  # ingress_load_balancer   = "public"
}
