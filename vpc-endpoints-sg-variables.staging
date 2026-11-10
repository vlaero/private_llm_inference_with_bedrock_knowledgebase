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

    Start with the LLM workload's app SG; append the database workload's SG
    when that module exists. Duplicates are rejected.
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
