locals {
  # deploy/minikube in this repository: values files and local charts.
  minikube = "${path.module}/../deploy/minikube"

  # One extra value per local chart: a hash of every file in the chart directory. The helm provider plans only chart
  # version and values, so without it a template edit under an unchanged Chart.yaml version plans "No changes"
  # (the /prometheus and /loki VirtualServices never reached mk4, 2026-11-09). The charts ignore the value.
  local_charts = [
    "binfmt", "cert-manager/issuers", "gatekeeper/constraints", "gatekeeper/library", "istio/edge", "istio/mesh", "k8s-mcp", "observability/jaeger",
    "observability/loki", "observability/otel-collector", "observability/prometheus", "postgres/access",
    "redis/access", "storage/local-path-provisioner", "ubuntu-desktop",
  ]
  chart_checksum = { for dir in local.local_charts : dir => yamlencode({
    chartChecksum = sha1(join("\n", [
      for f in sort(fileset("${local.minikube}/${dir}", "**")) : "${f} ${filesha1("${local.minikube}/${dir}/${f}")}"
    ]))
  }) }
}

variable "kubeconfig_path" {
  description = "Kubeconfig that contains the mk4 context."
  type        = string
  default     = "~/.kube/config"
}

variable "kube_context" {
  description = "Kubeconfig context of the Minikube cluster."
  type        = string
  default     = "mk4"
}

# Per cluster: this root manages mk4 (vars/mk4.tfvars, state terraform/k3s-mk4.tfstate) and the Contabo k3s cluster
# (vars/contabo-k3s.tfvars, its own state chosen at init: create-contabo-k3s.yml). The defaults are mk4's.
variable "ingressgateway_values_files" {
  description = "Values files of the Istio ingress gateway in deploy/minikube/istio/, merged in order. mk4: the Service is a Hetzner load balancer (ingressgateway.yaml); the Contabo cluster adds ingressgateway-nodeport.yaml (plain NodePorts behind HAProxy on each worker, contabo-k3s/ansible/edge.yml)."
  type        = list(string)
  default     = ["ingressgateway.yaml"]

  validation {
    condition     = length(var.ingressgateway_values_files) > 0 && var.ingressgateway_values_files[0] == "ingressgateway.yaml"
    error_message = "ingressgateway.yaml comes first; other files only override it."
  }
}

variable "metrics_server" {
  description = "Install metrics-server (metrics-server.tf). false on a cluster whose k3s runs its own metrics-server (the Contabo cluster): two would be the same objects in kube-system under one name."
  type        = bool
  default     = true
}

variable "binfmt" {
  description = "Run DaemonSet binfmt (binfmt.tf): qemu arm64 emulation registered on every node, for the lab's qemu failover layer (moks-cms D-264). A privileged pod per node; Gatekeeper exempts only its image in its namespace."
  type        = bool
  default     = false
}

variable "runners_scale_set" {
  description = "Name of the GitHub Actions runner scale set (the runs-on label). One per cluster: two clusters must not register the same name."
  type        = string
  default     = "mk4"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.runners_scale_set))
    error_message = "runners_scale_set is lowercase letters, digits and hyphens."
  }
}

