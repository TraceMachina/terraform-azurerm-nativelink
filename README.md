# NativeLink Enterprise on Azure (AKS)

A Terraform module that runs [NativeLink](https://nativelink.com) Enterprise,
a remote build cache and remote execution service, on Azure Kubernetes Service.
It creates:

- a resource group, a VNet with node and pod subnets, and a NAT gateway
- an AKS cluster with a system node pool and a build-worker node pool, using
  Azure CNI with a dedicated pod subnet
- an Azure Blob Storage account for the cache, reached through Workload
  Identity (tier `full`)
- the NativeLink Enterprise Helm chart

## Before you start

- Terraform 1.7 or later.
- The Azure CLI, signed in to the subscription to deploy into
  (`az login && az account set --subscription "<subscription-id>"`), or the
  standard `ARM_*` service principal environment variables.
- `kubectl`, to check the deployment and reach it.
- A NativeLink Enterprise license token. Both tiers need it to pull the chart,
  and tier `full` also pulls license-gated images with it.

## Usage

Simple usage is as follows. The
[examples](https://github.com/TraceMachina/terraform-azurerm-nativelink/tree/main/examples)
folder has more.

```hcl
# The kubernetes and helm providers must point at the cluster the module
# creates, like the following. Both use the cluster's client certificate.
provider "azurerm" {
  subscription_id = "00000000-0000-0000-0000-000000000000"

  features {
    resource_group {
      # Lets destroy remove the resource group even if Azure added resources to it.
      prevent_deletion_if_contains_resources = false
    }
  }
}

provider "kubernetes" {
  host                   = module.nativelink.cluster_host
  client_certificate     = base64decode(module.nativelink.cluster_client_certificate)
  client_key             = base64decode(module.nativelink.cluster_client_key)
  cluster_ca_certificate = base64decode(module.nativelink.cluster_ca_certificate)
}

provider "helm" {
  kubernetes {
    host                   = module.nativelink.cluster_host
    client_certificate     = base64decode(module.nativelink.cluster_client_certificate)
    client_key             = base64decode(module.nativelink.cluster_client_key)
    cluster_ca_certificate = base64decode(module.nativelink.cluster_ca_certificate)
  }
}

module "nativelink" {
  source  = "TraceMachina/nativelink/azurerm"
  version = "~> 0.1"

  subscription_id          = "00000000-0000-0000-0000-000000000000"
  location                 = "eastus2"
  tier                     = "mvp"
  api_allowed_cidrs        = ["203.0.113.0/24"] # your office or VPN egress
  nativelink_license_token = var.nativelink_license_token
}

variable "nativelink_license_token" {
  sensitive = true
}
```

To read the module's outputs from the shell, as the steps below do, export the
ones you need from your configuration too:

```hcl
output "kubeconfig_command" { value = module.nativelink.kubeconfig_command }
output "cas_endpoint_command" { value = module.nativelink.cas_endpoint_command }
output "bazel_flags" { value = module.nativelink.bazel_flags }
```

Then deploy. The first apply takes about 15 minutes:

```sh
export TF_VAR_nativelink_license_token="..."
terraform init
terraform apply
```

Check that everything came up:

```sh
$(terraform output -raw kubeconfig_command)
bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

## Point a build at it

The CAS load balancer is internal by default. From a machine in the VNet, or
one routed into it, `terraform output -raw cas_endpoint_command` prints a
command that returns its address. From anywhere else, forward the port through
the Kubernetes API:

```sh
kubectl -n nativelink port-forward svc/nativelink-cas 50051:50051
```

Then run a build against it:

```sh
bazel build //... \
  --remote_executor=grpc://localhost:50051 \
  --remote_cache=grpc://localhost:50051 \
  --remote_instance_name=main
```

`terraform output bazel_flags` prints the same flags with `CAS_IP` in place of
the address. Workers run `worker_image`, `buildpack-deps:bookworm` unless you
set it, so replace it with an image that carries your toolchain.

To reach the CAS without a port-forward, set `cas_load_balancer = "public"`.
It still accepts only `api_allowed_cidrs`.

## Tiers

- **`mvp`:** the CAS and RBE scheduler, two build workers on two worker nodes,
  and the CAS on an Azure Managed Disk.
- **`full`:** adds the Web UI, self-service API, BEP processing, Redis,
  Postgres and MongoDB, the worker provisioner, and Azure Blob Storage as the
  durable CAS.

For tier `full`, set `tier = "full"`. Its `bazel_flags` also send build events
(`--bes_backend`), link results in the UI (`UI_IP`, from
`ui_endpoint_command`) and name the worker image each action runs in
(`container-image`).

The [examples](https://github.com/TraceMachina/terraform-azurerm-nativelink/tree/main/examples)
show both tiers with explicit node sizes:
[`mvp`](https://github.com/TraceMachina/terraform-azurerm-nativelink/tree/main/examples/mvp) and
[`full`](https://github.com/TraceMachina/terraform-azurerm-nativelink/tree/main/examples/full).

## Good to know

**Blob Storage defaults to keyless Workload Identity.** Tier `full` binds the
`nativelink` Kubernetes service account to a user-assigned managed identity
holding `Storage Blob Data Contributor`, through AKS's OIDC issuer, so no
storage account key is stored in the cluster. Set
`blob_auth_mode = "storage_key"` if you prefer key-based auth.

**Azure Blob Storage needs a full CA bundle.** The chart's bundled `ca-certs`
Secret holds Amazon roots only, while Azure Blob presents a DigiCert chain.
The module fetches Mozilla's CA bundle by default; in an air-gapped network,
point `ca_bundle_file` at a local copy.

**Pods use VNet addresses.** Pods get real VNet addresses from
`pod_subnet_cidr` and keep them when talking to other VMs in the VNet or
peered VNets, so the source of pod traffic is `pod_subnet_cidr`, not
`node_subnet_cidr`. Attach the module's `nativelink_client_access_nsg_id`
output, or open rules for `pod_subnet_cidr`, on target VMs.

**Air-gapped installs.** To install a chart you've already pulled, set
`chart_source` to its directory or `.tgz`; tier `mvp` then needs no license
token. The module is written against chart **1.8.6** (NativeLink **v1.9.4**);
`chart_version` selects another.

More: [`docs/CUSTOMIZING.md`](https://github.com/TraceMachina/terraform-azurerm-nativelink/blob/main/docs/CUSTOMIZING.md)
covers every input, and
[`AZURE_TERRAFORM_REFERENCE.md`](https://github.com/TraceMachina/terraform-azurerm-nativelink/blob/main/AZURE_TERRAFORM_REFERENCE.md)
the architecture, verification and troubleshooting.

## Removing it

`terraform destroy` removes everything the module created, including the
resource group, the storage account and the cache in it.

## Contributing

This repository is a read-only mirror, published from NativeLink's own source
tree on each release. Pull requests here can't be merged, since the next sync
would overwrite them. To report a problem or suggest a change, open an issue.

## License

Apache 2.0. See [LICENSE](https://github.com/TraceMachina/terraform-azurerm-nativelink/blob/main/LICENSE).
The NativeLink Enterprise chart and images are licensed separately.
