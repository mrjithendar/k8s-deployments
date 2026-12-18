# The same stack on the Contabo k3s cluster (contabo-k3s/), applied by .github/workflows/create-contabo-k3s.yml after
# the cluster (or alone: scope "infrastructure only") with its own state, terraform/contabo-k3s-infrastructure.tfstate
# (init -backend-config=key=...). mk4 keeps vars/mk4.tfvars and its own state. The workflow also sets:
#   kubeconfig_path                          a kubeconfig whose context contabo-k3s reaches the API through SSH
#   postgres_allowed_ips, redis_allowed_ips  from the ADMIN_CIDRS secret (the addresses allowed to the Kubernetes API)
#   github_runners_app_*                     from the RUNNERS_GITHUB_APP_* secrets of environment contabo-k3s
kube_context = "contabo-k3s"

# Contabo has no load balancer: NodePorts, with HAProxy on each worker in front (contabo-k3s/ansible/edge.yml).
ingressgateway_values_files = ["ingressgateway.yaml", "ingressgateway-nodeport.yaml"]

# qemu arm64 emulation on every node (all amd64): the lab's failover layer `qemu` (owner 2026-12-14, KAN-110).
binfmt = true

# k3s's own metrics-server runs here (contabo-k3s/terraform/inventory.tf does not disable it): no second one.
metrics_server = false

# Its own runner scale set (runs-on: contabo-k3s): mk4's is "mk4", and two clusters cannot register the same name.
runners_scale_set         = "contabo-k3s"
github_runners_config_url = "https://github.com/mrjithendar"

# jithendar.com and www are proxied by Cloudflare, which also sends visitors to these workers (round-robin DNS).
cloudflare_proxied = true

# Read-only Grafana for everyone, as on mk4 (docs/grafana-public.md). The workflow creates the org "Public" first
# (step "Grafana org Public", scripts/grafana/public-org.sh) and stops if Grafana gives it another id than this one. On
# a new Grafana the first org made after the main one is 2. The human check is Cloudflare's WAF rule for
# jithendar.com/grafana, which serves both clusters.
grafana_public = {
  org_id = 2
}

# Set by the workflow, not here: on once all of a feature's values are in environment contabo-k3s (bucket names,
# retention and Access ids are the owner's; the R2 keys are secrets). contabo-k3s/infrastructure-features.sh checks
# the keys against the bucket, writes the Secret and sets TF_VAR_<name>; a value set here would override it.
#   tempo              TEMPO_R2_BUCKET, TEMPO_RETENTION, secrets TEMPO_R2_ACCESS_KEY_ID, TEMPO_R2_SECRET_ACCESS_KEY.
#                      A bucket of its own; until then traces stay in Jaeger.
#   postgres_backups   POSTGRES_BACKUP_R2_BUCKET, POSTGRES_BACKUP_RETENTION (optional, else 14d), secrets
#                      POSTGRES_BACKUP_R2_ACCESS_KEY_ID, POSTGRES_BACKUP_R2_SECRET_ACCESS_KEY. Not mk4's bucket,
#                      nor Tempo's: sharing one overwrites the other's backups and WAL archive.
#   cloudflare_access  CLOUDFLARE_ACCESS_TEAM_DOMAIN, CLOUDFLARE_ACCESS_AUDIENCES, once the Zero Trust application
#                      exists (docs/cloudflare-access-and-db-backups.md).

# mk4's databases and Valkey tenants (vars/mk4.tfvars says what each is for), without RoboShop's (shipping, roboshop):
# RoboShop does not move to this cluster. They start empty here.
postgres_databases = {
  jithendar = { namespace = "jithendar" }
  moks      = { namespace = "moks-sre", extensions = ["vector"] }
  litellm   = { namespace = "rag" }
  # moks-rag's ML data (its README "ML data"): query log, feedback, model versions, eval runs. Its own Secret name:
  # namespace rag already has litellm's postgres-db-credentials.
  rag = { namespace = "rag", secret_name = "postgres-rag-credentials" }
}

redis_tenants = {
  practice = { namespace = "jithendar", databases = [1] }
  litellm  = { namespace = "rag", databases = [8] }
}

# One Valkey pod per worker (three here, two on mk4): losing a whole worker leaves two of three Sentinels, a majority,
# so a replica takes over on its own. mk4 keeps the default 2, where that needs a hand-run `sentinel failover`.
redis_replicas = 3

# The Ubuntu desktop over RDP on worker-4 (ubuntu-desktop.tf, docs/contabo-worker-4-desktop.md). The owner's numbers
# (Dec 17): idles near its requests, bursts to its limits. Priority 0 like every other pod here, and it never preempts
# (its PriorityClass has preemptionPolicy Never). shm_size is part of memory_limit. Who may connect directly is not
# here: contabo-k3s/ip-allow-list.json "rdp" ("disabled" turns it off), else GitHub secret
# UBUNTU_DESKTOP_RDP_ALLOWED_CIDRS, else the IPv4 entries of ADMIN_CIDRS.
ubuntu_desktop = {
  cpu_request    = "500m"
  memory_request = "1Gi"
  cpu_limit      = "2000m"
  memory_limit   = "4Gi"
  priority       = 0
  shm_size       = "512Mi"
  node           = "worker-4"
}
