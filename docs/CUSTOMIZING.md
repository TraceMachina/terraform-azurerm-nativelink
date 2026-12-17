# Customizing the deployment

Everything the module builds is driven by one `.tfvars` file. This page walks
through the inputs in the order you are likely to set them; the authoritative
description and default of every variable lives in [`variables.tf`](../variables.tf).

Start from an example:

| Example         | What it builds                                                                                                                   |
| --------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| `examples/mvp`  | Cache and remote execution on a filesystem PVC, two static workers, public images only. The smallest deployment that proves RBE. |
| `examples/full` | The full tier: Azure Blob Storage, Redis, Postgres, MongoDB, Web UI, API, BEP ETL, and the worker provisioner.                   |

## 1. Subscription, location and access

| Input                                                | Notes                                                                                                                                                                                                                                                                                                                                              |
| ---------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `subscription_id`, `location`, `resource_group_name` | Where everything lands. Empty `resource_group_name` derives `<name_prefix>-rg`.                                                                                                                                                                                                                                                                    |
| `api_endpoint_is_public`, `api_allowed_cidrs`        | Keep `api_endpoint_is_public = true` for a laptop-driven apply and set `api_allowed_cidrs` to your office/VPN egress (`curl -4 -s https://ipinfo.io/ip`, or open https://ipinfo.io/ip). The list is required while the endpoint is public. Set `api_endpoint_is_public = false` for a private AKS cluster reachable only from inside the VNet/VPN. |
| `entra_admin_group_object_ids`, `entra_tenant_id`    | Optional Microsoft Entra ID groups granted cluster-admin access on AKS.                                                                                                                                                                                                                                                                            |
| `nativelink_license_token`                           | Pull credential for the OCI chart artifact (both tiers) and the license-gated UI/API/ETL/provisioner images (tier `"full"`). Prefer `TF_VAR_nativelink_license_token` in the environment over writing it into `.tfvars`.                                                                                                                           |
| `ca_bundle_file`                                     | Tier `"full"` only, optional. Left empty, Terraform fetches `https://curl.se/ca/cacert.pem` automatically. Point it at a local PEM file to pin the trust roots.                                                                                                                                                                                    |

## 2. Azure Blob Storage authentication (`tier = "full"`)

| Input                                                               | Notes                                                                                                                                                                                                                                                                                                                                                                                                     |
| ------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `blob_auth_mode`                                                    | `"workload_identity"` (default, recommended) uses AKS OIDC + a User-Assigned Managed Identity holding `Storage Blob Data Contributor` so no static key enters Kubernetes. `"storage_key"` injects `AZURE_STORAGE_KEY` via Kubernetes Secrets.                                                                                                                                                             |
| `storage_shared_access_key_enabled`, `storage_use_azuread`          | Under `"workload_identity"`, `storage_shared_access_key_enabled` defaults to `true` only so Terraform can create the Blob container without requiring the operator to hold `Storage Blob Data Contributor`. If your Azure Policy forbids shared keys on Storage Accounts, set `storage_shared_access_key_enabled = false` and `storage_use_azuread = true`, on the module and on your `azurerm` provider. |
| `storage_account_name`, `cas_container_name`, `storage_replication` | Leave `storage_account_name` empty to generate a globally unique lowercase alphanumeric name (`<prefix>cas<random>`). `LRS` or `ZRS` is usually right for a rebuildable build cache.                                                                                                                                                                                                                      |

## 3. Shape of the deployment

`tier` picks `"mvp"` or `"full"`. Within `"full"`, `features` toggles individual
chart capabilities without editing templates:

| Feature              | What it adds                                                                   | Depends on                     |
| -------------------- | ------------------------------------------------------------------------------ | ------------------------------ |
| `monitoring`         | OTel collector, ServiceMonitors, PodMonitor, Redis exporter, Grafana dashboard | `cluster_addons.monitoring`    |
| `dedup`              | Content-defined chunking for large blobs and the existence cache               | Blob Storage                   |
| `hints`              | Origin events and historical resource hints                                    |                                |
| `hints_sync`         | Refresh hints from the on-prem API instead of static values                    | `hints`                        |
| `bbbrowser`          | Buildbarn browser for inspecting actions and outputs                           |                                |
| `cas_hpa`            | Horizontal autoscaling for the CAS (disables the RWO CAS filesystem PVC)       | Redis + Blob Storage           |
| `worker_hpa`         | Horizontal autoscaling for static worker specs (ignored under provisioner)     | `worker_mode = "static"`       |
| `persistent_workers` | Declares Bazel remote persistent-worker platform properties on the scheduler   |                                |
| `ingress`            | gRPC ingress for CAS/BES and HTTP ingress for the UI                           | `cluster_addons.ingress_nginx` |

`worker_mode` is `"provisioner"` (scales worker pods from zero on queue demand)
or `"static"` (fixed Deployment).

## 4. Nodes and sizing

Keep both `system_pool.vm_size` and `worker_pool.vm_size` on **x86_64** VM
families (e.g. `Standard_D8s_v5`, `Standard_D8ds_v5`, `Standard_D16ds_v5`).
NativeLink's published worker images are `amd64`-only and the chart pins
`kubernetes.io/arch: amd64`, so ARM (`Dpsv5`) nodes will not schedule pods.

Declare `worker_pool.vcpus` and `worker_pool.memory_in_gbs` to match
`worker_pool.vm_size`: `main.tf` derives worker pod CPU/memory/ephemeral
requests, limits, and advertised scheduler capacity from those numbers so one
worker pod fits cleanly per worker node.

Setting `worker_pool.os_disk_type = "Ephemeral"` on `d`-series VMs (like
`Standard_D8ds_v5` or `Standard_D16ds_v5`) backs the node OS disk and worker
`emptyDir` build trees with fast local NVMe storage at zero managed-disk cost.
Ensure `os_disk_size_gb` fits within the VM's local cache/temp disk size (e.g.
200 GiB on `Standard_D8ds_v5`'s 300 GiB temp disk).

## 5. Reaching the cluster and other VMs

| Input                                                                    | Notes                                                                                                                                                                                                             |
| ------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `cas_load_balancer`                                                      | `"internal"`, `"public"` or `"none"`. The chart Service stays ClusterIP; the module adds a load balancer with only :50051 and, on the full tier, :50081. A public one takes `api_allowed_cidrs` as source ranges. |
| `ui_load_balancer`                                                       | Same choice for the Web UI. Keep `"internal"` (or `"none"` behind ingress + `oauth2`) unless fronted by an identity proxy. A public one takes `api_allowed_cidrs` as source ranges.                               |
| `ingress_load_balancer`                                                  | `"internal"` or `"public"`, independent of the CAS balancer. ACME needs `"public"`.                                                                                                                               |
| `ingress_domain`                                                         | Base domain for `cas.`, `bes.` and `ui.` hosts. Empty derives `sslip.io` names from the ingress LoadBalancer IP for evaluation.                                                                                   |
| `ingress_acme_email`, `ingress_acme_staging`                             | Installs `cert-manager` + a Let's Encrypt `ClusterIssuer`. Only the HTTP NodePort (30080) opens to the internet; 443 stays on `api_allowed_cidrs`. Needs `ingress_domain` and `ingress_load_balancer = "public"`. |
| `ingress_tls_secret_name`, `ingress_tls_cert_pem`, `ingress_tls_key_pem` | Bring your own TLS certificate (either an existing Secret or PEM values Terraform turns into a Secret).                                                                                                           |
| `reachable_vm_cidrs`, `reachable_vm_ports`, `peer_vnet_id`               | Allow NativeLink pods to reach non-AKS VMs. Attach output `nativelink_client_access_nsg_id` to the target VMs' NICs or subnet; pods originate from `pod_subnet_cidr`, not `node_subnet_cidr`.                     |
| `oauth2`                                                                 | OIDC single sign-on in front of the Web UI. For Microsoft Entra ID, set `user_claim = "oid"`.                                                                                                                     |

## 6. Escape hatches

- **`extra_values`**: Raw YAML string merged last over the module's rendered
  Helm values (`values = compact([local.rendered_values, var.extra_values])`),
  so any chart key without a dedicated variable can be set without editing the
  module.
- **`chart_source` / `chart_version`**: Defaults to
  `oci://helm.nativelink.dev/nativelink` at `1.10.2`. Point `chart_source` at a
  local directory or `.tgz` to install a chart you
  have already pulled.
