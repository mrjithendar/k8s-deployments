# Local state on purpose: one sandbox account, applied by hand by the owner. Keep terraform.tfstate out of Git
# (.gitignore here); it names the account and its role ARNs.
terraform {
  required_version = ">= 1.10, < 2.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
  }
}
