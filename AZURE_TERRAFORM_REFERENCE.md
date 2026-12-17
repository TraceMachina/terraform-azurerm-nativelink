# NativeLink 1.10.2 on Azure Kubernetes Service — Terraform Reference

Provisioning reference for the NativeLink on-prem stack (enterprise Helm chart
`1.10.2`, appVersion `v1.10.2`) on Azure Kubernetes Service (AKS), built for
customers deploying into their own Azure subscription.

This module builds in two tiers off one variable:

| Tier                    | `tier`   | What you get                                                                                                                                                                                             |
| ----------------------- | -------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1 — minimum viable pool | `"mvp"`  | CAS + RBE scheduler, two build workers on two worker nodes, filesystem CAS on an Azure Managed Disk PVC. Every image it runs is public.                                                                  |
| 2 — scaled              | `"full"` | Tier 1 plus the on-prem Web UI, self-service API, BEP ETL, Redis / Postgres / MongoDB, worker-provisioner, and **Azure Blob Storage** (keyless Workload Identity by default) as the durable CAS backend. |

```sh
cd examples/mvp
az login && az account set --subscription "<subscription-id>"
cp terraform.tfvars.example terraform.tfvars   # fill in subscription_id, location, CIDRs
export TF_VAR_nativelink_license_token="..."
terraform init
terraform apply
```

`examples/full` is the same shape with tier `"full"`.

---

## Architecture

1. **Networking (`network.tf`)**
   - Resource group, VNet (`10.20.0.0/16` default), Standard NAT Gateway for
     deterministic outbound SNAT (avoids Standard Load Balancer SNAT port
     exhaustion during parallel image pulls and large builds).
   - Two subnets using **Azure CNI Dynamic IP Allocation (Pod Subnet)**:
     - `nodes` (`10.20.1.0/24`) for AKS node VMs.
     - `pods` (`10.20.32.0/19`, delegated to `Microsoft.ContainerService/managedClusters`)
       for pods. Every pod gets a real VNet IP and keeps it when talking to
       non-AKS VMs in the VNet or peered VNets.
   - Separate NSGs for `nodes`, `pods`, and a reusable `client_access` NSG
     (output as `nativelink_client_access_nsg_id`) to attach to non-AKS VMs that
     NativeLink pods must reach.
   - Optional VNet peering (`peer_vnet_id`).

2. **AKS cluster (`cluster.tf`)**
   - `oidc_issuer_enabled = true` and `workload_identity_enabled = true`.
   - User-assigned control-plane identity with `Network Contributor` on the VNet
     so AKS can manage subnets, pod IPs and Azure Load Balancers.
   - `system` default node pool (`nativelink.com/pool=system`) and `workers`
     user node pool (`nativelink.com/pool=worker`, optional cluster autoscaler
     and NVMe ephemeral OS disks).
   - Optional Microsoft Entra ID Kubernetes RBAC (`entra_admin_group_object_ids`)
     and private cluster mode (`api_endpoint_is_public = false`).

3. **Azure Blob Storage (`storage.tf`, `tier = "full"`)**
   - Standard `StorageV2` account + private `cas` container with TLS 1.2 minimum
     and public blob access disabled.
   - Default **`blob_auth_mode = "workload_identity"`**: User-Assigned Managed
     Identity granted `Storage Blob Data Contributor` on the storage account,
     with an OIDC federated credential for
     `system:serviceaccount:<namespace>:nativelink`.
   - Optional **`blob_auth_mode = "storage_key"`**: injects `AZURE_STORAGE_KEY`
     into CAS and workers via Kubernetes Secrets.

4. **Addons (`addons.tf`)**
   - `kube-prometheus-stack` (provides `ServiceMonitor` / `PodMonitor` CRDs and
     optional Grafana).
   - `ingress-nginx` behind an Azure Standard Load Balancer (L4 TCP pass-through
     with `externalTrafficPolicy: Local` so gRPC/HTTP2 and client IPs survive).
   - Optional `cert-manager` + local `charts/acme-issuer` when
     `ingress_acme_email` is set.
   - **Not needed on AKS**: `metrics-server` and the Azure Disk CSI driver
     (`managed-csi` / `managed-csi-premium`) ship with AKS out of the box.

5. **NativeLink release (`main.tf` + `values/*.yaml.tftpl`)**
   - Renders `values/tier-mvp.yaml.tftpl` or `values/tier-full.yaml.tftpl`
     against chart `1.10.2` (`v1.10.2`).
   - Derives worker pod CPU/memory/ephemeral requests, limits and scheduler
     capacity from `worker_pool` so one worker pod fits per worker node and
     satisfies the chart's `checks.yaml` invariants.