variable "ubuntu_desktop" {
  description = "The Ubuntu desktop over RDP on the GUI node (ubuntu-desktop.tf, deploy/minikube/ubuntu-desktop). null = not installed. Every number is the owner's: no defaults. cpu and memory in Kubernetes units (\"2\", \"1500m\", \"4Gi\"); priority is the value of its own PriorityClass (other pods here have 0); shm_size, optional, the size of /dev/shm (counted against memory_limit); node, the Kubernetes name of the GUI node (the desktop runs there only)."
  type = object({
    cpu_request    = string
    memory_request = string
    cpu_limit      = string
    memory_limit   = string
    priority       = number
    shm_size       = optional(string)
    node           = string
  })
  default = null
  validation {
    condition = var.ubuntu_desktop == null || alltrue([
      for q in [var.ubuntu_desktop.cpu_request, var.ubuntu_desktop.cpu_limit] : can(regex("^[0-9]+(\\.[0-9]+)?m?$", q))
    ])
    error_message = "cpu_request and cpu_limit: a number of CPUs (\"2\", \"0.5\") or millicores (\"1500m\")."
  }
  validation {
    condition = var.ubuntu_desktop == null || alltrue([
      for q in compact([var.ubuntu_desktop.memory_request, var.ubuntu_desktop.memory_limit, try(var.ubuntu_desktop.shm_size, null)]) : can(regex("^[0-9]+(Ki|Mi|Gi)$", q))
    ])
    error_message = "memory_request, memory_limit and shm_size: a whole number of Ki, Mi or Gi (\"4Gi\", \"512Mi\")."
  }
  validation {
    condition     = var.ubuntu_desktop == null || can(regex("^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$", var.ubuntu_desktop.node))
    error_message = "node: the Kubernetes name of the GUI node (worker-4 on the Contabo cluster)."
  }
  validation {
    condition     = var.ubuntu_desktop == null || try(floor(var.ubuntu_desktop.priority) == var.ubuntu_desktop.priority && abs(var.ubuntu_desktop.priority) <= 1000000000, false)
    error_message = "priority: a whole number from -1000000000 to 1000000000 (higher values are reserved for system classes)."
  }
}

variable "ubuntu_desktop_rdp_allowed_cidrs" {
  description = "IPv4 addresses or networks (/16 or narrower) allowed to the desktop's RDP port directly (ubuntu-desktop.tf). create-contabo-k3s.yml passes contabo-k3s/ip-allow-list.json \"rdp\", else GitHub secret UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS (a JSON list), else the IPv4 entries of ADMIN_CIDRS (allow-list.py rdp-access). Empty: no direct RDP, kubectl port-forward only; var.ubuntu_desktop_rdp_disabled says when that is on purpose."
  type        = list(string)
  default     = []
  sensitive   = true
  nullable    = false
}

variable "ubuntu_desktop_rdp_disabled" {
  description = "The explicit off switch for direct RDP (\"rdp\": \"disabled\" in contabo-k3s/ip-allow-list.json; create-contabo-k3s.yml sets it from allow-list.py rdp-access). true: no listener on 3389, and the gateway keeps a policy that denies every client there, the same one Update IP allow-list writes when it revokes. var.ubuntu_desktop_rdp_allowed_cidrs must then be empty."
  type        = bool
  default     = false
  nullable    = false
}

variable "ubuntu_desktop_image_digest" {
  description = "Tests only. null: the digest in deploy/minikube/ubuntu-desktop/values.yaml decides whether the desktop is installed (ubuntu-desktop.tf); \"none\": as if there were no digest yet."
  type        = string
  default     = null
}

variable "helm_timeout" {
  description = "Seconds Helm waits for each release to become ready."
  type        = number
  default     = 600
}



variable "postgres_allowed_ips" {
  description = "Client addresses (CIDRs) allowed through https://jithendar.com/postgres/ and postgres.jithendar.com:443 (postgres.tf). Everything else is refused on the gateway."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for ip in var.postgres_allowed_ips : can(cidrhost(ip, 0))])
    error_message = "Each entry must be a CIDR, e.g. 203.0.113.7/32."
  }
}

variable "postgres_ui_admin_email" {
  description = "pgAdmin's login at https://jithendar.com/postgres/ (postgres.tf); its password is generated, Secret postgres-db/postgres-ui-admin."
  type        = string
  default     = "admin@jithendar.com"
}

