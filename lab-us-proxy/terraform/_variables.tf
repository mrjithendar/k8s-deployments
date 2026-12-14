variable "tenancy_ocid" {
  description = "OCI_TENANCY_OCID: the tenancy (and the compartment everything is made in)."
  type        = string
}

variable "user_ocid" {
  description = "OCI_USER_OCID: the user the API key belongs to."
  type        = string
}

variable "fingerprint" {
  description = "OCI_FINGERPRINT: the API key's fingerprint."
  type        = string
}

variable "private_key" {
  description = "OCI_PRIVATE_KEY: the API key's private key (PEM)."
  type        = string
  sensitive   = true
}

variable "region" {
  description = "OCI_REGION: the tenancy's home region (Always Free resources exist only there). The proxy's address is in that country: us-ashburn-1 gives a US visitor, ap-hyderabad-1 (the owner's, 2026-12-14) an Indian one."
  type        = string

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+-[0-9]+$", var.region))
    error_message = "OCI_REGION must be a region identifier such as ap-hyderabad-1 or us-ashburn-1."
  }
}

variable "shape" {
  description = "An Always Free shape. VM.Standard.E2.1.Micro (AMD, 1 GB) is enough for Squid and is not short of capacity the way the Ampere A1 shapes often are."
  type        = string
  default     = "VM.Standard.E2.1.Micro"
}

variable "proxy_user" {
  description = "The proxy's user name (the password is random, kept in the state)."
  type        = string
  default     = "lab-browser"
}
