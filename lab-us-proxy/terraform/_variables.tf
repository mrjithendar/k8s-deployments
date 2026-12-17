variable "tenancy_ocid" {
  description = "OCI_TENANCY_OCID: the tenancy (and the compartment everything is made in)."
  type        = string
}

variable "user_ocid" {
  description = "OCI_USER_OCID: the user the API key belongs to."
  type        = string
}

variable "fingerprint" {
  description = "OCI_FINGERPRINT: the API key's fingerprint."
  type        = string
}

variable "private_key" {
  description = "OCI_PRIVATE_KEY: the API key's private key (PEM)."
  type        = string
  sensitive   = true
}

variable "region" {
  description = "OCI_REGION: the tenancy's home region (Always Free resources exist only there). The proxy's address is in that country: us-ashburn-1 gives a US visitor, ap-hyderabad-1 (the owner's, 2026-12-14) an Indian one."
  type        = string

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+-[0-9]+$", var.region))
    error_message = "OCI_REGION must be a region identifier such as ap-hyderabad-1 or us-ashburn-1."
  }
}

variable "shape" {
  description = <<-EOT
    An Always Free shape. VM.Standard.A1.Flex (Arm, owner 2026-12-14: the Always Free maximum, set by ocpus and
    memory_gbs) or VM.Standard.E2.1.Micro (AMD, 1/8 OCPU, 1 GB: the fallback when A1 has no capacity in the region).
  EOT
  type        = string
  default     = "VM.Standard.A1.Flex"

  validation {
    condition     = contains(["VM.Standard.A1.Flex", "VM.Standard.E2.1.Micro"], var.shape)
    error_message = "Only the Always Free shapes VM.Standard.A1.Flex and VM.Standard.E2.1.Micro."
  }
}

variable "ocpus" {
  description = "OCPUs for VM.Standard.A1.Flex. This tenancy's Always Free A1 limit is 2 OCPUs in all (owner, console, 2026-12-14)."
  type        = number
  default     = 2

  validation {
    condition     = var.ocpus >= 1 && var.ocpus <= 2
    error_message = "This tenancy's Always Free covers 1 to 2 A1 OCPUs."
  }
}

variable "memory_gbs" {
  description = "Memory (GB) for VM.Standard.A1.Flex. This tenancy's Always Free A1 limit is 12 GB in all (owner, console, 2026-12-14)."
  type        = number
  default     = 12

  validation {
    condition     = var.memory_gbs >= 1 && var.memory_gbs <= 12
    error_message = "This tenancy's Always Free covers 1 to 12 GB of A1 memory."
  }
}

variable "boot_volume_gbs" {
  description = "Boot volume (GB). Always Free covers 200 GB of block storage in all, boot volumes included."
  type        = number
  default     = 200

  validation {
    condition     = var.boot_volume_gbs >= 50 && var.boot_volume_gbs <= 200
    error_message = "A boot volume is 50 to 200 GB within Always Free."
  }
}

variable "proxy_user" {
  description = "The proxy's user name (the password is random, kept in the state)."
  type        = string
  default     = "lab-browser"
}

variable "ssh_public_key" {
  description = "The cluster's SSH public key (from SSH_PRIVATE_KEY), for user ubuntu. Only reachable while ssh_from_master is on."
  type        = string
  default     = ""
}

variable "ssh_from_master" {
  description = "Open port 22 to the cluster's control-plane node only. The workflow's diagnose action turns it on for its run and off again at the end."
  type        = bool
  default     = false
}

variable "extra_client_ips" {
  description = "Public IPv4 addresses outside the cluster's nodes that may use the proxy: the linux-lab desktop (the workflow resolves LINUX_LAB_HOST), whose GNOME session sends its websites through it."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for ip in var.extra_client_ips : can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}$", ip))])
    error_message = "extra_client_ips must be single IPv4 addresses (no ranges)."
  }
}
