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
  default     = ""
  description = "Prefix that contains the PDFs. The empty string matches every key at the bucket root: S3 object keys never begin with a leading slash, so a default of \"/\" would match nothing and the EventBridge rule would never fire."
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
  description = "S3 URI of the JSONL golden dataset (e.g. s3://bucket/key.jsonl). The evaluation Lambda reads it via s3:GetObject; the IAM policy is scoped to this exact object, so changing the URI changes the granted permissions."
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
  description = "Key prefix for evaluation results. Should match the folder object created in the results bucket (e.g. evaluation-results/)."
  default     = "evaluation-results/"
}

variable "evaluation_model_id" {
  type        = string
  description = "Foundation model used by RetrieveAndGenerate. Either a bare model ID (e.g. amazon.nova-lite-v1:0) or a full ARN, including cross-region inference-profile ARNs (arn:aws:bedrock:<region>:<account>:inference-profile/<id>). A bare ID is expanded to arn:aws:bedrock:<region>::foundation-model/<id>; a value starting with arn: is used as-is."

  validation {
    condition     = length(trimspace(var.evaluation_model_id)) > 0
    error_message = "evaluation_model_id must not be empty."
  }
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