variable "postgres_databases" {
  description = "Applications on the shared PostgreSQL cluster (postgres.tf): database and owning login role named by the key, connection Secret written into namespace (postgres-db-credentials, or secret_name), extensions the operator installs in that database. Keys are PostgreSQL identifiers."
  type = map(object({
    namespace        = string
    connection_limit = optional(number, 50)
    # The connection Secret's name in namespace. The default suits one database per namespace; a second database in a
    # namespace needs its own (moks-rag's rag beside litellm in namespace rag: postgres-rag-credentials).
    secret_name = optional(string, "postgres-db-credentials")
    # Installed by the operator (superuser): tenant roles cannot create untrusted extensions such as vector (pgvector).
    # Each must ship in the image (ghcr.io/cloudnative-pg/postgresql:18 has vector). Removing a name leaves it installed.
    extensions = optional(list(string), [])
  }))
  default = {}
  validation {
    condition     = alltrue([for name in keys(var.postgres_databases) : can(regex("^[a-z][a-z0-9_]{0,47}$", name))])
    error_message = "Database names: lower case letters, digits and _, starting with a letter, at most 48 characters."
  }
  validation {
    # Names CloudNativePG itself uses: the bootstrap owner, the superuser, replication and PgBouncer roles.
    condition     = length(setintersection(keys(var.postgres_databases), ["app", "postgres", "streaming_replica", "cnpg_pooler_pgbouncer", "template0", "template1"])) == 0
    error_message = "app, postgres, streaming_replica, cnpg_pooler_pgbouncer, template0 and template1 are reserved."
  }
  validation {
    condition     = alltrue([for db in values(var.postgres_databases) : can(regex("^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$", db.secret_name))])
    error_message = "secret_name: a Kubernetes name (lower case letters, digits and -, at most 63 characters)."
  }
  validation {
    # Two entries writing one Secret would overwrite each other's credentials on every apply.
    condition     = length(distinct([for db in values(var.postgres_databases) : "${db.namespace}/${db.secret_name}"])) == length(var.postgres_databases)
    error_message = "Two databases would write the same connection Secret in one namespace: give one of them its own secret_name."
  }
}

variable "redis_tenants" {
  description = "Applications on the shared Valkey (redis.tf): ACL user named by the key, limited to its database numbers, connection Secret redis-<key>-credentials written into namespace."
  type = map(object({
    namespace = string
    # Database numbers (0-31) this application may SELECT; the first is the uri's default. No two tenants share one.
    databases = list(number)
  }))
  default = {}
  validation {
    condition     = alltrue([for name in keys(var.redis_tenants) : can(regex("^[a-z][a-z0-9-]{0,40}$", name)) && !contains(["default", "console", "argocd"], name)])
    error_message = "Tenant names: lower case letters, digits and -, starting with a letter, at most 41 characters; \"default\" (admin), \"console\" (RedisInsight) and \"argocd\" (argocd.tf) are reserved."
  }
  validation {
    condition     = alltrue([for t in values(var.redis_tenants) : length(t.databases) > 0 && alltrue([for d in t.databases : d >= 0 && d <= 31 && floor(d) == d])])
    error_message = "Each tenant needs at least one database number, each an integer from 0 to 31 (databases 32 in deploy/minikube/redis/values.yaml)."
  }
  validation {
    condition     = length(flatten([for t in values(var.redis_tenants) : t.databases])) == length(distinct(flatten([for t in values(var.redis_tenants) : t.databases])))
    error_message = "A database number belongs to one tenant only."
  }
  validation {
    condition     = length(setintersection(flatten([for t in values(var.redis_tenants) : t.databases]), local.argocd_redis.databases)) == 0
    error_message = "Database 7 is Argo CD's (argocd.tf, local.argocd_redis)."
  }
}

variable "redis_replicas" {
  description = "Valkey pods (redis.tf): one primary, the rest replicas, at most one pod per k3s worker (required anti-affinity), each with a Sentinel. With 2, losing the primary's whole worker leaves one Sentinel, which cannot win a vote: writes fail until the worker is back or someone fails over by hand. With 3 or more, the others still make a majority and promote a replica on their own."
  type        = number
  default     = 2
  validation {
    condition     = var.redis_replicas >= 2 && floor(var.redis_replicas) == var.redis_replicas
    error_message = "redis_replicas: a whole number, at least 2 (a primary and a replica)."
  }
}

