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
  description = "Availability Zones. At least two are required. Only consulted when use_az_count = false; otherwise the AZ list comes from the aws_availability_zones data source and is capped by az_count."
  type        = list(string)

  validation {
    # The use_az_count short-circuit is intentional: when true this variable is
    # never read, so failing on it would report an error about dead config.
    # az_count is validated separately and is what governs that path.
    condition     = var.use_az_count || length(var.azs) >= 2
    error_message = "At least two Availability Zones are required. The RAG Aurora cluster's DB subnet group must span two AZs, and the ECR interface endpoints need subnets in more than one AZ. Supply at least two entries in azs, or set use_az_count = true with az_count >= 2."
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
  description = "Number of Availability Zones to use, and the number of AZs actually deployed when use_az_count = true. Minimum 2."
  type        = number
  default     = 3

  validation {
    # final_azs is slice(azs, 0, min(az_count, length(azs))), so az_count = 1
    # truncates a three-AZ list to a single AZ and slips past an azs-only
    # check. On the use_az_count = true path this is the only thing governing
    # the count, so it has to carry the requirement on its own.
    condition     = var.az_count >= 2
    error_message = "az_count must be at least 2. The RAG Aurora cluster's DB subnet group has to span two AZs, and the ECR interface endpoints need subnets in more than one AZ to keep image pulls working through an AZ failure. Note this also caps the AZ list: final_azs is slice(azs, 0, min(az_count, length(azs))), so az_count = 1 collapses a three-AZ azs list to a single AZ."
  }
}

variable "enable_database_subnets" {
  description = <<-EOT
    Whether to create database subnets and a DB subnet group.

    Default false, which is right for this module taken alone: a VPC with no
    database tier needs neither, and creating them is pure overhead. The
    default is deliberately NOT true, because switching it would impose a
    database tier on every consumer of this module.

    The ROOT configuration of this stack always sets it to true, and a
    variable validation there enforces that: module.aurora_postgres_bedrock_
    knowledge_base is deployed into module.vpc.database_subnets, so setting it
    false at the root leaves the cluster's aws_db_subnet_group with no subnet
    to live in. That failure is an apply-time AWS error about subnet_ids
    length, which is why the root guard exists.

    Both prerequisites for the enabled case are checked at plan time by
    validate_db_subnets in main.tf, not left to apply:
      - at least two AZs, from azs / az_count
      - at least two CIDRs in private_db_subnets

    Note this flag is not what enforces the two-AZ rule; it only decides
    whether the database tier exists at all.
  EOT
  type        = bool
  default     = false
}

variable "vpc_flow_logs_retention_in_days" {
  description = "Retention period for VPC Flow Logs in CloudWatch (in days)"
  type        = number
  default     = 30
}
