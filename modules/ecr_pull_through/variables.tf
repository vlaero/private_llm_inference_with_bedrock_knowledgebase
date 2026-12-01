variable "dockerhub_ecr_repository_prefix" {
  type        = string
  description = "The prefix for the pull-through cache rule (e.g., 'docker-hub')"
  default     = "docker-hub"
}

variable "dockerhub_upstream_registry_url" {
  type        = string
  description = "The registry URL to cache (e.g., 'registry-1.docker.io' for Docker Hub)"
  default     = "registry-1.docker.io"
}

variable "github_ecr_repository_prefix" {
  type        = string
  description = "The prefix for the pull-through cache rule (e.g., 'ghcr')"
  default     = "ghcr"
}

variable "github_upstream_registry_url" {
  type        = string
  description = "The registry URL to cache (e.g., 'ghcr.io' for github)"
  default     = "ghcr.io"
}

variable "ecr_public_ecr_repository_prefix" {
  type        = string
  description = "The prefix for the pull-through cache rule for ECR Public (e.g., 'ecr-public')"
  default     = "ecr-public"
}

variable "ecr_public_upstream_registry_url" {
  type        = string
  description = "The upstream registry to cache for the ECR Public rule (e.g., 'public.ecr.aws'). Anonymous — no credential is required for this rule."
  default     = "public.ecr.aws"
}

variable "dockerhub_username" {
  type        = string
  description = "Docker Hub username for the ECR cache"
}

variable "dockerhub_password" {
  type        = string
  description = "Docker Hub Personal Access Token (PAT) or password"
  sensitive   = true
}

variable "github_username" {
  type        = string
  description = "Github username for the ECR cache"
}

variable "github_password" {
  type        = string
  description = "Github Personal Access Token (PAT) or password"
  sensitive   = true
}

variable "secret_recovery_window_in_days" {
  description = <<-EOT
    Recovery window applied to the two pull-through cache secrets.

    0 disables the window: `tofu destroy` force-deletes the secret and the
    name is immediately reusable. Any non-zero value is a deletion safety
    net, but it also reserves the name for that many days after destroy, so
    a rebuild in the same account and region fails with "a secret with this
    name is already scheduled for deletion" until you run
    `restore-secret` followed by `delete-secret --force-delete-without-recovery`.

    Set 7-30 for an environment where losing the credential would be
    expensive to recover; leave at 0 where the secrets are regenerated from
    variables on every apply.

    AWS accepts exactly 0, or 7 through 30 inclusive.
  EOT
  type        = number
  default     = 0

  validation {
    condition = (
      var.secret_recovery_window_in_days == 0 ||
      (var.secret_recovery_window_in_days >= 7 && var.secret_recovery_window_in_days <= 30)
    )
    error_message = "secret_recovery_window_in_days must be 0, or between 7 and 30 inclusive. AWS rejects values of 1-6."
  }
}

variable "enable_cache_lifecycle_policy" {
  description = <<-EOT
    Whether the repository creation templates carry a lifecycle policy.

    Default true. Set false to omit lifecycle_policy entirely, which is the
    documented no-policy case for this resource and is always accepted.

    This exists because CreateRepositoryCreationTemplate has repeatedly
    rejected policies with "instance failed to match exactly one schema
    (matched 0 out of 4)" — most recently for a document identical to the
    untagged example in the AWS lifecycle policy documentation apart from a
    countUnit key, which is the field that has now been removed. Keeping a
    switch means a fourth rejection cannot block an apply: turn it off, get
    the templates created (they are still useful for resource_tags), and
    re-enable once the probe described on cache_lifecycle_policy_json has
    identified the accepted shape.

    Cached repositories created while this is false carry no expiry policy
    and are never cleaned up automatically.
  EOT
  type        = bool
  default     = true
}

variable "cache_image_retention_days" {
  description = <<-EOT
    Days before the lifecycle policy expires an image cached by the
    pull-through cache rules.

    Only takes effect when cache_lifecycle_tag_prefixes is non-empty, because
    the age rule needs a tag selector and this API is known to reject at least
    one of the two selector forms (tagPatternList). See the comment on
    cache_lifecycle_tag_prefixes.

    Expiry is not free: the next pull of an expired image re-fetches it from
    the upstream registry, so a window shorter than the image rebuild cadence
    trades storage cost for egress and instance boot latency. Keep this above
    the interval at which the images you deploy are republished upstream.
  EOT
  type        = number
  default     = 30

  validation {
    condition     = var.cache_image_retention_days >= 7
    error_message = "cache_image_retention_days below 7 will thrash the cache: expired images are re-pulled on next use, so the storage saving is paid back as egress and cold-start latency."
  }
}

variable "cache_lifecycle_tag_prefixes" {
  description = <<-EOT
    Tag prefixes the age-based expiry rule applies to.

    Empty (the default) means no age rule is emitted: the policy contains only
    the untagged-manifest rule. This is a deliberate default, not an oversight.

    CreateRepositoryCreationTemplate rejects some lifecycle policies with
    "instance failed to match exactly one schema (matched 0 out of 4)". Both
    tagStatus = "any" and tagStatus = "tagged" + tagPatternList were rejected
    with that message, so the age rule cannot currently be expressed for
    "every tag" — the API's schema for this endpoint appears to accept only
    tagPrefixList on a tagged selection.

    Supply one or more concrete prefixes (e.g. ["v", "release-"]) to enable the
    age rule using tagPrefixList. Prefix matching is literal: "*" is not a
    wildcard here, so a prefix of "*" would match nothing.

    Before widening this, confirm the accepted shape with the CLI probe in the
    module comments rather than iterating through `tofu apply`.
  EOT
  type        = list(string)
  default     = []

  validation {
    # A wildcard is the obvious thing to try, and it silently matches nothing
    # because tagPrefixList is compared literally.
    condition     = !contains(var.cache_lifecycle_tag_prefixes, "*")
    error_message = "tagPrefixList is matched literally, so \"*\" matches no tags. Supply real prefixes, or set cache_lifecycle_policy_json to a document using tagPatternList if the API accepts one."
  }
}

variable "cache_lifecycle_policy_json" {
  description = <<-EOT
    Full replacement for the lifecycle policy document applied by the
    repository creation template. Null (the default) means the module builds
    one from cache_lifecycle_tag_prefixes and cache_image_retention_days.

    Use this to adopt a shape the module does not generate, such as
    tagPatternList, without editing code. Probe the accepted shape first —
    iterating through `tofu apply` is slow and leaves partially created
    resources.

    The probe command from the runbook, carried as a heredoc so the JSON stays
    on one line — run each candidate shape separately:

      aws ecr create-repository-creation-template \
        --prefix probe \
        --applied-for PULL_THROUGH_CACHE \
        --image-tag-mutability MUTABLE \
        --encryption-configuration encryptionType=AES256 \
        --lifecycle-policy-text '{"rules":[{"rulePriority":1,"selection":{"tagStatus":"tagged","tagPatternList":["*"],"countType":"sinceImagePushed","countUnit":"days","countNumber":30},"action":{"type":"expire"}}]}'

    On success, delete the probe and set this variable to the policy text that
    worked:

      aws ecr delete-repository-creation-template --prefix probe

    Add fields one at a time (description, tagPatternList, countUnit) to find
    which one this endpoint rejects.

    Ignored when enable_cache_lifecycle_policy is false.
  EOT
  type        = string
  default     = null
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
