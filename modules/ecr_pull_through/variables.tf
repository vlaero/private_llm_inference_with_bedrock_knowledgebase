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

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
