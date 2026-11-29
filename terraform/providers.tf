provider "aws" {
  region = local.aws_region

  default_tags {
    tags = {
      ManagedBy  = "terraform"
      Repository = local.repository
    }
  }
}

# The token comes from CLOUDFLARE_API_TOKEN: DNS read for plans
# (CLOUDFLARE_API_TOKEN_READ), DNS edit for applies from main (the
# production environment's CLOUDFLARE_API_TOKEN). Both are limited to the
# holderhub.net zone.
provider "cloudflare" {}
