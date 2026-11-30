variable "nodes" {
  description = "The servers, keyed by name (the Kubernetes node name for k3s nodes). Add or remove an entry to add or remove a server."
  type = map(object({
    # "server" (k3s control plane), "agent" (k3s worker) or "lb" (the HAProxy load balancer, not in the cluster).
    role = string
    # Contabo product id to order, e.g. V155 (Cloud VPS 8, 300 GB SSD). Not used with instance_id.
    plan = optional(string)
    # Take over a server bought in the Contabo control panel instead of ordering one. It is REINSTALLED.
    instance_id = optional(string)
  }))

  validation {
    condition     = alltrue([for n in values(var.nodes) : contains(["server", "agent", "lb"], n.role)])
    error_message = "role must be \"server\", \"agent\" or \"lb\"."
  }
  validation {
    condition     = length([for n in values(var.nodes) : n if n.role == "server"]) == 1
    error_message = "Exactly one server: this layout has a single control-plane node (no embedded etcd quorum)."
  }
  validation {
    condition     = length([for n in values(var.nodes) : n if n.role == "lb"]) <= 1
    error_message = "At most one node with role \"lb\"."
  }
  validation {
    condition     = alltrue([for name in keys(var.nodes) : can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", name))])
    error_message = "Node names must be valid Kubernetes node names (lowercase letters, digits and hyphens)."
  }
  validation {
    condition     = alltrue([for n in values(var.nodes) : n.instance_id != null || n.plan != null])
    error_message = "Each node needs plan (to order a server) or instance_id (to take one over)."
  }
  validation {
    condition     = alltrue([for n in values(var.nodes) : n.plan == null ? true : can(regex("^V[0-9]+$", n.plan))])
    error_message = "plan is a Contabo product id such as \"V155\"."
  }
  validation {
    condition     = alltrue([for n in values(var.nodes) : n.instance_id == null ? true : !startswith(n.instance_id, "vmi")])
    error_message = "instance_id is still a server name (vmiNNNNNNN). The Create Contabo k3s workflow and reconcile.sh replace names with instance ids before Terraform runs; run Terraform through one of them, or look the ids up with contabo-k3s/instance-ids.sh <name>..."
  }
  validation {
    condition = alltrue([for n in values(var.nodes) :
    n.instance_id == null ? true : can(regex("^[0-9]+$", n.instance_id))])
    error_message = "instance_id is the number of a server bought in the Contabo control panel (its instance id, e.g. \"201234567\"). Remove instance_id to order the server through the API instead."
  }
}

variable "load_balancer" {
  description = "What spreads web traffic over the workers: \"dns\" (Cloudflare round-robin DNS, free, needs var.cloudflare), \"haproxy\" (the node with role lb), \"cloudflare\" (Cloudflare Load Balancing, needs var.cloudflare) or \"none\"."
  type        = string
  default     = "none"

  validation {
    condition     = contains(["dns", "haproxy", "cloudflare", "none"], var.load_balancer)
    error_message = "load_balancer must be \"dns\", \"haproxy\", \"cloudflare\" or \"none\"."
  }
  validation {
    condition     = var.load_balancer != "dns" || var.cloudflare != null
    error_message = "load_balancer = \"dns\" needs var.cloudflare (zone and hostname)."
  }
  validation {
    condition     = var.load_balancer != "haproxy" || length([for n in values(var.nodes) : n if n.role == "lb"]) == 1
    error_message = "load_balancer = \"haproxy\" needs a node with role \"lb\" in nodes."
  }
  validation {
    condition     = var.load_balancer != "cloudflare" || var.cloudflare != null
    error_message = "load_balancer = \"cloudflare\" needs var.cloudflare (account, zone and hostname)."
  }
}

variable "private_network" {
  description = "Put the k3s nodes in a Contabo private network that Terraform manages, and run the cluster's traffic over it. Every k3s node must be in the network's data center."
  type        = bool
  default     = false
}

variable "cloudflare" {
  description = "Cloudflare zone that publishes the web apps; null leaves DNS alone. When set, hostname points at the active load balancer: a proxied record per worker (dns), one for HAProxy, or a Cloudflare load balancer over the workers. Needs CLOUDFLARE_API_TOKEN."
  type = object({
    account_id = string # Cloudflare account id (Load Balancing monitors and pools live in the account)
    zone_id    = string # zone of the hostname
    hostname   = string # e.g. apps.example.com; Terraform owns its record or load balancer
  })
  default = null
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
  description = "Contract term of servers ordered through the API, in months. Removing a server cancels it at the end of its term."
  type        = number

  validation {
    condition     = contains([1, 12, 24], var.period)
    error_message = "period must be 1, 12 or 24 (months)."
  }
}

variable "image_id" {
  description = "Contabo image id servers are installed with (new ones, and ones taken over)."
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
  description = "Prefix of each server's display name in the Contabo control panel, and of Cloudflare object names."
  type        = string
  default     = "jithendar"
}
