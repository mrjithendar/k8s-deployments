variable "plans" {
  description = "Contabo plans (product ids) of the k3s servers, and each one's role: every server in the account in var.region with one of these plans is a node (see ../discover-nodes.sh)."
  type        = map(string)

  validation {
    condition     = alltrue([for role in values(var.plans) : contains(["server", "agent", "lb"], role)])
    error_message = "A plan's role is \"server\" (k3s control plane), \"agent\" (k3s worker) or \"lb\" (HAProxy, not in the cluster)."
  }
  validation {
    condition     = alltrue([for plan in keys(var.plans) : can(regex("^V[0-9]+$", plan))])
    error_message = "plans are keyed by Contabo product id, such as \"V153\" (the table under \"Create a new instance\" at api.contabo.com)."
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
    # e.g. rdp.example.com: a DNS-only (not proxied) A record per GUI node (node_labels "moks.io/gui" = "true"), for
    # the Ubuntu desktop's RDP on port 3389. Cloudflare's proxy carries web traffic only, so this name must not be
    # proxied. Null: no record.
    rdp_hostname = optional(string)
  })
  default = null
}

variable "region" {
  description = "Contabo region of the nodes and of their private network: servers elsewhere are not nodes."
  type        = string

  validation {
    condition     = contains(["EU", "US-central", "US-east", "US-west", "SIN", "UK", "AUS", "JPN", "IND"], var.region)
    error_message = "region must be one of EU, US-central, US-east, US-west, SIN, UK, AUS, JPN, IND."
  }
}

variable "image_id" {
  description = "Contabo image id a server is reinstalled with when it is taken over."
  type        = string
}

variable "ssh_public_key" {
  description = "Public key a server accepts for var.ssh_user once taken over. From the environment: TF_VAR_ssh_public_key."
  type        = string

  validation {
    condition     = can(regex("^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/=]+", var.ssh_public_key))
    error_message = "ssh_public_key must be an OpenSSH public key, e.g. the output of ssh-keygen -y -f <private key>."
  }
}

variable "ssh_user" {
  description = "Login set up on a server taken over and used by Ansible: root, or admin (needs passwordless sudo for Ansible)."
  type        = string
  default     = "root"

  validation {
    condition     = contains(["root", "admin"], var.ssh_user)
    error_message = "ssh_user must be \"root\" or \"admin\"."
  }
}

variable "cluster_name" {
  description = "Prefix of each node's display name in the Contabo control panel (which holds its node name), and of Cloudflare object names."
  type        = string
  default     = "jithendar"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.cluster_name))
    error_message = "cluster_name is lowercase letters, digits and hyphens."
  }
}

variable "node_labels" {
  description = "Kubernetes labels per node name (worker-4 = { \"moks.io/gui\" = \"true\" }), given to k3s with --node-label. k3s sets them only when the node first registers: a label added for a node that is already in the cluster needs kubectl label as well."
  type        = map(map(string))
  default     = {}

  validation {
    condition = alltrue(flatten([for node, labels in var.node_labels : [for key, value in labels :
      can(regex("^([a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*/)?[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$", key))
    && can(regex("^([A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?)?$", value))]]))
    error_message = "node_labels keys and values must be valid Kubernetes label keys and values (no spaces, quotes or '=')."
  }
}

variable "service_account_issuers" {
  description = "Extra service-account issuers for the k3s server (service-account-issuers.auto.tfvars), first one signing: the URL the AWS Lab sandbox trusts (terraform/modules/lab-sandbox-aws, output oidc_issuer_url). Empty (default): k3s keeps only its own issuer. Changing it restarts the k3s server on the next cluster apply."
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([for url in var.service_account_issuers :
    can(regex("^https://[a-z0-9.-]+(/[A-Za-z0-9._~/-]*)?$", url)) && url != "https://kubernetes.default.svc.cluster.local"])
    error_message = "service_account_issuers must be https URLs (no query, spaces or commas), other than k3s's own issuer."
  }
}
