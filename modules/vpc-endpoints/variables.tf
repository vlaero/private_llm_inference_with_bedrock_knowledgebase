# vpc-endpoints/variables.tf

variable "project" {
  description = "Project name"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID"
  type        = string
}

variable "private_subnets" {
  description = "Private subnet IDs used for Interface endpoint ENIs"
  type        = list(string)
}

variable "private_route_table_ids" {
  description = "Private route table IDs used by Gateway endpoints"
  type        = list(string)
}

variable "endpoints" {
  description = <<-EOT
    Per-endpoint enable/disable overrides. Keys must match entries in the
    endpoint catalogue in modules/vpc-endpoints/main.tf.

    This is an override map, not a replacement: keys you do not mention fall
    back to the catalogue's default_enabled value. So
    { sts = true } enables STS and leaves every other endpoint at its
    default. Set a key to false to explicitly skip an endpoint that is
    enabled by default.

    Defaults: s3, ecr_api, ecr_dkr, ssm, ssmmessages, logs = true;
    everything else = false.
  EOT
  type        = map(bool)
  default     = {}
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}

variable "sg_endpoint_id" {
  description = "The dedicated Security Group ID to attach to the VPC Endpoints"
  type        = string
}
