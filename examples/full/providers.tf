provider "azurerm" {
  subscription_id     = var.subscription_id
  storage_use_azuread = var.storage_use_azuread

  features {
    resource_group {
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
