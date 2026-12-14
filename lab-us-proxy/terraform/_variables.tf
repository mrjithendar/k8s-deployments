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
  description = "OCI_REGION: the tenancy's home region, a US one (Always Free resources exist only in the home region)."
  type        = string

  validation {
    condition     = startswith(var.region, "us-")
    error_message = "The proxy must be in a US region (us-ashburn-1, us-phoenix-1, us-sanjose-1, us-chicago-1)."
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
