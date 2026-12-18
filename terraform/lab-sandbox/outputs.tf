output "oidc_issuer_url" {
  description = "Put in contabo-k3s/terraform/service-account-issuers.auto.tfvars and in moks-cms LAB_CLOUD_OIDC_ISSUER."
  value       = module.lab_sandbox.oidc_issuer_url
}

output "broker_role_arn" {
  description = "The account's trust reference in moks-cms (Settings, AI & SEO, Lab, Cloud accounts)."
  value       = module.lab_sandbox.broker_role_arn
}

output "cleanup_role_arn" {
  value = module.lab_sandbox.cleanup_role_arn
}

output "state_bucket" {
  value = module.lab_sandbox.state_bucket
}
