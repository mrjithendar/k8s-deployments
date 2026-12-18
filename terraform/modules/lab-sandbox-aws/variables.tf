variable "oidc_issuer_url" {
  description = "The k3s service-account issuer (https URL) whose tokens the moks-cms broker presents, when its discovery document and JWKS are already published where AWS can read them. Leave null and set oidc_jwks instead to publish them from this account (discovery.tf)."
  type        = string
  default     = null
  validation {
    condition     = var.oidc_issuer_url == null ? var.oidc_jwks != null : (can(regex("^https://[^\\s]+$", var.oidc_issuer_url)) && var.oidc_jwks == null)
    error_message = "Set exactly one of oidc_issuer_url (an https URL) and oidc_jwks."
  }
}

variable "oidc_jwks" {
  description = "The k3s issuer's public keys (kubectl get --raw /openid/v1/jwks). When set, the module publishes the discovery document and these keys in a public-read bucket, moks-lab-oidc-<account>, and its URL is the issuer: k3s must sign tokens with that issuer (contabo-k3s/service-account-issuers.auto.tfvars). Public keys only; never a private key."
  type        = string
  default     = null
  validation {
    condition     = var.oidc_jwks == null ? true : try(length(jsondecode(var.oidc_jwks).keys) > 0 && alltrue([for k in jsondecode(var.oidc_jwks).keys : !can(k.d) && !can(k.p) && !can(k.q)]), false)
    error_message = "oidc_jwks must be a JWKS document ({\"keys\": [...]}) with at least one key and no private key fields (d, p, q)."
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
