terraform {
  # 1.10+: S3 state locking with a lock file, no DynamoDB table.
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.29"
    }
  }

  # The bucket's name holds the account ID, so it is not written here:
  #   terraform init -backend-config="bucket=tfstate-<ACCOUNT_ID>-us-east-2"
  # The workflows take it from the repository variable TF_STATE_BUCKET.
  backend "s3" {
    key          = "cloud-infra/terraform.tfstate"
    region       = "us-east-2"
    encrypt      = true
    use_lockfile = true
  }
}
