# The lab browser's US address (moks-cms D-277, KAN-114): one Oracle Cloud Always Free VM in a US region running a
# Squid forward proxy. Applied only by .github/workflows/lab-us-proxy.yml; see ../README.md.
terraform {
  required_version = ">= 1.9"

  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "~> 7.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  backend "s3" {
    bucket       = "jithendardharmapuri"
    key          = "terraform/lab-us-proxy.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

# Credentials from the environment only (this repository is public): the workflow passes the OCI_* secrets of
# environment contabo-k3s as TF_VAR_*.
provider "oci" {
  tenancy_ocid = var.tenancy_ocid
  user_ocid    = var.user_ocid
  fingerprint  = var.fingerprint
  private_key  = var.private_key
  region       = var.region
}
