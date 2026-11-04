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
  description = "Private subnet IDs"
  type        = list(string)
}

variable "private_route_table_ids" {
  description = "Private route table IDs"
  type        = list(string)
}

# VPC Endpoint toggles
variable "enable_s3_endpoint" {
  description = "Enable S3 Gateway Endpoint"
  type        = bool
  default     = true
}

variable "enable_ecr_endpoint" {
  description = "Enable ECR API + DKR Interface Endpoints"
  type        = bool
  default     = false
}

variable "enable_ssm_endpoint" {
  description = "Enable SSM and SSMMessages endpoints"
  type        = bool
  default     = false
}

variable "enable_logs_endpoint" {
  description = "Enable CloudWatch Logs endpoint"
  type        = bool
  default     = false
}

variable "enable_ecs_endpoint" {
  description = "Enable ECS and ECS-Agent endpoints"
  type        = bool
  default     = false
}

variable "enable_ec2_endpoint" {
  description = "Enable EC2 and EC2Messages endpoints"
  type        = bool
  default     = false
}

variable "enable_kms_endpoint" {
  description = "Enable KMS endpoint"
  type        = bool
  default     = false
}

variable "enable_secretsmanager_endpoint" {
  description = "Enable Secrets Manager endpoint"
  type        = bool
  default     = false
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
