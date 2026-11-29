# k3s nodes on OVHcloud VPS, one per entry of var.nodes (nodes.auto.tfvars), and the Ansible inventory that
# ../ansible reads from this state (inventory.tf). Separate from minikube-infrastructure/ (Helm releases): own state.
# Applying ORDERS and TERMINATES paid servers. Run through ../reconcile.sh, which drains removed nodes first.
terraform {
  required_version = ">= 1.10, < 2.0"
  required_providers {
    ovh = {
      source  = "ovh/ovh"
      version = "~> 2.25"
    }
    # ansible_host / ansible_group: inventory entries stored in state, read by cloud.terraform.terraform_provider.
    ansible = {
      source  = "ansible/ansible"
      version = "~> 1.3"
    }
  }

  backend "s3" {
    bucket       = "jithendardharmapuri"
    key          = "terraform/ovh-k3s.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

# Credentials from the environment only (this repository is public): OVH_ENDPOINT, OVH_APPLICATION_KEY,
# OVH_APPLICATION_SECRET, OVH_CONSUMER_KEY. The consumer key needs /vps/*, /me and the order routes.
provider "ovh" {}
