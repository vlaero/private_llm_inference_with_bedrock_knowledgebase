variable "aws_region" {
  type        = string
  description = "The target AWS region for deployment"
  default     = "us-east-1"
}

variable "project" {
  type        = string
  description = "Project identifier used as the first component of every resource name. Combined with environment to keep names unique when several projects share an account and region."
}

variable "environment" {
  type        = string
  description = "Environment identifier used for naming resources (e.g., dev, prod, personal)"
  default     = "personal"
}

# --- Networking & Security Variables ---
variable "vpc_id" {
  type        = string
  description = "ID of your existing VPC where the Aurora cluster will be deployed"
}

variable "subnet_ids" {
  type        = list(string)
  description = "List of private subnet IDs from your existing VPC for the Aurora DB subnet group"
}

variable "allowed_security_group_ids" {
  type        = list(string)
  description = "List of application-tier security group IDs allowed to connect over port 5432"
  default     = []
}

variable "allowed_cidr_blocks" {
  type        = list(string)
  description = "List of CIDR blocks allowed to connect directly to Aurora (e.g., VPN or corporate ranges)"
  default     = []
}

# --- Database Customization Variables ---
variable "database_name" {
  type        = string
  description = "Name of the default database created inside the Aurora cluster"
  default     = "ragdb"
}

variable "master_username" {
  type        = string
  description = "Master username for the Aurora PostgreSQL cluster"
  default     = "dbadmin"
}

variable "min_capacity" {
  type        = number
  description = "Minimum ACUs (Aurora Capacity Units) for Serverless v2 scaling"
  default     = 0.5
}

variable "max_capacity" {
  type        = number
  description = "Maximum ACUs (Aurora Capacity Units) for Serverless v2 scaling"
  default     = 2.0
}

variable "engine_version" {
  type        = string
  description = "PostgreSQL engine version for the Aurora cluster. Must remain a string: as a number, a minor version such as 15.10 would be silently coerced to 15.1. Available versions are region-specific — this default is confirmed present in ap-southeast-4; verify for other regions with: aws rds describe-db-engine-versions --engine aurora-postgresql --region <region>"
  default     = "18.6"
}

# --- Bedrock Configuration Variable ---
variable "embedding_model_id" {
  type        = string
  description = "Bedrock foundation model ID for embeddings (dynamically bound to aws_region)"
  default     = "amazon.titan-embed-text-v2:0"
}

variable "tags" {
  type        = map(string)
  description = "Common tags applied to every resource in this module"
  default     = {}
}
