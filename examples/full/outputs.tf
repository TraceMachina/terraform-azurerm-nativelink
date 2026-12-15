output "resource_group_name" {
  value = module.nativelink.resource_group_name
}

output "cluster_name" {
  value = module.nativelink.cluster_name
}

output "kubeconfig_command" {
  value = module.nativelink.kubeconfig_command
}

output "bazel_flags" {
  value = module.nativelink.bazel_flags
}

output "cas_endpoint_command" {
  value = module.nativelink.cas_endpoint_command
}

output "blob_storage" {
  value = module.nativelink.blob_storage
}