variable "redis_allowed_ips" {
  description = "Client addresses (CIDRs) allowed through https://jithendar.com/redis/ and redis.jithendar.com:443 (redis.tf). Everything else is refused on the gateway."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for ip in var.redis_allowed_ips : can(cidrhost(ip, 0))])
    error_message = "Each entry must be a CIDR, e.g. 203.0.113.7/32."
  }
}

variable "postgres_backups" {
  description = "Base backups and WAL archive of postgres-cluster to a private Cloudflare R2 bucket (postgres.tf). null = no backups. The keys are not here: scripts/postgres/backup-secret.sh puts them in Secret postgres-db/postgres-backup-r2, which must exist first."
  type = object({
    account_id = string                  # Cloudflare account ID (the R2 endpoint is https://<account_id>.r2.cloudflarestorage.com)
    bucket     = string                  # a bucket used only for these backups
    retention  = optional(string, "14d") # how far back a point-in-time restore can go
  })
  default = null
  validation {
    condition     = var.postgres_backups == null || can(regex("^[0-9a-f]{32}$", var.postgres_backups.account_id))
    error_message = "account_id is the 32-character hex Cloudflare account ID."
  }
}

variable "tempo" {
  description = "Grafana Tempo in place of Jaeger (tempo.tf, deploy/minikube/observability/tempo/README.md): every span the OpenTelemetry Collector accepts is written to a private Cloudflare R2 bucket and kept for retention; Grafana's Tempo data source reads it. null = Jaeger as before (in memory, the newest 5000 traces, lost on restart). The keys are not here: scripts/tempo/r2-secret.sh puts them in Secret observability/tempo-r2, which must exist first."
  type = object({
    account_id = string # Cloudflare account ID (the R2 endpoint is https://<account_id>.r2.cloudflarestorage.com)
    bucket     = string # a bucket used only for traces
    # How long a trace is kept, in hours/minutes/seconds (e.g. "2160h" is 90 days). Tempo has no "keep forever": its
    # retention job always runs, and 0 would delete every block. No default: the owner sets it.
    retention = string
  })
  default = null
  validation {
    condition     = var.tempo == null || can(regex("^[0-9a-f]{32}$", var.tempo.account_id))
    error_message = "account_id is the 32-character hex Cloudflare account ID."
  }
  validation {
    condition     = var.tempo == null || can(regex("^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", var.tempo.bucket))
    error_message = "bucket is an R2 bucket name: 3-63 lower-case letters, digits and hyphens, not starting or ending with a hyphen."
  }
  validation {
    # Go durations (what Tempo parses): no "d" or "w". At least one non-zero number.
    condition     = var.tempo == null || (can(regex("^([0-9]+h)?([0-9]+m)?([0-9]+s)?$", var.tempo.retention)) && can(regex("[1-9]", var.tempo.retention)))
    error_message = "retention is a duration in h, m and s greater than zero, e.g. \"720h\" (30 days)."
  }
}

variable "cloudflare_proxied" {
  description = "true once DNS records jithendar.com and www are proxied by Cloudflare (orange cloud). The edge then takes the visitor address from CF-Connecting-IP (only from Cloudflare's ranges), and the /postgres and /redis IP allowlists are replaced by Cloudflare Access (they would only ever see Cloudflare's addresses). registry., jfrog., postgres. and redis. must stay DNS-only."
  type        = bool
  default     = false
}

variable "cloudflare_access" {
  description = "Cloudflare Access in front of the admin tools on jithendar.com (istio/edge values cloudflare.access). The gateway refuses those paths without a valid Access token, so nobody can skip Access by connecting to the server's address directly. null = not enforced. Requires cloudflare_proxied."
  type = object({
    team_domain = string       # e.g. jithendar.cloudflareaccess.com (Zero Trust > Settings > Custom pages > Team domain)
    audiences   = list(string) # each Access application's Application Audience (AUD) tag
  })
  default = null
  validation {
    condition     = var.cloudflare_access == null || (can(regex("^[a-z0-9-]+\\.cloudflareaccess\\.com$", var.cloudflare_access.team_domain)) && length(var.cloudflare_access.audiences) > 0)
    error_message = "team_domain is <team>.cloudflareaccess.com and audiences lists at least one AUD tag."
  }
}

