# NativeLink Enterprise on Azure (AKS)

A Terraform module that runs [NativeLink](https://nativelink.com) Enterprise,
a remote build cache and remote execution service, on Azure Kubernetes Service.
It creates:

- a resource group, a VNet with node and pod subnets, and a NAT gateway
- an AKS cluster with a system node pool and a build-worker node pool, using
  Azure CNI with a dedicated pod subnet
- an Azure Blob Storage account for the cache, reached through Workload
  Identity (tier `full`)
- ingress-nginx and kube-prometheus-stack with Grafana, in both tiers
  (`cluster_addons` turns them off)
- the NativeLink Enterprise Helm chart

## Before you start

- Terraform 1.7 or later.
- The Azure CLI, signed in to the subscription to deploy into
  (`az login && az account set --subscription "<subscription-id>"`), or the
  standard `ARM_*` service principal environment variables.
- `kubectl`, to check the deployment and reach it.
- A NativeLink Enterprise license token. Both tiers need it to pull the chart,
  and tier `full` also pulls license-gated images with it.
- Room for the defaults in the region: 28 vCPUs (three Standard_D4s_v5
  system nodes and two Standard_D8ds_v5 workers), counted against the regional
  total and the DSv5 and DDSv5 family limits. New subscriptions can have lower
  limits, and hitting one fails partway through the apply. Check them with:

  ```sh
  az vm list-usage --location "<location>" -o table \
    --query "[?name.value=='cores' || name.value=='standardDSv5Family' || name.value=='standardDDSv5Family']"
  ```

- The default VM sizes offered to your subscription in the region. Azure can
  hold a size back from a subscription even with quota to spare, and the apply
  then fails on the cluster. A `restriction` here means the size is held back:

  ```sh
  az vm list-skus --location "<location>" --size Standard_D --all -o table \
    --query "[?name=='Standard_D4s_v5' || name=='Standard_D8ds_v5'].{size:name, restriction:restrictions[0].reasonCode}"
  ```

  If one is, set `system_pool` and `worker_pool` with other sizes, such as
  `Standard_D4s_v6` and `Standard_D8ds_v6`. The
  [examples](https://github.com/TraceMachina/terraform-azurerm-nativelink/tree/main/examples)
  show every field.

## Usage

Simple usage is as follows. The
[examples](https://github.com/TraceMachina/terraform-azurerm-nativelink/tree/main/examples)
folder has more.

```hcl
# The kubernetes and helm providers must point at the cluster the module
# creates, like the following. Both use the cluster's client certificate.
locals {
  subscription_id = "00000000-0000-0000-0000-000000000000"
  location        = "eastus2"
}

provider "azurerm" {
  subscription_id = local.subscription_id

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

  subscription_id          = local.subscription_id
  location                 = local.location
  tier                     = "mvp"
  api_allowed_cidrs        = var.api_allowed_cidrs
  nativelink_license_token = var.nativelink_license_token
}

variable "api_allowed_cidrs" {
  description = "Public CIDRs that may reach the cluster API: your IP as a /32, or your office or VPN egress range."
  type        = list(string)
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
output "ui_endpoint_command" { value = module.nativelink.ui_endpoint_command }
output "blob_storage" { value = module.nativelink.blob_storage }
```

Then deploy. The first apply takes about 25 minutes:

```sh
export TF_VAR_nativelink_license_token="..."
# Your public IPv4 address, which https://ipinfo.io/ip also shows in a browser.
# Use your office or VPN egress range instead if you have one.
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"
terraform init
terraform apply
```

If your network leaves through more than one public address, list each of
them, or use the egress range. When the cluster API refuses the address in
use, Helm waits up to 15 minutes and then fails with `Kubernetes cluster
unreachable`; add the address and run `terraform apply` again.

Check that everything came up:

```sh
$(terraform output -raw kubeconfig_command)
bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

The first command merges the cluster into `~/.kube/config`, even with
`KUBECONFIG` set (add `--file <path>` for another file), and makes it the
current context. In tier `full`, pass the script the storage account as
well, so it checks that the cache is being written:

```sh
AZURE_STORAGE_ACCOUNT=$(terraform output -json blob_storage | jq -r .storage_account) \
  bash .terraform/modules/nativelink/scripts/verify-deployment.sh
```

If `terraform apply` or `terraform destroy` stops on a Kubernetes API error,
such as `the server is currently unable to handle the request` or `context
deadline exceeded`, run it again: it carries on from where it stopped.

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

In tier `full`, also forward `50081:50081`, which carries build events, and
add `--bes_backend=grpc://localhost:50081` and the `container-image` flag from
`bazel_flags`. The worker provisioner starts the image each action names, so
an action without one never runs. Tier `mvp` has no build-events port, and
kubectl refuses the whole port-forward if you name it.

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

To move an `mvp` install to `full`, change `tier`, then replace the Helm
release (`nativelink` is the module block's name in the Usage example):

```sh
terraform apply -replace=module.nativelink.helm_release.nativelink
```

A plain `terraform apply` fails with `PASSWORDS ERROR`: the chart's MongoDB
creates its password only on a first install, and moving to `full` adds it to a
release that already exists. The replace uninstalls the release and installs it
again, so builds stop for a few minutes, the CAS load balancer can get a new
address, and the `mvp` cache is lost. The cluster and its nodes stay.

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
The module fetches Mozilla's CA bundle at apply by default. To pin the trust
roots, point `ca_bundle_file` at a local PEM file.

**Pods use VNet addresses.** Pods get real VNet addresses from
`pod_subnet_cidr` and keep them when talking to other VMs in the VNet or
peered VNets, so the source of pod traffic is `pod_subnet_cidr`, not
`node_subnet_cidr`. Attach the module's `nativelink_client_access_nsg_id`
output, or open rules for `pod_subnet_cidr`, on target VMs.

**Installing from a local chart.** To install a chart you've already pulled, set
`chart_source` to its directory or `.tgz`; tier `mvp` then needs no license
token. The module is written against chart **1.10.2** (NativeLink **v1.10.2**);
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
