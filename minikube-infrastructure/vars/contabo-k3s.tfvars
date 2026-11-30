# The platform on the Contabo k3s cluster (contabo-k3s/). Its own state (README.md, "Clusters"):
#   terraform -chdir=minikube-infrastructure init -reconfigure -backend-config=key=terraform/platform-contabo-k3s.tfstate
#   terraform -chdir=minikube-infrastructure apply -var-file=vars/contabo-k3s.tfvars
# CI: create-mk-infrastructure.yml with cluster contabo-k3s. Before the first apply, see README.md, "A new cluster".
kube_context = "contabo-k3s"

# k3s ServiceLB on the workers, Cloudflare in front (contabo-k3s/terraform/nodes.auto.tfvars: load_balancer = "dns"):
# a gateway pod on every worker, no PROXY protocol (istio.tf).
cluster_edge = "servicelb"

# A default k3s install (contabo-k3s/terraform/inventory.tf disables only Traefik) runs its own metrics-server and
# local-path storage: Terraform installs neither.
k3s_bundled_addons = ["metrics-server", "local-storage"]

# The same allowlists as mk4 (vars/mk4.tfvars): the owner's Mac.
postgres_allowed_ips = ["122.177.247.138/32"]
redis_allowed_ips    = ["122.177.247.138/32"]

# jithendar.com and www are proxied by Cloudflare here too.
cloudflare_proxied = true

# Read-only Grafana (docs/grafana-public.md): only once Grafana's database holds the org "Public" (copied from mk4, or
# created by hand); without it Grafana does not start and the apply fails.
# grafana_public = {
#   org_id = 2
# }

# As on mk4, without RoboShop's shipping database and Valkey tenant: RoboShop is not moved (nothing creates namespace
# roboshop-ai, where Terraform would write their Secrets). The namespaces listed here must exist before the apply.
postgres_databases = {
  jithendar = { namespace = "jithendar" }
  moks      = { namespace = "moks-sre", extensions = ["vector"] }
  litellm   = { namespace = "rag" }
}
redis_tenants = {
  practice = { namespace = "jithendar", databases = [1] }
  litellm  = { namespace = "rag", databases = [8] }
}

# No GitHub runners (github_runners_config_url unset): every job runs on GitHub-hosted runners, and the runner image
# is arm64 only.
