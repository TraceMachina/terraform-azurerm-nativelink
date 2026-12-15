variable "subscription_id" {
  description = "Azure subscription ID."
  type        = string
}

variable "location" {
  description = "Azure region, e.g. eastus2."
  type        = string
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the public AKS API and any public load balancer. The module also admits the NAT gateway address."
  type        = list(string)
}

variable "nativelink_license_token" {
  description = "NativeLink Enterprise license token. Pass it through TF_VAR_nativelink_license_token."
  type        = string
  sensitive   = true
}

variable "storage_use_azuread" {
  description = "Set true, and pass the same value into the module, when Azure Policy forbids shared keys on the storage account."
  type        = bool
  default     = false
}
