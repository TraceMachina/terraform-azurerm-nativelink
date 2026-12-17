# Tier "mvp": the CAS and RBE scheduler on the system nodes and two build
# workers, one per worker node, with the CAS on an Azure Managed Disk. Every
# image this tier runs is public; the license token is still needed to pull
# the chart unless chart_source points at a local checkout.

module "nativelink" {
  source  = "TraceMachina/nativelink/azurerm"
  version = "~> 0.1"

  subscription_id   = var.subscription_id
  location          = var.location
  tier              = "mvp"
  sku_tier          = "Free"
  api_allowed_cidrs = var.api_allowed_cidrs

  nativelink_license_token = var.nativelink_license_token

  # Use x86_64 VM sizes: the published worker images are amd64 only.
  system_pool = {
    vm_size         = "Standard_D4s_v5" # 4 vCPU, 16 GiB
    size            = 1
    os_disk_size_gb = 128
    os_disk_type    = "Managed"
  }

  worker_pool = {
    vm_size         = "Standard_D8ds_v5" # 8 vCPU, 32 GiB, NVMe temp disk
    vcpus           = 8
    memory_in_gbs   = 32
    size            = 2
    autoscaling     = false
    min_count       = 0
    max_count       = 2
    os_disk_size_gb = 200
    os_disk_type    = "Ephemeral"
  }

  worker_image      = "docker.io/buildpack-deps:bookworm"
  cas_load_balancer = "internal"
}