---

## Azure / AKS gotchas worth knowing

1. **CA bundle is mandatory for Azure Blob Storage (`UnknownIssuer`).**
   The chart's bundled `ca-certs` Secret carries Amazon roots only, whereas
   Azure Blob Storage presents a DigiCert chain. Without a full root bundle,
   CAS looks healthy until the first blob reaches Blob Storage, then fails the
   TLS handshake. `main.tf` fetches `https://curl.se/ca/cacert.pem`
   automatically when `ca_bundle_file` is empty; set `ca_bundle_file` to a local
   PEM file to pin the trust roots.

2. **Workload Identity needs BOTH the ServiceAccount annotation AND pod label.**
   AKS's Workload Identity webhook only injects `AZURE_CLIENT_ID`,
   `AZURE_TENANT_ID` and `AZURE_FEDERATED_TOKEN_FILE` into pods that carry
   `azure.workload.identity/use: "true"`. `tier-full.yaml.tftpl` sets that
   label on the CAS, static workers, AND `workerProvisioner.podTemplates.build`,
   while clearing `webOnPrem.selfServiceApi.fleet.serviceAccountAnnotations` so
   the API's dedicated ServiceAccount does not inherit an unbound identity.

3. **Storage Account `shared_access_key_enabled = false` vs Terraform container creation.**
   Under `blob_auth_mode = "workload_identity"`, NativeLink never reads a
   storage key. However, the `azurerm` provider uses key-based auth to create
   `azurerm_storage_container` by default. If your organisation's Azure Policy
   forbids shared keys on Storage Accounts, set both:

   ```hcl
   storage_shared_access_key_enabled = false
   storage_use_azuread               = true
   ```

   Also set `storage_use_azuread = true` on your `azurerm` provider; the module
   does not configure providers. Ensure the principal running
   `terraform apply` holds `Storage Blob Data Contributor` on the resource group
   or subscription.

4. **AKS `local_account_disabled = true` Azure Policy.**
   The module keeps AKS local accounts enabled. The `kubernetes` and `helm`
   providers authenticate with the cluster's admin client certificate from the
   `cluster_*` outputs, so operators do not need `kubelogin`. The module does
   not support an Azure Policy that requires `local_account_disabled = true`.

5. **PostgreSQL password drift across Bitnami upgrades.**
   Inlining `postgresql.auth.password` in Helm values can cause passwords to
   drift from the initialized database on later upgrades. `main.tf`
   creates a Terraform-owned Secret (`<name_prefix>-postgres`) and wires it via
   `postgresql.auth.existingSecret` so every consumer (Postgres, self-service
   API, BEP ETL, worker-provisioner) reads one immutable source of truth.

6. **x86_64 VM sizes only, and Ephemeral OS disk sizing.**
   NativeLink's published worker images are `amd64`-only — avoid ARM (`Dpsv5`)
   node pools. When using `os_disk_type = "Ephemeral"`, pick a VM family with a
   local temp/cache disk larger than `os_disk_size_gb` (for example,
   `Standard_D8ds_v5` has a 300 GiB NVMe temp disk, which fits a 200 GiB
   ephemeral OS disk comfortably).

7. **Pod subnet CIDR vs node subnet CIDR for non-AKS VMs.**
   With Azure CNI Pod Subnet, pods originate traffic from `pod_subnet_cidr`
   without SNAT to the node IP. Any firewall or NSG on a non-AKS VM must admit
   `pod_subnet_cidr` (attach `nativelink_client_access_nsg_id`).

8. **Worker images under `imageFromDemand` must include CA certificates.**
   Provisioned workers connect directly to Azure Blob Storage over TLS. Minimal
   images without system CA roots (e.g. bare `-slim` or distroless images) exit
   immediately with a TLS verifier panic; use an image with `ca-certificates`
   installed (such as `docker.io/buildpack-deps:bookworm`).

---

## Verification

After `terraform apply`:

```sh
$(terraform output -raw kubeconfig_command)
AZURE_STORAGE_ACCOUNT="$(terraform output -json blob_storage | jq -r '.storage_account // empty')" \
  bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

`scripts/verify-deployment.sh` checks pod health/restarts, CAS LoadBalancer and
gRPC reachability, Azure Blob writes, `"provider": "azure"` in `cas.json`,
Workload Identity ServiceAccount + pod label wiring, CAS logs for TLS/auth
errors, provisioner/worker health, web stack deployments, ServiceMonitors and
HPA metrics.
