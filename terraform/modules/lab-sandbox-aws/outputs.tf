output "broker_role_arn" {
  description = "Register as the account's trust reference in moks-cms (Settings → AI & SEO → Lab → Cloud accounts)."
  value       = aws_iam_role.broker.arn
}

output "cleanup_role_arn" {
  description = "For the moks-cms reconciler's inventory adapter (not wired yet, D-415)."
  value       = aws_iam_role.cleanup.arn
}

output "boundary_policy_arn" {
  description = "The permissions boundary every experiment role must carry."
  value       = aws_iam_policy.boundary.arn
}

output "oidc_provider_arn" {
  value = aws_iam_openid_connect_provider.k3s.arn
}

output "state_bucket" {
  description = "Remote state bucket for experiments (moks-cms D-418); moks-lab-tfstate-<account> is the CMS default, so LAB_TF_STATE_BUCKET is only needed if this differs."
  value       = aws_s3_bucket.state.bucket
}

output "oidc_issuer_url" {
  description = "The issuer AWS trusts. With oidc_jwks, the discovery bucket's URL: put it first in contabo-k3s/service-account-issuers.auto.tfvars, and in moks-cms LAB_CLOUD_OIDC_ISSUER."
  value       = local.issuer_url
}
