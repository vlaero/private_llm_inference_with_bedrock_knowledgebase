variable "project" {
  description = "Project name"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "aws_region" {
  description = "AWS Region"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID"
  type        = string
}

variable "subnet_ids" {
  description = "Subnet IDs where the ASG will launch instances"
  type        = list(string)
}

variable "security_group_id" {
  description = "Security Group ID for the Spot instances"
  type        = string
}

variable "desired_capacity" {
  description = "Desired number of instances"
  type        = number
  default     = 1
}

variable "min_size" {
  description = "Minimum number of instances"
  type        = number
  default     = 0
}

variable "max_size" {
  description = "Maximum number of instances"
  type        = number
  default     = 2
}

variable "use_spot" {
  description = "Whether the ASG should use Spot capacity. Declared for forward compatibility: the ASG's mixed_instances_policy currently always requests Spot (spot_allocation_strategy = price-capacity-optimized). Set to false once the ASG block conditionally omits mixed_instances_policy."
  type        = bool
  default     = true
}

variable "backup_bucket_name" {
  description = "Name of the S3 bucket for state backups"
  type        = string
}

variable "fqdn" {
  description = "Fully-qualified DNS name forwarded to userdata for A-record creation. Null when no private DNS zone is configured; userdata must tolerate null."
  type        = string
  default     = null
}

variable "route53_zone_arn" {
  description = "ARN of the private hosted zone. Scopes route53:ChangeResourceRecordSets and route53:GetHostedZone for the instance role. Null when no private DNS zone is configured, in which case the route53_update policy is not created and userdata is not expected to update DNS."
  type        = string
  default     = null
}

variable "route53_zone_id" {
  description = "ID of the private hosted zone, forwarded to userdata for A-record creation. Null when no private DNS zone is configured."
  type        = string
  default     = null
}

variable "key_name" {
  description = "SSH key pair name (optional)"
  type        = string
  default     = null
}

variable "llm_model" {
  description = "The LLM model to pull (e.g. qwen2.5-coder:7b)"
  type        = string
  default     = "llama3.2:3b"
}

variable "llm_framework" {
  description = "LLM backend to use: 'ollama' or 'vllm'"
  type        = string
  default     = "ollama"
}

variable "openclaw_temperature" {
  description = "Temperature setting for OpenClaw responses"
  type        = number
  default     = 0.2
}

variable "openclaw_max_tokens" {
  description = "Maximum tokens for OpenClaw responses"
  type        = number
  default     = 2048
}

variable "asg_instance_types" {
  type        = list(string)
  description = "Ordered list of instance types for the ASG to use. First entry is prioritized."
  default     = ["c8g.xlarge", "c6g.xlarge", "m6g.xlarge"]
}

variable "ami_name_filter" {
  type        = string
  description = "The name filter regex used to find the base AMI image."
  default     = "al2023-ami-2023.*-kernel-6.18-arm64"
}

variable "ami_architecture" {
  type        = string
  description = "The target CPU architecture filter for the AMI image (arm64 or x86_64)."
  default     = "arm64"
}

variable "os_volume_size" {
  type        = number
  description = "The size of the os volume in GB."
  default     = 40
}

variable "model_volume_size" {
  type        = number
  description = "The size of the dedicated models volume in GB."
  default     = 40
}
# Note: The high values for "model_volume_iops" and "model_volume_throughput" are temporary. Userdata script will reduce them after model caching
# to save costs using aws ec2 modify-volume.
variable "model_volume_iops" {
  type        = number
  description = "Baseline IOPS for the gp3 volume. AWS includes 3000 free."
  default     = 12000
}

variable "model_volume_throughput" {
  type        = number
  description = "Throughput in MiB/s for the gp3 volume. AWS includes 125 free."
  default     = 500
}

variable "vllm_quantization" {
  type        = string
  description = "quantization setting for the model. Note the awq is 4-bit, and is the most poplar setting. e.g. 'awq', 'awq_marlin', 'fp8', 'int8', or empty"
  default     = ""
}

variable "vllm_dtype" {
  type        = string
  description = "numerical precision used for model weights and computations."
  default     = "float16"
}

variable "vllm_kv_cache_dtype" {
  type        = string
  description = "the precision of the KV cache (the memory that stores attention keys and values during generation). This can significantly impact VRAM usage and generation speed."
  default     = "auto"
}

variable "vllm_enforce_eager" {
  type        = bool
  description = "Disables CUDA Graphs (which vLLM uses by default for higher throughput)."
  default     = false
}

variable "tensor_parallel_override" {
  type        = string
  description = "Override value for neuron tensor process. Used to override the autodetected setting on a larger instance when the model is to be compiled for running on a smaller instance."
  default     = "none"
}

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
  description = "The prefix for the pull-through cache rule (e.g., 'ecr-public')"
  default     = "ecr-public"
}

variable "ecr_public_upstream_registry_url" {
  type        = string
  description = "The registry URL to cache (e.g., 'public.ecr.aws' for ECR Public)"
  default     = "public.ecr.aws"
}

variable "dockerhub_ecr_repository_url" {
  type        = string
  description = "The dockerhub repository url"
}

variable "github_ecr_repository_url" {
  type        = string
  description = "The github repository url"
}

variable "ecr_public_ecr_repository_url" {
  type        = string
  description = "The ecr public repository url"
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