variable "k8s_mcp" {
  description = "The read-only Kubernetes MCP server for Claude and ChatGPT at https://jithendar.com/k3s-mcp (k8s-mcp.tf, docs/k8s-mcp.md), behind a Cloudflare Access application of its own with Managed OAuth. null = not installed, and the gateway refuses /k3s-mcp. Requires cloudflare_access (the team domain) and cloudflare_proxied."
  type = object({
    access_audience = string                 # the MCP Access application's Application Audience (AUD) tag
    namespaces      = optional(list(string)) # namespaces it may read; null = local.k8s_mcp_default_namespaces (k8s-mcp.tf)
  })
  default = null
  validation {
    condition     = var.k8s_mcp == null || can(regex("^[0-9a-f]{64}$", var.k8s_mcp.access_audience))
    error_message = "access_audience is the Access application's AUD tag: 64 lowercase hex digits (Zero Trust > Access > Applications > the MCP application > Overview)."
  }
  validation {
    # The control plane's namespaces hold the cluster's own credentials and node bootstrap tokens.
    condition     = var.k8s_mcp == null || length(try(setintersection(var.k8s_mcp.namespaces, ["kube-system", "kube-public", "kube-node-lease", "k8s-mcp"]), [])) == 0
    error_message = "namespaces must not include kube-system, kube-public, kube-node-lease or k8s-mcp."
  }
}

variable "grafana_public" {
  description = "Read-only Grafana for everyone (grafana.tf, docs/grafana-public.md). Anonymous visitors become Viewers of the Grafana org \"Public\": Prometheus and Loki (no traces), and the dashboards in mrjithendar/monitoring's dashboards/public/. The gateway serves /grafana only to Cloudflare, whose WAF rule asks each visitor to prove they are human, and /grafana leaves Cloudflare Access. null = Grafana needs a login, as before. Requires cloudflare_proxied. Create the org in Grafana first: provisioning into an org that does not exist stops Grafana from starting."
  type = object({
    org_id = number # the orgId Grafana returned when the org "Public" was created (never 1, the main org)
  })
  default = null
  validation {
    condition     = var.grafana_public == null || try(var.grafana_public.org_id >= 2 && floor(var.grafana_public.org_id) == var.grafana_public.org_id, false)
    error_message = "org_id is the whole-number id of the org \"Public\": 2 or more (1 is the main org, which has Loki and Jaeger)."
  }
}

variable "github_runners_config_url" {
  description = "Where the runner scale set registers (runners.tf): https://github.com/<organization> for every repository of an organization, or https://github.com/<owner>/<repository> for one repository."
  type        = string
  validation {
    condition     = can(regex("^https://github\\.com/[A-Za-z0-9-]+(/[A-Za-z0-9._-]+)?$", var.github_runners_config_url))
    error_message = "github_runners_config_url is https://github.com/<organization> or https://github.com/<owner>/<repository>."
  }
}

variable "github_runners_app_id" {
  description = "App ID (or Client ID) of the GitHub App the runner controller signs in as (runners.tf). CI: secret RUNNERS_GITHUB_APP_ID of environment mk4; locally: export TF_VAR_github_runners_app_id."
  type        = string
  default     = ""
}

variable "github_runners_app_installation_id" {
  description = "That app's installation ID on the organization. CI: secret RUNNERS_GITHUB_APP_INSTALLATION_ID of environment mk4; locally: export TF_VAR_github_runners_app_installation_id."
  type        = string
  default     = ""
}

variable "github_runners_app_private_key" {
  description = "That app's private key (PEM). CI: secret RUNNERS_GITHUB_APP_PRIVATE_KEY of environment mk4; locally: export TF_VAR_github_runners_app_private_key=\"$(cat <file>.pem)\". Never in a tfvars file."
  type        = string
  default     = ""
  sensitive   = true
}
