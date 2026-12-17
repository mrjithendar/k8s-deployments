# One AWS sandbox account for MOKS-CMS Lab cloud experiments (Jira KAN-208 and KAN-210, moks-cms decisions D-413 and
# D-415). Code only: nothing in this repository applies it. The owner applies it once per sandbox account, in that
# account, after review; never in a production account.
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
