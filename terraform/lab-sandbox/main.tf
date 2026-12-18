# The AWS Lab sandbox account for MOKS-CMS (KAN-208, KAN-210; KAN-188 WS4 items 20-23): ../modules/lab-sandbox-aws,
# filled in for this cluster. Nothing in this repository applies it. The owner applies it by hand, in a sandbox account
# that holds nothing else, never a production one (README.md).

provider "aws" {
  region = var.region
  default_tags {
    tags = { "moks:managed-by" = "k8s-deployments/terraform/lab-sandbox" }
  }
}

module "lab_sandbox" {
  source = "../modules/lab-sandbox-aws"

  # The cluster's public signing keys; the module publishes them with a discovery document in moks-lab-oidc-<account>,
  # and that bucket's URL becomes the issuer (contabo-k3s/terraform/service-account-issuers.auto.tfvars).
  oidc_jwks = file(var.jwks_file)

  # The moks-cms broker and reconciler identities in namespace jithendar (moks-cms LAB_CLOUD_OIDC_SUBJECT).
  broker_subject  = "system:serviceaccount:jithendar:lab-cloud-broker"
  cleanup_subject = "system:serviceaccount:jithendar:lab-cloud-cleanup"

  regions = [var.region]

  # First look at a new account: the sweeper logs what it would delete. Set false once its logs look right.
  sweeper_dry_run = var.sweeper_dry_run
}
