variable "subscription_id" {
  type = string
}

variable "location" {
  type    = string
  default = "eastus"
}

variable "resource_group" {
  type    = string
  default = "rg-hub-fortigate"
}

variable "vm_size" {
  type        = string
  default     = "Standard_D4s_v5"
  description = "Size per Fortinet's Azure sizing guide; must support 4 NICs and accelerated networking."
}

variable "admin_username" {
  type    = string
  default = "fgtadmin"
}

variable "admin_password" {
  type      = string
  sensitive = true
}

variable "ha_password" {
  type      = string
  sensitive = true
}

variable "admin_source_cidr" {
  type        = string
  description = "Your admin public IP range allowed to reach port4 (HTTPS/SSH)."
}

# Verify with: az vm image list --publisher fortinet --offer fortinet_fortigate-vm_v5 --all -o table
variable "image_publisher" {
  type    = string
  default = "fortinet"
}
variable "image_offer" {
  type    = string
  default = "fortinet_fortigate-vm_v5"
}
variable "image_sku" {
  type        = string
  default     = "fortinet_fg-vm_payg_2023"
  description = "PAYG or BYOL SKU name; confirm the current value before deploying."
}
variable "image_version" {
  type    = string
  default = "latest"
}

variable "published_udp_ports" {
  type        = list(number)
  default     = [500, 4500]
  description = "Ports published on the external LB (here: IPsec to the FortiGate)."
}
