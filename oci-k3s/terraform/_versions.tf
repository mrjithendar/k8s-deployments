# One or two Oracle Cloud (OCI) Always Free Arm instances (VM.Standard.A1.Flex) that join the Contabo k3s cluster as
# workers, their network (network.tf), and the Ansible inventory that ../ansible reads from this state (inventory.tf).
# Own state, separate from ../../contabo-k3s/terraform. Run through ../apply.sh, which applies this and then joins the
# instances to the cluster.
terraform {
  required_version = ">= 1.10, < 2.0"
  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "~> 8.26"
    }
    # ansible_host: inventory entries stored in state, read by cloud.terraform.terraform_provider.
    ansible = {
      source  = "ansible/ansible"
      version = "~> 1.3"
    }
  }

  backend "s3" {
    bucket       = "jithendardharmapuri"
    key          = "terraform/oci-k3s.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

# Credentials from outside this repository (it is public). Either a profile of ~/.oci/config (`oci setup config` makes
# one, with its API key), or TF_VAR_user_ocid, TF_VAR_fingerprint and TF_VAR_private_key in the environment. Left
# null, the four below are read from the profile.
provider "oci" {
  region              = var.region
  tenancy_ocid        = var.tenancy_ocid
  user_ocid           = var.user_ocid
  fingerprint         = var.fingerprint
  private_key         = var.private_key
  config_file_profile = var.oci_profile
}
