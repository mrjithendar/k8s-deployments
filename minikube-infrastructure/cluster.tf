# One root, one state per cluster (README.md, "Clusters"). Applying one cluster's tfvars to another cluster's state
# would install everything on the second cluster and drop the first one's releases from that state. The context is
# kept in the state here: a plan with another kube_context replaces this resource, which prevent_destroy refuses, so
# the plan fails before anything changes ("Instance cannot be destroyed ... terraform_data.cluster").
# Renamed the context on purpose? terraform state rm terraform_data.cluster, then apply.
resource "terraform_data" "cluster" {
  triggers_replace = var.kube_context

  lifecycle {
    prevent_destroy = true
  }
}
