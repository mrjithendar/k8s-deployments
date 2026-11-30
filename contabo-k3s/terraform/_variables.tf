variable "nodes" {
  description = "The cluster's nodes, keyed by Kubernetes node name. Add or remove an entry to add or remove a server."
  type = map(object({
    role = string # "server" (control plane) or "agent" (worker)
    plan = string # Contabo product id, e.g. V155 (Cloud VPS 8)
    # Take over a server already bought (e.g. in the control panel) instead of ordering one. It is REINSTALLED.
    instance_id = optional(string)
  }))

  validation {
    condition     = alltrue([for n in values(var.nodes) : contains(["server", "agent"], n.role)])
    error_message = "role must be \"server\" or \"agent\"."
  }
  validation {
    condition     = length([for n in values(var.nodes) : n if n.role == "server"]) == 1
    error_message = "Exactly one server: this layout has a single control-plane node (no embedded etcd quorum)."
  }
  validation {
    condition     = alltrue([for name in keys(var.nodes) : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", name))])
    error_message = "Node names must be valid Kubernetes node names (lowercase letters, digits and hyphens)."
  }
  validation {
    condition     = alltrue([for n in values(var.nodes) : can(regex("^V[0-9]+$", n.plan))])
    error_message = "plan is a Contabo product id such as \"V155\"."
  }
}

variable "region" {
  description = "Contabo region of every node."
  type        = string

  validation {
    condition     = contains(["EU", "US-central", "US-east", "US-west", "SIN", "UK", "AUS", "JPN", "IND"], var.region)
    error_message = "region must be one of EU, US-central, US-east, US-west, SIN, UK, AUS, JPN, IND."
  }
}

variable "period" {
  description = "Contract term of new servers, in months. Removing a server cancels it at the end of its term."
  type        = number

  validation {
    condition     = contains([1, 12, 24], var.period)
    error_message = "period must be 1, 12 or 24 (months)."
  }
}

variable "image_id" {
  description = "Contabo image id new servers are installed with."
  type        = string
}

variable "ssh_public_key" {
  description = "Public key new servers accept for var.ssh_user. From the environment: TF_VAR_ssh_public_key."
  type        = string

  validation {
    condition     = can(regex("^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+", var.ssh_public_key))
    error_message = "ssh_public_key must be an OpenSSH public key, e.g. the output of ssh-keygen -y -f <private key>."
  }
}

variable "ssh_user" {
  description = "Login created on new servers and used by Ansible: root, or admin (needs passwordless sudo for Ansible)."
  type        = string
  default     = "root"

  validation {
    condition     = contains(["root", "admin"], var.ssh_user)
    error_message = "ssh_user must be \"root\" or \"admin\"."
  }
}

variable "cluster_name" {
  description = "Prefix of each server's display name in the Contabo control panel."
  type        = string
  default     = "jithendar"
}
