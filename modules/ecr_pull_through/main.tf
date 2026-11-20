# modules/ecr_pull_through/main.tf

# Get current AWS Account ID and Region to construct the base URL
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# Create the dockerhub Secret container
#
# recovery_window_in_days is explicit here: the default 30-day window reserves
# the secret name for a month after `tofu destroy`, so the next apply in the
# same account + region fails with "a secret with this name is already
# scheduled for deletion". The name cannot be namespaced to avoid the clash —
# ECR requires pull-through cache credentials to live at
# ecr-pullthroughcache/<prefix>. See var.secret_recovery_window_in_days.
resource "aws_secretsmanager_secret" "docker_hub" {
  name                    = "ecr-pullthroughcache/${var.dockerhub_ecr_repository_prefix}"
  description             = "Docker Hub credentials for ECR Pull Through Cache"
  recovery_window_in_days = var.secret_recovery_window_in_days
  tags                    = var.tags
}

# Create the GHCR Secret Container
resource "aws_secretsmanager_secret" "ghcr" {
  name                    = "ecr-pullthroughcache/${var.github_ecr_repository_prefix}"
  description             = "GitHub Container Registry credentials for ECR"
  recovery_window_in_days = var.secret_recovery_window_in_days
  tags                    = var.tags
}

# Populate the dockerhub Secret with the variables
resource "aws_secretsmanager_secret_version" "docker_hub" {
  secret_id     = aws_secretsmanager_secret.docker_hub.id
  secret_string = jsonencode({
    username    = trimspace(var.dockerhub_username)
    accessToken = trimspace(var.dockerhub_password)
  })
}

# Populate the GHCR Secret with the variables
resource "aws_secretsmanager_secret_version" "ghcr" {
  secret_id     = aws_secretsmanager_secret.ghcr.id
  secret_string = jsonencode({
    username    = trimspace(var.github_username)
    accessToken = trimspace(var.github_password)
  })
}

# Create the dockerhub Pull-Through Cache Rule
resource "aws_ecr_pull_through_cache_rule" "this" {
  ecr_repository_prefix = var.dockerhub_ecr_repository_prefix
  upstream_registry_url = var.dockerhub_upstream_registry_url
  credential_arn        = aws_secretsmanager_secret.docker_hub.arn

  # CRUCIAL: Prevent race condition by ensuring the IAM policy exists 
  # BEFORE the cache rule executes validation
  depends_on = [
    aws_secretsmanager_secret_policy.ecr_access,
    aws_secretsmanager_secret_version.docker_hub
  ]
}

# Create the GHCR Pull-Through Cache Rule
resource "aws_ecr_pull_through_cache_rule" "ghcr" {
  ecr_repository_prefix = var.github_ecr_repository_prefix
  upstream_registry_url = var.github_upstream_registry_url
  credential_arn        = aws_secretsmanager_secret.ghcr.arn

  depends_on = [
    aws_secretsmanager_secret_policy.ghcr_access,
    aws_secretsmanager_secret_version.ghcr
  ]
}

# Create the ecr public Pull-Through Cache Rule
resource "aws_ecr_pull_through_cache_rule" "ecr_public" {
  ecr_repository_prefix = var.ecr_public_ecr_repository_prefix
  upstream_registry_url = var.ecr_public_upstream_registry_url
}

# Explicitly grant ECR service access to the dockerhub secret
resource "aws_secretsmanager_secret_policy" "ecr_access" {
  secret_arn = aws_secretsmanager_secret.docker_hub.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowECRToReadSecret"
        Effect = "Allow"
        Principal = {
          Service = "ecr.amazonaws.com"
        }
        Action   = "secretsmanager:GetSecretValue"
        Resource = "*"
      }
    ]
  })
}

# Explicitly grant ECR service access to the GHCR secret
resource "aws_secretsmanager_secret_policy" "ghcr_access" {
  secret_arn = aws_secretsmanager_secret.ghcr.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowECRToReadGHCRSecret"
        Effect = "Allow"
        Principal = {
          Service = "ecr.amazonaws.com"
        }
        Action   = "secretsmanager:GetSecretValue"
        Resource = "*"
      }
    ]
  })
}

# Outputs the exact base URL your ASG will need to use
output "dockerhub_repository_url" {
  # Changed .name to .id at the end of the data.aws_region reference
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.id}.amazonaws.com/${var.dockerhub_ecr_repository_prefix}"
  description = "The base ECR URL for pulling cached images"
}
output "github_repository_url" {
  # Changed .name to .id at the end of the data.aws_region reference
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.id}.amazonaws.com/${var.github_ecr_repository_prefix}"
  description = "The base ECR URL for pulling cached images"
}
output "ecr_public_repository_url" {
  # Changed .name to .id at the end of the data.aws_region reference
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.id}.amazonaws.com/${var.ecr_public_ecr_repository_prefix}"
  description = "The base ECR URL for pulling cached images"
}
