variable "region" {
  description = "The one region Lab experiments may use (moks-cms sandbox registry entry for this account)."
  type        = string
  default     = "eu-central-1"
}

variable "jwks_file" {
  description = "The k3s server's public keys: kubectl get --raw /openid/v1/jwks > k3s-jwks.json (README.md)."
  type        = string
  default     = "k3s-jwks.json"
}

variable "sweeper_dry_run" {
  description = "True for the first apply: the sweeper only logs what it would delete."
  type        = bool
  default     = true
}

variable "monthly_budget_usd" {
  description = "Monthly cost limit of the sandbox account, in USD (AWS Budgets mails at 80% spent and when the forecast passes it)."
  type        = number
  default     = 10
  validation {
    condition     = var.monthly_budget_usd > 0
    error_message = "monthly_budget_usd must be more than 0."
  }
}

variable "budget_email" {
  description = "Where AWS Budgets mails its warnings. Null: no budget is created. Pass it on the command line or in a local terraform.tfvars, not in Git."
  type        = string
  default     = null
}
