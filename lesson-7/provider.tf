# AWS provider configuration shared by all modules.
provider "aws" {
  region = var.aws_region

  # Tags applied automatically to every taggable resource.
  default_tags {
    tags = local.common_tags
  }
}
