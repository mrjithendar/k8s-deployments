# The read-only Kubernetes MCP server for Claude and ChatGPT at https://jithendar.com/k3s-mcp (docs/k8s-mcp.md), only
# while var.k8s_mcp is set: namespace k8s-mcp and the local chart deploy/minikube/k8s-mcp (the server, its read-only
# ServiceAccount and RBAC, mesh policy and the /k3s-mcp delegate). Sign-in is Cloudflare's: an Access application of
# its own with Managed OAuth, whose AUD tag the edge chart requires on /k3s-mcp (istio.tf, cloudflare.access.apps).

locals {
  # The namespaces the server may read (a RoleBinding of the chart's ClusterRole k8s-mcp-namespace-read in each):
  # var.k8s_mcp.namespaces, or these. Not kube-system, not k8s-mcp itself. Some are made outside this stack (jithendar,
  # moks-sre and rag by their own repositories), so only those the cluster has get a RoleBinding: one missing now is
  # skipped, not an apply error, and the next apply after it appears binds it.
  k8s_mcp_default_namespaces = [
    "jithendar", "moks-sre", "rag", "monitoring", "observability", "istio-ingress", "argocd", "postgres-db", "redis",
    "cert-manager",
  ]
  k8s_mcp_namespaces = var.k8s_mcp == null ? [] : (
    var.k8s_mcp.namespaces == null ? local.k8s_mcp_default_namespaces : var.k8s_mcp.namespaces
  )
  k8s_mcp_readable_namespaces = var.k8s_mcp == null ? [] : sort(
    setintersection(local.k8s_mcp_namespaces, data.kubernetes_all_namespaces.k8s_mcp[0].namespaces)
  )
}

# The cluster's namespaces, read at plan time (only while var.k8s_mcp is set).
data "kubernetes_all_namespaces" "k8s_mcp" {
  count = var.k8s_mcp == null ? 0 : 1
}

resource "kubernetes_namespace_v1" "k8s_mcp" {
  count = var.k8s_mcp == null ? 0 : 1

  metadata {
    name = "k8s-mcp"
    labels = {
      "app.kubernetes.io/part-of"          = "k8s-mcp"
      "istio-injection"                    = "enabled"
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/warn"    = "restricted"
    }
  }
}

resource "helm_release" "k8s_mcp" {
  count = var.k8s_mcp == null ? 0 : 1

  name      = "k8s-mcp"
  namespace = kubernetes_namespace_v1.k8s_mcp[0].metadata[0].name
  chart     = "${local.minikube}/k8s-mcp"
  # readableNamespaces: the server tells Claude and ChatGPT which namespaces it can read (its server_instructions), so
  # they ask the namespaced tools and not the cluster-wide lists that RBAC refuses.
  values = [
    file("${local.minikube}/k8s-mcp/values.yaml"),
    local.chart_checksum["k8s-mcp"],
    yamlencode({ readableNamespaces = local.k8s_mcp_readable_namespaces }),
  ]

  wait    = true
  timeout = var.helm_timeout

  lifecycle {
    precondition {
      # Without Access the gateway refuses /k3s-mcp to everyone (edge chart cloudflare-access-apps.yaml).
      condition     = var.cloudflare_access != null && var.cloudflare_proxied
      error_message = "k8s_mcp needs cloudflare_access (its team domain) and cloudflare_proxied = true: Claude and ChatGPT sign in at Cloudflare Access."
    }
  }

  # The /k3s-mcp delegate and the Access check on it are the edge's (istio-edge); the sidecar needs istiod.
  depends_on = [helm_release.istio_edge, helm_release.istiod]
}

# Read-only inside each of local.k8s_mcp_readable_namespaces, through the chart's ClusterRole (get, list and watch; no Secrets,
# ConfigMaps, exec or RBAC). Removing a namespace from the list removes its RoleBinding.
resource "kubernetes_role_binding_v1" "k8s_mcp" {
  for_each = toset(local.k8s_mcp_readable_namespaces)

  metadata {
    name      = "k8s-mcp-read"
    namespace = each.value
    labels = {
      "app.kubernetes.io/part-of"    = "k8s-mcp"
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "k8s-mcp-namespace-read"
  }
  subject {
    kind      = "ServiceAccount"
    name      = "k8s-mcp"
    namespace = kubernetes_namespace_v1.k8s_mcp[0].metadata[0].name
  }

  depends_on = [helm_release.k8s_mcp]
}
