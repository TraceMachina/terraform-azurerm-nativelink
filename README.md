# NativeLink Enterprise on Azure (AKS)

Terraform for running the NativeLink Enterprise Helm chart on Azure Kubernetes
Service (AKS): the resource group, VNet, NAT gateway and subnets, an AKS cluster
with system and worker node pools, Azure Blob Storage as the durable CAS
backend, and the Helm release itself. This directory is the module. On the
Terraform Registry it is `TraceMachina/nativelink/azure`.

| Path                                                           | What it is                                                         |
| -------------------------------------------------------------- | ------------------------------------------------------------------ |
| [`docs/CUSTOMIZING.md`](docs/CUSTOMIZING.md)                   | Every knob, what it does, and when to reach past it.               |
| [`AZURE_TERRAFORM_REFERENCE.md`](AZURE_TERRAFORM_REFERENCE.md) | Architecture, Azure/AKS gotchas, verification and troubleshooting. |
| [`scripts/verify-deployment.sh`](scripts/verify-deployment.sh) | Post-install verification targeting silent failure modes.          |

Written against enterprise Helm chart **1.8.6** (NativeLink **v1.9.4**).

The module does not configure providers. `examples/mvp` and `examples/full` are
roots that do: each sets `azurerm`, then `kubernetes` and `helm` from the
module's cluster outputs.

```sh
az login && az account set --subscription "<subscription-id>"
cd examples/mvp   # or examples/full
cp terraform.tfvars.example terraform.tfvars   # fill in the REPLACE values
export TF_VAR_nativelink_license_token="..."
terraform init
terraform plan
terraform apply
../../scripts/verify-deployment.sh
```

Two tiers, selected by `tier`:

- `"mvp"` — CAS + RBE scheduler, two build workers on two worker nodes,
  filesystem CAS on an Azure Managed Disk PVC. Every image it runs is public.
- `"full"` — adds the on-prem Web UI, self-service API, BEP ETL,
  Redis/Postgres/MongoDB, worker-provisioner, and Azure Blob Storage as the
  durable CAS backend.

`nativelink_license_token` is needed at **both** tiers when pulling from
`oci://helm.nativelink.dev/nativelink`, because the chart artifact is
license-gated even where the images aren't. Terraform authenticates the registry
pull itself, so no separate `helm registry login` is required. Set
`chart_source` to a local chart directory or `.tgz` to skip the token at the
`"mvp"` tier.

Requires the Azure CLI (`az`) authenticated against the target subscription, or
standard `ARM_*` service principal environment variables.

## Three things worth knowing before you read the code

**Blob Storage defaults to keyless Workload Identity.** Tier `"full"` sets
`cas.cloudProvider: "azure"` and binds the `nativelink` Kubernetes
ServiceAccount to a User-Assigned Managed Identity holding
`Storage Blob Data Contributor` via AKS's OIDC issuer — no storage account key
is stored in the cluster. Set `blob_auth_mode = "storage_key"` if you prefer
key-based auth.

**Azure Blob Storage requires a full CA bundle.** The chart's bundled `ca-certs`
Secret contains Amazon roots only, while Azure Blob presents a DigiCert chain.
Terraform fetches Mozilla's CA bundle automatically by default, or reads
`ca_bundle_file` for air-gapped environments.

**The cluster uses Azure CNI with a dedicated pod subnet on purpose.** Pods get
real VNet IPs from `pod_subnet_cidr` and keep them when talking to other VMs in
the VNet or peered VNets. That also means the _source_ of pod traffic is
`pod_subnet_cidr`, not `node_subnet_cidr` — attach the module's
`nativelink_client_access_nsg_id` output (or open rules for `pod_subnet_cidr`)
on target VMs.

## Contributing

This repository is a read-only mirror, published from NativeLink's own source
tree on each release. Pull requests here can't be merged, since the next sync
would overwrite them. To report a problem or suggest a change, open an issue.

## License

Apache 2.0. See [LICENSE](LICENSE). The NativeLink Enterprise chart and images
are licensed separately.
