variable "instances" {
  description = "The OCI k3s workers, by node name. Always Free gives a tenancy 2 OCPUs and 12 GB of VM.Standard.A1.Flex in total (one instance or two), and 200 GB of boot and block volumes in the home region."
  type = map(object({
    ocpus          = number
    memory_gb      = number
    boot_volume_gb = number
    # Host number in var.wireguard_cidr: the node's address in the WireGuard link to the Contabo nodes, and its k3s
    # node address. Never reuse one for another node.
    wireguard_host = number
    # 1, 2 or 3: which availability domain of the region. Arm capacity runs out per domain ("Out of host capacity"):
    # try another one.
    availability_domain = optional(number, 1)
    # A block volume of its own for the node's local-path volumes (PostgreSQL's data), mounted at
    # /var/local-path-provisioner: it outlives a rebuilt instance. 0: none, the volumes go on the boot volume.
    data_volume_gb = optional(number, 0)
    labels         = optional(map(string), {})
    # k3s --node-taint values, e.g. "workload=oci:NoSchedule". None: any pod with an arm64 image may land here.
    taints = optional(list(string), [])
  }))

  validation {
    condition     = length(var.instances) >= 1 && length(var.instances) <= 2
    error_message = "Always Free covers one or two A1 instances."
  }
  validation {
    condition     = alltrue([for name in keys(var.instances) : can(regex("^oci-[0-9]+$", name))])
    error_message = "Node names are oci-N (the Contabo nodes are master-N and worker-N)."
  }
  # Always Free A1 limits since June 2026 (docs.oracle.com, Always Free Resources): 2 OCPUs and 12 GB in total.
  validation {
    condition     = sum([for i in values(var.instances) : i.ocpus]) <= 2
    error_message = "More than 2 OCPUs in total is no longer Always Free: it would be billed."
  }
  validation {
    condition     = sum([for i in values(var.instances) : i.memory_gb]) <= 12
    error_message = "More than 12 GB of memory in total is no longer Always Free: it would be billed."
  }
  validation {
    condition     = sum([for i in values(var.instances) : i.boot_volume_gb + i.data_volume_gb]) <= 200
    error_message = "More than 200 GB of boot and block volumes in total is no longer Always Free."
  }
  validation {
    condition     = alltrue([for i in values(var.instances) : i.boot_volume_gb >= 50 && i.ocpus >= 1 && i.memory_gb >= 1])
    error_message = "Each instance needs at least 1 OCPU, 1 GB of memory and a 50 GB boot volume."
  }
  validation {
    condition     = alltrue([for i in values(var.instances) : i.data_volume_gb == 0 || i.data_volume_gb >= 50])
    error_message = "A data volume is at least 50 GB (OCI's smallest block volume), or 0 for none."
  }
  validation {
    condition     = alltrue([for i in values(var.instances) : contains([1, 2, 3], i.availability_domain)])
    error_message = "availability_domain is 1, 2 or 3."
  }
  validation {
    condition     = length(distinct([for i in values(var.instances) : i.wireguard_host])) == length(var.instances)
    error_message = "Every instance needs its own wireguard_host."
  }
}

variable "region" {
  description = "The tenancy's home region, e.g. ap-hyderabad-1: Always Free instances exist there only. Console: Profile → Tenancy → Home region."
  type        = string

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+-[0-9]+$", var.region))
    error_message = "Set region in oci.auto.tfvars to the tenancy's home region, such as ap-hyderabad-1."
  }
}

variable "tenancy_ocid" {
  description = "OCID of the tenancy (Console: Profile → Tenancy). From the environment: TF_VAR_tenancy_ocid."
  type        = string

  validation {
    condition     = startswith(var.tenancy_ocid, "ocid1.tenancy.")
    error_message = "tenancy_ocid starts with ocid1.tenancy."
  }
}

variable "compartment_ocid" {
  description = "Compartment of the network and instances. Null: the tenancy's root compartment."
  type        = string
  default     = null
}

variable "user_ocid" {
  description = "API user's OCID. Null: from the ~/.oci/config profile. From the environment: TF_VAR_user_ocid."
  type        = string
  default     = null
}

variable "fingerprint" {
  description = "Fingerprint of the API key. Null: from the ~/.oci/config profile. From the environment: TF_VAR_fingerprint."
  type        = string
  default     = null
}

variable "private_key" {
  description = "PEM of the API key. Null: from the ~/.oci/config profile. From the environment: TF_VAR_private_key."
  type        = string
  default     = null
  sensitive   = true
}

variable "oci_profile" {
  description = "Profile of ~/.oci/config to read the credentials from."
  type        = string
  default     = "DEFAULT"
}

variable "ssh_public_key" {
  description = "Public key the instances accept for user ubuntu, the half of the key Ansible logs in with (the Contabo nodes' key). From the environment: TF_VAR_ssh_public_key."
  type        = string

  validation {
    condition     = can(regex("^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+", var.ssh_public_key))
    error_message = "ssh_public_key must be an OpenSSH public key, e.g. the output of ssh-keygen -y -f <private key>."
  }
}

variable "ssh_cidrs" {
  description = "Who may reach SSH on the instances (keys only)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "wireguard_cidrs" {
  description = "Who may reach the WireGuard port. WireGuard answers nothing to packets that are not signed by a peer's key."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "wireguard_cidr" {
  description = "Addresses of the OCI nodes on the WireGuard link (not the Contabo nodes, which keep their private addresses). Must not overlap the VCN, the Contabo private network or k3s's 10.42.0.0/16 and 10.43.0.0/16."
  type        = string
  default     = "10.200.0.0/24"
}

variable "wireguard_port" {
  description = "UDP port of the WireGuard link on every node (not 51820, which flannel's own WireGuard backend uses)."
  type        = number
  default     = 51871
}

variable "vcn_cidr" {
  description = "The VCN's range."
  type        = string
  default     = "10.210.0.0/16"
}

variable "subnet_cidr" {
  description = "The instances' public subnet, inside var.vcn_cidr."
  type        = string
  default     = "10.210.1.0/24"
}

variable "image_id" {
  description = "Image OCID for new instances. Null: the newest Canonical Ubuntu 24.04 aarch64 image. A changed image never replaces an existing instance."
  type        = string
  default     = null
}

variable "cluster_name" {
  description = "Prefix of the OCI resources' display names."
  type        = string
  default     = "jithendar"
}
