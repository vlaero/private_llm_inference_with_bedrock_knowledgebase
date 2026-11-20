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
  description = "The prefix for the pull-through cache rule (e.g., 'ghcr')"
  default     = "ecr-public"
}

variable "ecr_public_upstream_registry_url" {
  type        = string
  description = "The registry URL to cache (e.g., 'ghcr.io' for github)"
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

variable "cache_image_retention_days" {
  description = <<-EOT
    Days before the lifecycle policy expires an image cached by the
    pull-through cache rules.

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

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
