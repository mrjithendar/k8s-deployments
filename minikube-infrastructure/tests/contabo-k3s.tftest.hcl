# The Contabo cluster's variables, mock providers only:
#   terraform init -backend=false && terraform test -var-file=vars/contabo-k3s.tfvars -filter=tests/contabo-k3s.tftest.hcl
mock_provider "helm" {}
mock_provider "kubernetes" {
  # The gateway's logins (scripts/istio/gateway-basic-auth.py; copied from mk4 before the first apply).
  override_data {
    target = data.kubernetes_secret_v1.gateway_basic_auth
    values = {
      data = {
        "prometheus-remote-write" = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "prometheus"              = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "loki-push"               = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "loki-read"               = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "redis"                   = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
        "docling"                 = "a:{SHA}AAAAAAAAAAAAAAAAAAAAAAAAAAA="
      }
    }
  }
}
mock_provider "random" {}
mock_provider "time" {}

run "servicelb_edge" {
  command = plan

  assert {
    condition = (
      yamldecode(helm_release.istio_ingressgateway.values[1]).kind == "DaemonSet" &&
      yamldecode(helm_release.istio_ingressgateway.values[1]).nodeSelector["svccontroller.k3s.cattle.io/enablelb"] == "true" &&
      yamldecode(helm_release.istio_ingressgateway.values[1]).service.externalTrafficPolicy == "Local" &&
      !can(yamldecode(helm_release.istio_ingressgateway.values[1]).service.annotations)
    )
    error_message = "On ServiceLB the gateway runs on every ServiceLB node and the Service keeps the client's address (externalTrafficPolicy Local), with no Hetzner annotations."
  }

  assert {
    condition     = yamldecode(helm_release.istio_edge.values[1]).proxyProtocol.enabled == false
    error_message = "Nothing sends a PROXY protocol header here, so the edge has no PROXY protocol filter (an optional one would let anyone claim an address)."
  }
}

run "k3s_addons_and_no_runners" {
  command = plan

  assert {
    condition = (
      length(helm_release.metrics_server) == 0 &&
      length(helm_release.local_path_provisioner) == 0 &&
      length(helm_release.arc_controller) == 0 &&
      length(helm_release.arc_runners) == 0 &&
      length(kubernetes_namespace_v1.runners) == 0 &&
      length(kubernetes_secret_v1.runners_github_app) == 0
    )
    error_message = "k3s's own metrics-server and local-path stay; there are no GitHub runners on this cluster."
  }

  assert {
    condition     = terraform_data.cluster.triggers_replace == "contabo-k3s"
    error_message = "The state remembers context contabo-k3s (cluster.tf)."
  }
}

run "tenants_without_roboshop" {
  command = plan

  assert {
    condition = (
      toset(keys(kubernetes_secret_v1.postgres_app)) == toset(["jithendar", "moks", "litellm"]) &&
      toset(keys(kubernetes_secret_v1.redis_app)) == toset(["practice", "litellm"]) &&
      length(helm_release.grafana.values) == 1
    )
    error_message = "Contabo gets jithendar.com's, MOKS's and LiteLLM's databases and Valkey tenants, not RoboShop's; Grafana stays private until the org Public exists."
  }
}
