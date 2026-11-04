provider "aws" {
  region = var.aws_region

  default_tags {
    tags = merge({
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "Terraform"
      Terraform   = "true"
    }, var.tags)
  }
}
