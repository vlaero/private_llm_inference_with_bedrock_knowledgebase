# modules/ecr_pull_through/main.tf

# Get current AWS Account ID and Region to construct the base URL
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  # One creation template per pull-through prefix. AWS allows one template per
  # prefix and rejects overlapping prefixes, so this set must stay unique.
  # Registry limit is 10 templates per account per region.
  cache_prefixes = toset([
    var.dockerhub_ecr_repository_prefix,
    var.github_ecr_repository_prefix,
    var.ecr_public_ecr_repository_prefix,
  ])

  # Retention rules applied to every repository the cache creates.
  #
  # tagStatus is "any", not "untagged", on the retention rule: pull-through
  # cache images are always tagged, so the usual untagged-only rule would
  # expire almost nothing. countType is sinceImagePushed rather than
  # imageCountMoreThan because upstream repos often publish a single moving
  # tag per major version — a count rule either never fires on a small cache
  # or deletes the tag you actually pull on a large one.
  #
  # Rule 1 still exists: a multi-arch pull leaves extra untagged manifests
  # behind, and they cost storage for nothing.
  cache_lifecycle_rules = [
    {
      priority    = 1
      description = "Expire untagged manifests left behind by multi-arch pulls"
      tag_status  = "untagged"
      count_type  = "imageCountMoreThan"
      count_unit  = "count"
      count       = 1
    },
    {
      priority    = 2
      description = "Expire cached images not re-pulled in ${var.cache_image_retention_days} days"
      tag_status  = "any"
      count_type  = "sinceImagePushed"
      count_unit  = "days"
      count       = var.cache_image_retention_days
    },
  ]

  # The ECR lifecycle policy document, in the shape both the creation template
  # and aws_ecr_lifecycle_policy expect.
  cache_lifecycle_policy = jsonencode({
    rules = [
      for r in local.cache_lifecycle_rules : {
        rulePriority = r.priority
        description  = r.description
        selection = {
          tagStatus   = r.tag_status
          countType   = r.count_type
          countUnit   = r.count_unit
          countNumber = r.count
        }
        action = { type = "expire" }
      }
    ]
  })
}

# Seeds the lifecycle policy into every repository the pull-through cache
# creates from now on.
#
# This is the only mechanism that works: the cache creates repositories
# implicitly at pull time, so they never appear in a plan and Terraform has
# nothing to attach a policy to. There is also no data source that enumerates
# ECR repositories (aws_ecr_repository requires a known name), so a
# for_each over existing repositories is not possible either.
#
# Two limitations worth knowing:
#   - Templates apply only to repositories created AFTER the template. Any
#     cached repository that already exists keeps its current policy (none,
#     by default) until it is deleted, or has the policy attached by hand.
#   - Evaluation is asynchronous, roughly daily per repository, so a burst of
#     pulls can sit at full size for up to a day.
resource "aws_ecr_repository_creation_template" "pull_through" {
  for_each = local.cache_prefixes

  prefix      = each.value
  description = "Lifecycle guardrails for images cached under ${each.value}/"
  applied_for = ["PULL_THROUGH_CACHE"]

  # Cached tags must stay mutable; AWS rejects an IMMUTABLE pull-through cache
  # template.
  image_tag_mutability = "MUTABLE"

  encryption_configuration {
    encryption_type = "AES256"
  }

  lifecycle_policy {
    rules = local.cache_lifecycle_policy
  }

  # Tagging through the template is the only way the cached repositories get
  # tags, since nothing in this module creates them. Without it there is no
  # way to attribute the ECR storage line in Cost Explorer to this cache.
  resource_tags = merge(var.tags, {
    ManagedBy = "pull-through-cache"
  })
}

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
