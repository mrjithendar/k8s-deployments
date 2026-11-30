# Metrics Server for kubectl top and HPAs. Values: deploy/minikube/metrics-server/values.yaml.
# Not where k3s runs its own (var.k3s_bundled_addons): its add-on controller would put its objects back over this release's.
resource "helm_release" "metrics_server" {
  count = contains(var.k3s_bundled_addons, "metrics-server") ? 0 : 1

  name       = "metrics-server"
  namespace  = "kube-system"
  repository = "https://kubernetes-sigs.github.io/metrics-server/"
  chart      = "metrics-server"
  version    = "3.14.0"
  values     = [file("${local.minikube}/metrics-server/values.yaml")]

  # The live objects were applied by the retired Argo CD Application, without a Helm release.
  take_ownership = true
  wait           = true
  timeout        = var.helm_timeout
}

moved {
  from = helm_release.metrics_server
  to   = helm_release.metrics_server[0]
}
