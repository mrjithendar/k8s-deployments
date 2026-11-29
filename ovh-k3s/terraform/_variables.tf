variable "nodes" {
  description = "The cluster's nodes, keyed by Kubernetes node name. Add or remove an entry to add or remove a server."
  type = map(object({
    role = string # "server" (control plane) or "agent" (worker)
    plan = string # OVHcloud VPS plan code, e.g. vps-2027-model4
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
}

variable "load_balancer" {
  description = "OVHcloud Load Balancer in front of the workers; null for none. Ordered and billed monthly."
  type = object({
    plan           = string               # iplb-lb1 (Pack 1) or iplb-lb2 (Pack 2)
    zone           = string               # three-letter location, e.g. syd, ynm, gra
    proxy_protocol = optional(bool, true) # PROXY protocol v2 to the workers, which the repository's gateway requires
  })
  default = null

  validation {
    condition     = var.load_balancer == null ? true : contains(["iplb-lb1", "iplb-lb2"], var.load_balancer.plan)
    error_message = "load_balancer.plan must be \"iplb-lb1\" or \"iplb-lb2\"."
  }
  validation {
    condition     = var.load_balancer == null ? true : can(regex("^[a-z]{3}$", var.load_balancer.zone))
    error_message = "load_balancer.zone is a three-letter lowercase location, e.g. \"syd\"."
  }
}

variable "cluster_name" {
  description = "Prefix of each VPS's display name in the OVHcloud control panel."
  type        = string
  default     = "jithendar"
}

variable "datacenter" {
  description = "OVHcloud VPS datacenter code for every node (plan configuration vps_datacenter), e.g. SYD, SGP, GRA."
  type        = string
}

variable "os" {
  description = "Operating system as the VPS catalog names it (plan configuration vps_os)."
  type        = string
  default     = "Ubuntu 24.04"
}

variable "duration" {
  description = "Billing period of each order (ISO 8601). P1M is monthly without commitment; P12M pays a year upfront and is not refunded when the node is removed."
  type        = string
  default     = "P1M"
}

variable "ssh_public_key" {
  description = "Public key installed for the image's default user. The provider accepts it only together with image_id; when either is null OVHcloud emails the login instead."
  type        = string
  default     = null
}

variable "image_id" {
  description = "Image id that goes with ssh_public_key (OVHcloud API: GET /vps/{serviceName}/images/available)."
  type        = string
  default     = null
}

variable "ssh_user" {
  description = "Login Ansible uses on every node (the image's default user)."
  type        = string
  default     = "ubuntu"
}
