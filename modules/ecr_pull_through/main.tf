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

  # Lifecycle rules applied to every repository the cache creates.
  #
  # The default is deliberately the most conservative document the API can be
  # expected to accept: one untagged rule, no `description`, no tag selector.
  # That is because CreateRepositoryCreationTemplate rejects policies with:
  #
  #   Invalid parameter at 'LifecyclePolicyText' failed to satisfy constraint:
  #   'Lifecycle policy validation failure: instance failed to match exactly
  #   one schema (matched 0 out of 4)'
  #
  # "matched 0 out of 4" is a oneOf schema failure: the policy is validated
  # against four `selection` variants (tagged/untagged crossed with
  # imageCountMoreThan/sinceImagePushed) and matched none. Both the original
  # document (tagStatus = "any", which the general lifecycle-policy API accepts
  # but this endpoint does not) and the revision that used
  # tagStatus = "tagged" + tagPatternList failed with the identical message, so
  # the offending field is one common to both: either the `description` key, or
  # a tag selector that this API's model does not know about
  # (tagPatternList postdates repository creation templates, so its swagger
  # model may only carry tagPrefixList).
  #
  # Rather than guess a third time, this revision:
  #   - drops `description` from the default document,
  #   - never emits tagPatternList, and
  #   - only emits a tagged/age rule when the caller supplies concrete tag
  #     prefixes via cache_lifecycle_tag_prefixes, in which case it uses
  #     tagPrefixList.
  #
  # If you want the age rule back for arbitrary tags, probe the accepted shape
  # first (see the comment on var.cache_lifecycle_policy_json), then either set
  # cache_lifecycle_tag_prefixes or supply the whole document via
  # cache_lifecycle_policy_json.
  cache_lifecycle_rules = concat(
    [
      {
        # A multi-arch pull leaves extra untagged manifests behind, and they
        # cost storage for nothing. Expiring them is safe: no pull resolves to
        # an untagged manifest.
        rulePriority = 1
        selection = {
          tagStatus   = "untagged"
          countType   = "imageCountMoreThan"
          countUnit   = "count"
          countNumber = 1
        }
        action = { type = "expire" }
      },
    ],
    length(var.cache_lifecycle_tag_prefixes) > 0 ? [
      {
        # sinceImagePushed rather than imageCountMoreThan because upstream
        # repos often publish a single moving tag per major version — a count
        # rule either never fires on a small cache or deletes the tag you
        # actually pull on a large one.
        rulePriority = 2
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = var.cache_lifecycle_tag_prefixes
          countType     = "sinceImagePushed"
          countUnit     = "days"
          countNumber   = var.cache_image_retention_days
        }
        action = { type = "expire" }
      },
    ] : [],
  )

  # A full-document override wins, so a caller can adopt a shape this module
  # does not generate — for example tagPatternList, if the API turns out to
  # accept it — without a code change.
  cache_lifecycle_policy = (
    var.cache_lifecycle_policy_json != null
    ? var.cache_lifecycle_policy_json
    : jsonencode({ rules = local.cache_lifecycle_rules })
  )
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

  # An argument, not a nested block: the provider schema declares this as a
  # JSON string. It was written as a block in an earlier revision and
  # rejected with "Blocks of type lifecycle_policy are not expected here".
  lifecycle_policy = local.cache_lifecycle_policy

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
  secret_id = aws_secretsmanager_secret.docker_hub.id
  secret_string = jsonencode({
    username    = trimspace(var.dockerhub_username)
    accessToken = trimspace(var.dockerhub_password)
  })
}

# Populate the GHCR Secret with the variables
resource "aws_secretsmanager_secret_version" "ghcr" {
  secret_id = aws_secretsmanager_secret.ghcr.id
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
