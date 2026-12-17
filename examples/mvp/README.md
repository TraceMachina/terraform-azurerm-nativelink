# MVP example: NativeLink on Azure Kubernetes Service

Tier `mvp`: the CAS and RBE scheduler on the system nodes and two build workers,
one per worker node, with the CAS on an Azure Managed Disk. Every image this
tier runs is public. The license token is still needed to pull the chart, unless
`chart_source` points at a local copy.

## Run it

```sh
cp terraform.tfvars.example terraform.tfvars   # set subscription_id and location
export TF_VAR_nativelink_license_token="..."
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"   # or set it in terraform.tfvars
terraform init
terraform apply
```

What you need before you start, and how to check the deployment afterwards,
are in the [module README](https://github.com/TraceMachina/terraform-azurerm-nativelink#readme).
