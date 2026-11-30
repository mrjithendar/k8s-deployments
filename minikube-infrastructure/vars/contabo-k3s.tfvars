# The same stack on the Contabo k3s cluster (contabo-k3s/), applied by .github/workflows/create-contabo-k3s.yml after
# the cluster (or alone: scope "infrastructure only") with its own state, terraform/contabo-k3s-infrastructure.tfstate
# (init -backend-config=key=...). mk4 keeps vars/mk4.tfvars and its own state. The workflow also sets:
#   kubeconfig_path                          a kubeconfig whose context contabo-k3s reaches the API through SSH
#   postgres_allowed_ips, redis_allowed_ips  from the ADMIN_CIDRS secret (the addresses allowed to the Kubernetes API)
#   github_runners_app_*                     from the RUNNERS_GITHUB_APP_* secrets of environment contabo-k3s
kube_context = "contabo-k3s"

# Contabo has no load balancer: NodePorts, with HAProxy on each worker in front (contabo-k3s/ansible/edge.yml).
ingressgateway_values_files = ["ingressgateway.yaml", "ingressgateway-nodeport.yaml"]

# k3s's own metrics-server runs here (contabo-k3s/terraform/inventory.tf does not disable it): no second one.
metrics_server = false

# Its own runner scale set (runs-on: contabo-k3s): mk4's is "mk4", and two clusters cannot register the same name.
runners_scale_set         = "contabo-k3s"
github_runners_config_url = "https://github.com/mrjithendar"

# jithendar.com and www are proxied by Cloudflare, which also sends visitors to these workers (round-robin DNS).
cloudflare_proxied = true

# Not here yet, each for a reason:
#   grafana_public     needs the Grafana org "Public" on this cluster's Grafana first (docs/grafana-public.md); Grafana
#                      does not start while the org is missing.
#   tempo              needs its own R2 bucket and Secret observability/tempo-r2 on this cluster; traces stay in Jaeger.
#   postgres_backups   needs a bucket of its own: sharing mk4's would overwrite mk4's backups and WAL archive.
#   cloudflare_access  as on mk4, once the Zero Trust application exists.

# mk4's databases and Valkey tenants (vars/mk4.tfvars says what each is for), without RoboShop's (shipping, roboshop):
# RoboShop does not move to this cluster. They start empty here.
postgres_databases = {
  jithendar = { namespace = "jithendar" }
  moks      = { namespace = "moks-sre", extensions = ["vector"] }
  litellm   = { namespace = "rag" }
}

redis_tenants = {
  practice = { namespace = "jithendar", databases = [1] }
  litellm  = { namespace = "rag", databases = [8] }
}
