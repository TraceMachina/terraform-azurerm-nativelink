# ─────────────────────────────────────────────────────────────────────────────
# Subscription / location
# ─────────────────────────────────────────────────────────────────────────────

variable "subscription_id" {
  description = "Azure subscription ID (UUID) that holds the resource group, VNet, AKS cluster and storage account."
  type        = string
}

variable "location" {
  description = "Azure region identifier, e.g. eastus2, westus3, westeurope."
  type        = string
}

variable "resource_group_name" {
  description = "Name of the resource group to create. Empty derives \"<name_prefix>-rg\"."
  type        = string
  default     = ""
}

# ─────────────────────────────────────────────────────────────────────────────
# Tier selection
# ─────────────────────────────────────────────────────────────────────────────

variable "tier" {
  description = <<-EOT
    Which deployment to build.

      "mvp"  — CAS + RBE scheduler on a filesystem store, one worker pool of two
               nodes. No Blob Storage, no UI, no Redis/Postgres/Mongo. Runs
               entirely on public images; a license token is still needed to
               pull the chart itself unless chart_source is a local path.

      "full" — Everything in "mvp" plus the on-prem Web UI, self-service API,
               BEP ETL, Redis/Postgres/MongoDB, and Azure Blob Storage as the
               durable CAS backend. Requires nativelink_license_token.
  EOT
  type        = string
  default     = "mvp"

  validation {
    condition     = contains(["mvp", "full"], var.tier)
    error_message = "tier must be \"mvp\" or \"full\"."
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Naming
# ─────────────────────────────────────────────────────────────────────────────

variable "name_prefix" {
  description = "Prefix applied to every created Azure resource name."
  type        = string
  default     = "nativelink"
}

variable "kubernetes_namespace" {
  description = "Namespace the NativeLink release is installed into."
  type        = string
  default     = "nativelink"
}

variable "helm_release_name" {
  description = "Helm release name. Becomes the prefix of every in-cluster object (e.g. <release>-cas)."
  type        = string
  default     = "nativelink"
}

# ─────────────────────────────────────────────────────────────────────────────
# Networking
# ─────────────────────────────────────────────────────────────────────────────

variable "vnet_cidr" {
  description = "Address space for the VNet. Must not overlap any peered VNet or on-prem network you intend to reach."
  type        = string
  default     = "10.20.0.0/16"
}

variable "node_subnet_cidr" {
  description = "AKS node subnet CIDR."
  type        = string
  default     = "10.20.1.0/24"
}

variable "pod_subnet_cidr" {
  description = <<-EOT
    Delegated pod subnet CIDR for Azure CNI Dynamic IP Allocation. Every pod
    takes a real VNet IP from this range, so size it for peak pod count rather
    than node count. /19 = 8190 usable addresses.
  EOT
  type        = string
  default     = "10.20.32.0/19"
}

variable "api_endpoint_is_public" {
  description = <<-EOT
    Expose the AKS Kubernetes API endpoint publicly. Keep true for a
    laptop-driven `terraform apply` (and restrict api_allowed_cidrs); set false
    for a private AKS cluster reachable only from inside the VNet / VPN.
  EOT
  type        = bool
  default     = true
}

variable "api_allowed_cidrs" {
  description = <<-EOT
    CIDRs allowed to reach the public AKS API server, CAS load balancer and
    ingress controller. Required when api_endpoint_is_public is true: an empty
    list would leave the API with no allowlist, because AKS rejects
    0.0.0.0/0 inside authorized_ip_ranges and this module then omits the
    block. Pass 0.0.0.0/0 only to mean "public, unrestricted".

    When the allowlist is in effect, the module also admits the NAT gateway
    public IP. Nodes connect to the public API from that address; leaving it
    out prevents the cluster from finishing creation.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = !var.api_endpoint_is_public || length(var.api_allowed_cidrs) > 0
    error_message = "Set api_allowed_cidrs when api_endpoint_is_public is true. An empty list leaves the AKS API open, because AKS rejects 0.0.0.0/0 in authorized_ip_ranges and this module then omits the allowlist. Set api_endpoint_is_public = false for a private cluster."
  }
}

# ── Reaching non-AKS VMs in the same subscription / peered VNet ─────────────

variable "reachable_vm_cidrs" {
  description = <<-EOT
    CIDRs of machines NativeLink pods must reach that are NOT part of this AKS
    cluster — existing compute VMs, an internal artifact mirror, a license
    server. Explicit outbound rules from the pod subnet are opened to each.

    If a CIDR lives in ANOTHER VNet, also set peer_vnet_id (and add the return
    peering on the remote VNet), and attach `nativelink_client_access_nsg_id`
    (an output of this module) to the target VMs' NICs or subnet so their side
    accepts traffic from pod_subnet_cidr.
  EOT
  type        = list(string)
  default     = []
}

variable "reachable_vm_ports" {
  description = "TCP destination ports opened toward reachable_vm_cidrs, and accepted by the client-access NSG. Defaults cover SSH, HTTP, HTTPS and Postgres."
  type = list(object({
    min         = number
    max         = number
    description = string
  }))
  default = [
    { min = 22, max = 22, description = "SSH" },
    { min = 80, max = 80, description = "HTTP" },
    { min = 443, max = 443, description = "HTTPS" },
    { min = 5432, max = 5432, description = "PostgreSQL" },
  ]
}

variable "peer_vnet_id" {
  description = <<-EOT
    Resource ID of an existing remote VNet to peer with this module's VNet when
    reachable_vm_cidrs live in another VNet. Azure VNet peering is
    bidirectional: the remote VNet must also peer back to output `vnet_id`.
  EOT
  type        = string
  default     = ""
}

# ─────────────────────────────────────────────────────────────────────────────
# Cluster + node pools
# ─────────────────────────────────────────────────────────────────────────────

variable "kubernetes_version" {
  description = "Kubernetes version, e.g. \"1.31\". Empty selects AKS's regional default. The chart requires >= 1.27."
  type        = string
  default     = ""
}

variable "sku_tier" {
  description = "AKS control-plane SKU tier: \"Free\" (evaluation/dev) or \"Standard\" (99.95% uptime SLA, recommended for production)."
  type        = string
  default     = "Standard"

  validation {
    condition     = contains(["Free", "Standard", "Premium"], var.sku_tier)
    error_message = "sku_tier must be Free, Standard or Premium."
  }
}

variable "availability_zones" {
  description = "Azure availability zones for node pools, e.g. [\"1\", \"2\", \"3\"]. Empty lets Azure place nodes without zone pinning (needed in regions without AZ support)."
  type        = list(string)
  default     = []
}

variable "entra_tenant_id" {
  description = "Microsoft Entra ID tenant UUID. Optional — only needed when setting entra_admin_group_object_ids in a cross-tenant setup."
  type        = string
  default     = ""
}

variable "entra_admin_group_object_ids" {
  description = "List of Microsoft Entra ID group object IDs granted cluster-admin access on AKS. Leave empty to skip Entra ID Kubernetes RBAC integration."
  type        = list(string)
  default     = []
}

variable "entra_azure_rbac_enabled" {
  description = "Use Azure RBAC for Kubernetes authorization when entra_admin_group_object_ids is set. False uses Kubernetes RBAC backed by Entra groups."
  type        = bool
  default     = false
}

variable "ssh_public_key" {
  description = "Optional SSH public key for node OS access (azureuser). Empty omits linux_profile."
  type        = string
  default     = ""
}

variable "system_pool" {
  description = <<-EOT
    System node pool running the CAS/scheduler and (tier "full") the UI, API,
    ETL, Redis, Postgres and MongoDB.

    VM size MUST be x86_64 (e.g. Standard_D4s_v5, Standard_D8s_v5). NativeLink's
    published worker images are amd64-only and the chart pins
    kubernetes.io/arch: amd64 — ARM (Dpsv5) nodes will not schedule these pods.
  EOT
  type = object({
    vm_size         = string
    size            = number
    os_disk_size_gb = number
    os_disk_type    = string
  })
  default = {
    vm_size         = "Standard_D4s_v5" # 4 vCPU, 16 GiB RAM
    size            = 3
    os_disk_size_gb = 128
    os_disk_type    = "Managed"
  }
}

variable "worker_pool" {
  description = <<-EOT
    User node pool running NativeLink build workers. Declare vcpus and
    memory_in_gbs matching vm_size so Terraform can derive pod requests, limits
    and scheduler capacity from one source of truth.

    Set os_disk_type = "Ephemeral" on VM sizes with a large enough local cache
    or temp disk (e.g. Standard_D8ds_v5 has 300 GiB NVMe temp disk) for faster,
    zero-cost build scratch disks.
  EOT
  type = object({
    vm_size         = string
    vcpus           = number
    memory_in_gbs   = number
    size            = number
    autoscaling     = bool
    min_count       = number
    max_count       = number
    os_disk_size_gb = number
    os_disk_type    = string
  })
  default = {
    vm_size         = "Standard_D8ds_v5" # 8 vCPU, 32 GiB RAM, 300 GiB NVMe temp disk
    vcpus           = 8
    memory_in_gbs   = 32
    size            = 2
    autoscaling     = false
    min_count       = 0
    max_count       = 4
    os_disk_size_gb = 200
    os_disk_type    = "Ephemeral"
  }
}

variable "max_pods_per_node" {
  description = "Maximum pods per node (allocated from pod_subnet_cidr)."
  type        = number
  default     = 30
}

# ─────────────────────────────────────────────────────────────────────────────
# Azure Blob Storage (tier "full")
# ─────────────────────────────────────────────────────────────────────────────

variable "storage_account_name" {
  description = "Globally unique Storage Account name (3-24 lowercase alphanumeric chars). Empty derives \"<name_prefix>cas<random>\"."
  type        = string
  default     = ""
}

variable "storage_replication" {
  description = "Azure Storage redundancy tier: LRS, ZRS or GRS. LRS or ZRS is typical for a rebuildable build cache."
  type        = string
  default     = "LRS"

  validation {
    condition     = contains(["LRS", "ZRS", "GRS", "RAGRS", "GZRS", "RAGZRS"], var.storage_replication)
    error_message = "storage_replication must be a valid Azure Storage replication type (LRS, ZRS, GRS, RAGRS, GZRS, RAGZRS)."
  }
}

variable "cas_container_name" {
  description = "Blob container name backing the CAS when tier = \"full\"."
  type        = string
  default     = "cas"
}

variable "blob_auth_mode" {
  description = <<-EOT
    How NativeLink CAS and workers authenticate to Azure Blob Storage in tier "full".

      "workload_identity" — (Recommended) Keyless auth via AKS OIDC issuer and
                            a User-Assigned Managed Identity holding Storage
                            Blob Data Contributor. No storage account key is
                            placed in Kubernetes.
      "storage_key"       — Projects the Storage Account primary access key into
                            Kubernetes Secrets (AZURE_STORAGE_KEY).
  EOT
  type        = string
  default     = "workload_identity"

  validation {
    condition     = contains(["workload_identity", "storage_key"], var.blob_auth_mode)
    error_message = "blob_auth_mode must be \"workload_identity\" or \"storage_key\"."
  }
}

variable "storage_shared_access_key_enabled" {
  description = <<-EOT
    Whether shared-key access is allowed on the Storage Account. Forced true
    when blob_auth_mode = "storage_key". Under "workload_identity", keeping this
    true lets Terraform create the Blob container without requiring the operator
    to hold Storage Blob Data Contributor; set both this to false and
    storage_use_azuread = true if your Azure Policy forbids shared keys.
  EOT
  type        = bool
  default     = true
}

variable "storage_use_azuread" {
  description = "Authenticate Terraform's Storage data-plane calls (container creation) via Microsoft Entra ID instead of shared keys. Required when storage_shared_access_key_enabled = false. Set the same value on the caller's azurerm provider; this module does not configure providers."
  type        = bool
  default     = false
}

variable "object_store_shards" {
  description = "Number of key prefixes the CAS spreads objects across in the Blob container, to avoid per-partition throughput limits."
  type        = number
  default     = 10
}

# ─────────────────────────────────────────────────────────────────────────────
# NativeLink chart
# ─────────────────────────────────────────────────────────────────────────────

variable "chart_version" {
  description = "Version of the NativeLink enterprise Helm chart. This module is written against 1.8.6 (NativeLink v1.9.4). Ignored when chart_source is a local path, where Chart.yaml decides."
  type        = string
  default     = "1.8.6"
}

variable "chart_source" {
  description = <<-EOT
    Where to install the chart from. Either:

      - an OCI registry ref, the default, e.g. "oci://helm.nativelink.dev/nativelink".
        The chart artifact is license-gated, so this needs
        nativelink_license_token even for tier "mvp", whose IMAGES are public.
        Terraform authenticates the pull directly; no separate
        `helm registry login` is required.

      - a local path to an unpacked chart directory or a packaged .tgz.
  EOT
  type        = string
  default     = "oci://helm.nativelink.dev/nativelink"
}

variable "extra_values" {
  description = <<-EOT
    Extra Helm values, as a YAML document, merged OVER the values this module
    renders (Helm's later-file-wins merge). Use it to set any chart key the
    module has no variable for, without editing values/*.tftpl.
  EOT
  type        = string
  default     = ""
}

variable "nativelink_license_token" {
  description = <<-EOT
    NativeLink enterprise license token. One credential, two jobs:

      - pulling the CHART from the license-gated registry (required at BOTH
        tiers whenever chart_source is an oci:// ref);
      - pulling the license-gated UI, self-service API, BEP ETL and
        worker-provisioner IMAGES in tier "full".

    Prefer passing this through TF_VAR_nativelink_license_token rather than
    writing it into a tfvars file.
  EOT
  type        = string
  default     = ""
  sensitive   = true
}

variable "ca_bundle_file" {
  description = <<-EOT
    Optional path to a full PEM CA bundle for tier "full".

    The chart's bundled ca-certs Secret carries Amazon roots ONLY, while Azure
    Blob Storage presents a DigiCert chain. When left empty, Terraform fetches
    https://curl.se/ca/cacert.pem automatically; supply a local file path for
    air-gapped environments or pinned trust roots.
  EOT
  type        = string
  default     = ""
}

variable "nativelink_image_tag" {
  description = "Overrides the NativeLink CAS/worker image tag. Empty uses the chart appVersion (v1.9.4 for chart 1.8.6)."
  type        = string
  default     = ""
}

variable "worker_image" {
  description = "Toolchain image build actions execute inside. Must be linux/amd64, carry CA certificates (for Blob Storage TLS in tier \"full\"), and match the container-image platform property clients send byte for byte."
  type        = string
  default     = "docker.io/buildpack-deps:bookworm"
}

variable "worker_replicas_per_node" {
  description = "Static mode: NativeLink worker pods per worker node. The worker Deployment gets worker_pool.size * this many replicas."
  type        = number
  default     = 1
}

variable "storage_class_name" {
  description = "Kubernetes StorageClass for CAS, Redis, Postgres, MongoDB and Prometheus PVCs. AKS ships managed-csi (Standard SSD) and managed-csi-premium (Premium SSD)."
  type        = string
  default     = "managed-csi-premium"
}

variable "cas_pvc_size_gbs" {
  description = "Size of the CAS PersistentVolumeClaim in GiB (used in tier \"mvp\", or tier \"full\" when features.cas_hpa is false)."
  type        = number
  default     = 200
}

variable "cas_local_cache_gbs" {
  description = "Budget for the CAS filesystem upper tier when features.cas_hpa disables the PVC and the tier falls back to an emptyDir on the node OS disk."
  type        = number
  default     = 20
}

# ─────────────────────────────────────────────────────────────────────────────
# Exposure & data stores
# ─────────────────────────────────────────────────────────────────────────────

variable "cas_load_balancer" {
  description = <<-EOT
    How build clients reach the CAS on :50051 (and BEP on :50081).

      "internal" — Azure Standard Internal Load Balancer with a private VNet IP.
      "public"   — Azure Standard Load Balancer with a public IP.
      "none"     — ClusterIP only; reach it via ingress or kubectl port-forward.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public", "none"], var.cas_load_balancer)
    error_message = "cas_load_balancer must be internal, public or none."
  }
}

variable "ui_load_balancer" {
  description = <<-EOT
    How the on-prem Web UI is exposed when tier = "full". Same options as
    cas_load_balancer.

    The UI carries no authentication of its own unless oauth2 is configured —
    keep this "internal" (or "none" behind ingress + OAuth2) unless you are
    putting an identity proxy in front of it.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public", "none"], var.ui_load_balancer)
    error_message = "ui_load_balancer must be internal, public or none."
  }
}

variable "ingress_load_balancer" {
  description = <<-EOT
    How the ingress-nginx Service is exposed. Independent of cas_load_balancer:
    ACME needs a public ingress and a domain, while the CAS can stay internal.

      "internal" — private VNet IP.
      "public"   — public IP. Clients are limited to api_allowed_cidrs. ACME
                   opens only the HTTP NodePort to the internet.
  EOT
  type        = string
  default     = "internal"

  validation {
    condition     = contains(["internal", "public"], var.ingress_load_balancer)
    error_message = "ingress_load_balancer must be internal or public."
  }
}

variable "redis_replicas" {
  description = "Redis replica count. Sentinel needs at least 2 for a quorum of 2."
  type        = number
  default     = 2
}

variable "redis_memory_gbs" {
  description = "Memory request per Redis replica, in GiB. Redis maxmemory is set one GiB below this and the pod limit two above."
  type        = number
  default     = 6
}

variable "tags" {
  description = "Tags applied to created Azure resources."
  type        = map(string)
  default = {
    managed_by = "terraform"
    stack      = "nativelink"
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# Cluster addons
# ─────────────────────────────────────────────────────────────────────────────

variable "cluster_addons" {
  description = <<-EOT
    Prerequisites the NativeLink chart's optional features depend on (AKS
    already includes metrics-server and the Azure Disk CSI driver):

      monitoring    -> monitoring.coreos.com CRDs + Prometheus. Required by
                       cas.serviceMonitor, workers.podMonitor and
                       redis.metrics.serviceMonitor.
      ingress_nginx -> IngressClass and controller for ingress / UI ingress.
      grafana       -> dashboards; pairs with enableGrafanaDashboard.
  EOT
  type = object({
    monitoring    = bool
    ingress_nginx = bool
    grafana       = bool
  })
  default = {
    monitoring    = true
    ingress_nginx = true
    grafana       = true
  }
}

variable "addon_versions" {
  description = "Pinned addon Helm chart versions so re-applies install tested releases."
  type = object({
    kube_prometheus_stack = string
    ingress_nginx         = string
    cert_manager          = string
  })
  default = {
    kube_prometheus_stack = "91.4.0"
    ingress_nginx         = "4.15.1"
    cert_manager          = "1.16.2"
  }
}

variable "prometheus_pvc_size_gbs" {
  description = "Prometheus TSDB volume size in GiB."
  type        = number
  default     = 50
}

# ─────────────────────────────────────────────────────────────────────────────
# NativeLink feature surface
# ─────────────────────────────────────────────────────────────────────────────

variable "features" {
  description = <<-EOT
    Optional NativeLink chart features for tier "full". Each is independently
    switchable so a deployment can be tailored or bisected without editing the
    values templates.

      monitoring         OTel collector, ServiceMonitors, PodMonitor, Redis
                         exporter, Grafana dashboard. Needs cluster_addons.monitoring.
      dedup              Content-defined chunking for large blobs + existence cache.
      hints              Origin events plus historical resource hints.
      hints_sync         Refresh hints from the on-prem API (needs hints).
      bbbrowser          Buildbarn browser for inspecting actions and outputs.
      cas_hpa            Horizontal autoscaling for the CAS. Forces the CAS
                         filesystem PVC off (RWO disks cannot back >1 replica).
      worker_hpa         Horizontal autoscaling for static worker specs (ignored
                         in provisioner mode).
      persistent_workers Declares Bazel remote persistent-worker platform
                         properties on the scheduler.
      ingress            gRPC ingress for CAS/BES and HTTP ingress for the UI.
                         Needs cluster_addons.ingress_nginx.
  EOT
  type = object({
    monitoring         = bool
    dedup              = bool
    hints              = bool
    hints_sync         = bool
    bbbrowser          = bool
    cas_hpa            = bool
    worker_hpa         = bool
    persistent_workers = bool
    ingress            = bool
  })
  default = {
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
}

variable "worker_mode" {
  description = <<-EOT
    How worker pods are created in tier "full".

      "provisioner" — the Rust worker-provisioner creates and drains pods from
                      queue demand, scaling from zero.
      "static"      — a fixed-replica worker Deployment. Fewer moving parts.
  EOT
  type        = string
  default     = "provisioner"

  validation {
    condition     = contains(["static", "provisioner"], var.worker_mode)
    error_message = "worker_mode must be \"static\" or \"provisioner\"."
  }
}

variable "provisioner_mode" {
  description = "\"active\" creates and drains worker pods; \"shadow\" logs decisions without acting."
  type        = string
  default     = "active"

  validation {
    condition     = contains(["active", "shadow"], var.provisioner_mode)
    error_message = "provisioner_mode must be \"active\" or \"shadow\"."
  }
}

variable "provisioner_workers" {
  description = "Worker count bounds for the provisioner's build pool."
  type = object({
    min = number
    max = number
  })
  default = {
    min = 0
    max = 4
  }
}

variable "worker_init_tag" {
  description = "Optional override for nativelink-worker-init tag. Empty follows the chart appVersion (v1.9.4 for chart 1.8.6)."
  type        = string
  default     = ""
}

variable "cas_replicas" {
  description = "CAS replica count in tier \"full\". Above 1 requires Redis + Blob Storage."
  type        = number
  default     = 2
}

variable "cas_max_replicas" {
  description = "Upper bound for the CAS HPA."
  type        = number
  default     = 4
}

variable "worker_max_replicas" {
  description = "Upper bound for the static worker HPA (only when worker_mode = \"static\" and features.worker_hpa = true)."
  type        = number
  default     = 4
}

variable "max_action_timeout" {
  description = "Ceiling on a single action's runtime, in seconds."
  type        = number
  default     = 3600
}

variable "ingress_tls_secret_name" {
  description = "Name of a kubernetes.io/tls Secret in the NativeLink namespace for the cas., bes. and ui. ingress hosts. Empty serves plaintext unless ingress_acme_email is set."
  type        = string
  default     = ""
}

variable "ingress_acme_email" {
  description = "Contact email for Let's Encrypt. Setting it installs cert-manager and a ClusterIssuer, and opens the ingress HTTP NodePort to the internet. Needs ingress_domain and ingress_load_balancer = \"public\"."
  type        = string
  default     = ""
}

variable "ingress_acme_staging" {
  description = "Issue from Let's Encrypt staging CA instead of production while validating DNS and firewall rules."
  type        = bool
  default     = false
}

variable "ingress_tls_cert_pem" {
  description = "PEM certificate chain for ingress_tls_secret_name (leaf first). Used with ingress_tls_key_pem when not using ACME."
  type        = string
  default     = ""
}

variable "ingress_tls_key_pem" {
  description = "PEM private key matching ingress_tls_cert_pem."
  type        = string
  default     = ""
  sensitive   = true
}

variable "ingress_domain" {
  description = "Base domain for cas., bes. and ui. ingress hosts, e.g. \"nl.example.com\". Empty derives sslip.io names from the ingress controller's LB IP."
  type        = string
  default     = ""
}

variable "oauth2" {
  description = <<-EOT
    OIDC single sign-on for the web UI (e.g. Microsoft Entra ID, Okta).
    Disabled unless issuer_url, client_id and client_secret are all set.
    For Microsoft Entra ID, set user_claim = "oid".
    cookie_secret must be 32 characters; left empty, Terraform generates one.
  EOT
  type = object({
    issuer_url        = string
    client_id         = string
    client_secret     = string
    provider          = string
    user_claim        = string
    redirect_url_base = string
    cookie_secret     = string
  })
  default = {
    issuer_url        = ""
    client_id         = ""
    client_secret     = ""
    provider          = "OIDC"
    user_claim        = ""
    redirect_url_base = ""
    cookie_secret     = ""
  }
  sensitive = true
}
