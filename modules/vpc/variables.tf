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

variable "vpc_cidr" {
  description = "VPC CIDR"
  type        = string
}

variable "azs" {
  description = "Availability Zones"
  type        = list(string)

  validation {
    condition     = length(var.azs) >= 1
    error_message = "azs must contain at least one Availability Zone."
  }
}

variable "public_subnets" {
  description = "Public subnet CIDRs"
  type        = list(string)
}

variable "private_app_subnets" {
  description = "Private app subnet CIDRs"
  type        = list(string)
}

variable "private_db_subnets" {
  description = "Private DB subnet CIDRs"
  type        = list(string)
}

variable "enable_nat_gateway" {
  type    = bool
  default = true
}

variable "single_nat_gateway" {
  description = "Use a single NAT Gateway for all private subnets. Mutually exclusive with one_nat_gateway_per_az."
  type        = bool
  default     = true

  validation {
    condition     = !(var.single_nat_gateway && var.one_nat_gateway_per_az)
    error_message = "single_nat_gateway and one_nat_gateway_per_az are mutually exclusive; set at most one to true."
  }
}

variable "one_nat_gateway_per_az" {
  description = "Create one NAT Gateway per AZ. Mutually exclusive with single_nat_gateway."
  type        = bool
  default     = false
}

variable "reuse_nat_ips" {
  description = "Whether to reuse existing Elastic IPs for NAT Gateways"
  type        = bool
  default     = false
}

variable "external_nat_ip_ids" {
  description = "List of Elastic IP allocation IDs to reuse"
  type        = list(string)
  default     = []

  validation {
    condition = (
      !var.enable_nat_gateway
      || length(var.external_nat_ip_ids) == 0
      || length(var.external_nat_ip_ids) >= (var.single_nat_gateway ? 1 : length(var.azs))
    )
    error_message = "external_nat_ip_ids, if populated, must contain at least one allocation ID per NAT gateway (1 if single_nat_gateway is true, otherwise one per AZ)."
  }
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}

variable "use_az_count" {
  description = "If true, auto-select AZs based on az_count"
  type        = bool
  default     = false
}

variable "az_count" {
  description = "Number of Availability Zones to use"
  type        = number
  default     = 3
}

variable "enable_database_subnets" {
  description = "Whether to create database subnets and DB subnet group"
  type        = bool
  default     = false
}

variable "vpc_flow_logs_retention_in_days" {
  description = "Retention period for VPC Flow Logs in CloudWatch (in days)"
  type        = number
  default     = 30
}
