variable "aws_region" {
  description = "AWS Region"
  type        = string
}

variable "ingestion_bucket_name" {
  type        = string
  description = "S3 bucket used as the Bedrock Knowledge Base data source"
}

variable "ingestion_prefix" {
  type        = string
  default     = "/"
  description = "Prefix that contains the PDFs"
}

variable "state_machine_arn" {
  type        = string
  description = "ARN of the Step Functions state machine that runs ingest + evaluate"
}

variable "enable_s3_trigger" {
  type        = bool
  default     = true
}

variable "batching_window_seconds" {
  type        = number
  default     = 180   # 3 minutes – adjust as needed
}

variable "lambda_batch_size" {
  type        = number
  default     = 100
}

variable "name_prefix" {
  type        = string
  default     = "rag"
}

variable "golden_dataset_s3_uri" {
  type        = string
}

variable "knowledge_base_id" {
  type        = string
}

# The identifier of the data source that belongs to your Bedrock Knowledge Base
variable "data_source_id" {
  type        = string
}

variable "results_bucket_arn" {
  type        = string
  description = "ARN of the bucket where evaluation results are written"
}

variable "results_prefix" {
  type        = string
  description = "Key prefix for evaluation results (e.g. evaluations/)"
  default     = "evaluations/"
}

variable "evaluation_model_id" {
  type        = string
  description = "Foundation model ID used by RetrieveAndGenerate (e.g. amazon.nova-lite-v1:0 or anthropic.claude-...)"
}

variable "vpc_subnet_ids" {
  type        = list(string)
  description = "Private subnet IDs for the evaluation Lambda"
}

variable "vpc_security_group_ids" {
  type        = list(string)
  description = "Security group IDs for the evaluation Lambda"
}

variable "vpc_id" {
  type        = string
  description = "VPC ID for the evaluation Lambda"
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}

