# k3s nodes on Contabo VPS, one per entry of var.nodes (nodes.auto.tfvars), and the Ansible inventory that
# ../ansible reads from this state (inventory.tf). Separate from minikube-infrastructure/ (Helm releases): own state.
# Applying ORDERS and CANCELS paid servers. Run through ../reconcile.sh, which drains removed nodes first.
terraform {
  required_version = ">= 1.10, < 2.0"
  required_providers {
    contabo = {
      source  = "contabo/contabo"
      version = "~> 0.1.44"
    }
    # Only used when var.cloudflare is set (cloudflare.tf); without it no token is needed.
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.29"
    }
    # ansible_host / ansible_group: inventory entries stored in state, read by cloud.terraform.terraform_provider.
    ansible = {
      source  = "ansible/ansible"
      version = "~> 1.3"
    }
  }

  backend "s3" {
    bucket       = "jithendardharmapuri"
    key          = "terraform/contabo-k3s.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

# Credentials from the environment only (this repository is public): CNTB_OAUTH2_CLIENT_ID,
# CNTB_OAUTH2_CLIENT_SECRET, CNTB_OAUTH2_USER (the API user, an email address) and CNTB_OAUTH2_PASS (the API password),
# all from the Contabo Customer Control Panel, Account → Security / API.
provider "contabo" {}

# CLOUDFLARE_API_TOKEN from the environment, read only when var.cloudflare is set.
provider "cloudflare" {}
