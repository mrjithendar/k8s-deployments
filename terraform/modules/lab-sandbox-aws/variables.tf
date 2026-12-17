variable "oidc_issuer_url" {
  description = "The k3s service-account issuer (https URL) whose tokens the moks-cms broker presents. Its discovery document and JWKS must be reachable by AWS."
  type        = string
  validation {
    condition     = can(regex("^https://[^\\s]+$", var.oidc_issuer_url))
    error_message = "oidc_issuer_url must be an https URL."
  }
}

variable "oidc_audience" {
  description = "Audience of the projected token (moks-cms LAB_CLOUD_OIDC_AUDIENCE)."
  type        = string
  default     = "sts.amazonaws.com"
}

variable "oidc_thumbprints" {
  description = "Optional TLS thumbprints of the issuer. AWS verifies well-known CAs itself; leave empty unless the issuer needs one."
  type        = list(string)
  default     = []
}

variable "broker_subject" {
  description = "The broker's service account (moks-cms LAB_CLOUD_OIDC_SUBJECT), system:serviceaccount:<namespace>:<name>."
  type        = string
  validation {
    condition     = can(regex("^system:serviceaccount:[a-z0-9-]+:[a-z0-9-]+$", var.broker_subject))
    error_message = "broker_subject must be system:serviceaccount:<namespace>:<name>."
  }
}

variable "cleanup_subject" {
  description = "The reconciler's service account, separate from the broker: it may only list and delete Lab-owned resources."
  type        = string
  validation {
    condition     = can(regex("^system:serviceaccount:[a-z0-9-]+:[a-z0-9-]+$", var.cleanup_subject))
    error_message = "cleanup_subject must be system:serviceaccount:<namespace>:<name>."
  }
}

variable "regions" {
  description = "Regions experiments may use; must match the account's regions in the moks-cms sandbox registry."
  type        = list(string)
  validation {
    condition     = length(var.regions) > 0 && alltrue([for r in var.regions : can(regex("^[a-z]{2}-[a-z]+-[0-9]$", r))])
    error_message = "regions must be a non-empty list of AWS region names."
  }
}

variable "sweep_schedule" {
  description = "How often the cloud-side sweeper deletes expired Lab resources, independent of K3s and the CMS."
  type        = string
  default     = "rate(15 minutes)"
}

variable "state_kms_key_arn" {
  description = "Optional KMS key for the experiments' Terraform state (moks-cms LAB_TF_STATE_KMS_KEY). Empty: SSE-S3. The broker needs kms:Encrypt/Decrypt on it, granted in the key policy by the owner."
  type        = string
  default     = null
}

variable "state_noncurrent_days" {
  description = "Days an overwritten state version is kept before it expires. Current state is never expired."
  type        = number
  default     = 90
  validation {
    condition     = var.state_noncurrent_days >= 30
    error_message = "Keep old state versions for at least 30 days."
  }
}

variable "sweeper_reserved_concurrency" {
  description = "Reserved concurrency for the sweeper. Null (default) reserves none: a new account's concurrency quota of 10 cannot spare any, and AWS refuses the function. Set 1 once the quota allows, so two sweeps never overlap."
  type        = number
  default     = null
}

variable "sweeper_dry_run" {
  description = "When true the sweeper only logs what it would delete (its decisions are the same). For a first look at a new account, or to check cleanup without deleting anything."
  type        = bool
  default     = false
}
