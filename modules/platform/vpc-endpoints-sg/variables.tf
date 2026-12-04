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

variable "source_security_group_ids" {
  description = <<-EOT
    Security group IDs of every workload permitted to reach the VPC
    endpoints over HTTPS. Each id becomes one ingress rule on the endpoint
    security group.

    Every workload that must reach the interface endpoints registers its own
    security group here. A group omitted from this list has its endpoint
    traffic silently dropped, which presents as an IAM denial rather than a
    network one.

    The root currently registers two: sg_app (the inference instances and the
    evaluate Lambda) and the LiteLLM proxy's task security group. The Aurora
    group is deliberately NOT registered -- Bedrock reaches the cluster
    AWS-side through the RDS Data API, so the database has no endpoint traffic
    of its own.

    Duplicates are rejected.
  EOT
  type        = list(string)
  default     = []
}

variable "endpoint_port" {
  description = "TCP port the interface endpoints accept traffic on. 443 for standard HTTPS endpoints."
  type        = number
  default     = 443
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
