# Metrics Server for kubectl top and HPAs. Values: deploy/minikube/metrics-server/values.yaml. Not where k3s runs its
# own (var.metrics_server false: the Contabo cluster), which would be the same objects under the same names.
resource "helm_release" "metrics_server" {
  name       = "metrics-server"
  count      = var.metrics_server ? 1 : 0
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
