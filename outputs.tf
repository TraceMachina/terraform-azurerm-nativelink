output "resource_group_name" {
  description = "Name of the Azure resource group holding this deployment."
  value       = azurerm_resource_group.this.name
}

output "cluster_name" {
  description = "Name of the AKS cluster."
  value       = azurerm_kubernetes_cluster.this.name
}

output "kubeconfig_command" {
  description = "Merge credentials for this AKS cluster into ~/.kube/config."
  value       = "az aks get-credentials --resource-group ${azurerm_resource_group.this.name} --name ${azurerm_kubernetes_cluster.this.name} --subscription ${var.subscription_id}"
}

output "vnet_id" {
  description = "Resource ID of the VNet (needed on the remote side when setting up VNet peering)."
  value       = azurerm_virtual_network.this.id
}

output "pod_subnet_cidr" {
  description = "Pod CIDR. Under Azure CNI Pod Subnet this — not the node CIDR — is the source address of traffic from NativeLink pods, so target VM firewall rules must admit it."
  value       = var.pod_subnet_cidr
}

output "node_subnet_cidr" {
  description = "AKS node subnet CIDR."
  value       = var.node_subnet_cidr
}

output "nativelink_client_access_nsg_id" {
  description = <<-EOT
    NSG to attach to the NICs or subnet of non-AKS VMs that NativeLink pods
    need to reach. It already permits ingress from both pod_subnet_cidr and
    node_subnet_cidr on reachable_vm_ports.

    Attach it to an existing VM NIC with:
      az network nic update --ids <nic-id> --network-security-group <this-id>
  EOT
  value       = azurerm_network_security_group.client_access.id
}

output "cas_endpoint_command" {
  description = "Resolve the CAS address once the Azure Load Balancer has provisioned."
  value       = var.cas_load_balancer == "none" ? "kubectl -n ${var.kubernetes_namespace} port-forward svc/${local.cas_service_name} 50051:50051" : "kubectl -n ${var.kubernetes_namespace} get svc ${local.cas_lb_service_name} -o jsonpath='{.status.loadBalancer.ingress[0].ip}'"
}

output "bazel_flags" {
  description = "Flags pointing Bazel at this deployment. Substitute the CAS load balancer IP for CAS_IP (and UI_IP in tier \"full\"). In tier \"full\" with worker_mode = \"provisioner\" every action must name a container-image: the worker provisioner launches that image, and an action without one is never run."
  value = local.is_full ? join(" ", [
    "--remote_cache=grpc://CAS_IP:50051",
    "--remote_executor=grpc://CAS_IP:50051",
    "--remote_instance_name=main",
    "--bes_backend=grpc://CAS_IP:50081",
    "--bes_results_url=http://UI_IP/a/onprem/build",
    # Workers take their image from each action; with none, nothing runs it.
    "--remote_default_exec_properties=container-image=${var.worker_image}",
    ]) : join(" ", [
    "--remote_cache=grpc://CAS_IP:50051",
    "--remote_executor=grpc://CAS_IP:50051",
    "--remote_instance_name=main",
  ])
}

output "blob_storage" {
  description = "Azure Blob Storage backing the CAS (tier \"full\")."
  value = local.is_full ? {
    storage_account            = azurerm_storage_account.cas[0].name
    container                  = azurerm_storage_container.cas[0].name
    auth_mode                  = var.blob_auth_mode
    managed_identity_client_id = try(azurerm_user_assigned_identity.cas[0].client_id, null)
  } : null
}

output "ui_endpoint_command" {
  description = "Resolve the Web UI address (tier \"full\")."
  value       = local.is_full ? (var.ui_load_balancer == "none" ? "kubectl -n ${var.kubernetes_namespace} port-forward svc/${local.chart_fullname}-ui-onprem 8080:80" : "kubectl -n ${var.kubernetes_namespace} get svc ${local.chart_fullname}-ui-onprem -o jsonpath='{.status.loadBalancer.ingress[0].ip}'") : null
}

output "feature_summary" {
  description = "Which optional features this deployment actually enabled, after mutual exclusions were resolved."
  value = {
    tier               = var.tier
    blob_auth_mode     = local.is_full ? var.blob_auth_mode : "n/a"
    worker_mode        = local.is_full ? var.worker_mode : "static"
    provisioner_mode   = local.is_full && var.worker_mode == "provisioner" ? var.provisioner_mode : "n/a"
    monitoring         = local.is_full ? var.features.monitoring : false
    dedup              = local.is_full ? var.features.dedup : false
    hints              = local.is_full ? var.features.hints : false
    bbbrowser          = local.is_full ? var.features.bbbrowser : false
    cas_hpa            = local.is_full ? var.features.cas_hpa : false
    cas_filesystem_pvc = local.is_full ? local.cas_pvc_enabled : true
    worker_hpa         = local.is_full ? local.worker_hpa_enabled : false
    persistent_workers = local.is_full ? local.persistent_workers_enabled : false
    ingress            = local.is_full ? local.ingress_enabled : false
    oauth2             = local.is_full ? nonsensitive(local.oauth2_enabled) : false
    max_action_timeout = var.max_action_timeout
  }
}

output "cluster_host" {
  description = "AKS API host, for configuring the kubernetes and helm providers."
  value       = local.kube.host
  sensitive   = true

  precondition {
    condition = length(var.api_allowed_cidrs) > 0 || !(
      var.api_endpoint_is_public
      || var.cas_load_balancer == "public"
      || var.ui_load_balancer == "public"
      || (var.features.ingress && var.ingress_load_balancer == "public")
    )
    error_message = "Set api_allowed_cidrs to the ranges that may reach the public AKS API and any public load balancer (CAS, UI, ingress). [\"0.0.0.0/0\"] opens them to the internet; make the endpoint private and the load balancers internal to need none."
  }

  precondition {
    condition     = var.ingress_acme_email == "" || (var.features.ingress && var.ingress_domain != "" && var.ingress_load_balancer == "public")
    error_message = "ingress_acme_email needs features.ingress, an ingress_domain, and ingress_load_balancer = \"public\": Let's Encrypt has to reach the ingress on port 80."
  }
}

output "cluster_client_certificate" {
  description = "Base64 admin client certificate for the AKS API."
  value       = local.kube.client_certificate
  sensitive   = true
}

output "cluster_client_key" {
  description = "Base64 admin client key for the AKS API."
  value       = local.kube.client_key
  sensitive   = true
}

output "cluster_ca_certificate" {
  description = "Base64 cluster CA certificate, for configuring the kubernetes and helm providers."
  value       = local.kube.cluster_ca_certificate
  sensitive   = true
}

output "storage_use_azuread" {
  description = "Set this on the caller's azurerm provider. The module does not configure providers."
  value       = var.storage_use_azuread
}

output "kubernetes_namespace" {
  description = "Namespace the NativeLink release is installed into."
  value       = var.kubernetes_namespace
}
