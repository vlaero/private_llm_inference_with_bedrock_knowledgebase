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
  description = <<-EOT
    Prefix that contains the corpus. The empty string matches every key at the
    bucket root: S3 object keys never begin with a leading slash, so a default
    of "/" would match nothing and the EventBridge rule would never fire.

    This value governs two things at once, which is deliberate:

      1. The EventBridge key filter -- WHICH uploads trigger an ingest.
      2. The knowledge base data source's inclusion_prefixes, derived from the
         same root variable and passed to the Aurora module -- WHAT gets
         embedded.

    They are kept in step by construction because a mismatch is silent: an
    object inside the data-source scope but outside the trigger prefix is
    ingested, just not until something else triggers a run; an object inside
    the trigger prefix but outside the data-source scope triggers a job that
    finds nothing.

    Keep the evaluation dataset OUTSIDE this prefix when both live in the same
    bucket. Inclusion prefixes are an allow-list with no deny form, so a
    dataset under the corpus prefix would be embedded and become retrievable,
    turning the evaluation into a self-fulfilling benchmark. The plan-time
    guard in main.tf rejects that combination.
  EOT

  validation {
    # A bare "documents" would also match "documents-archive/", which is a
    # different dataset -- the kind of silent over-inclusion that is only
    # noticed when a stray document shows up in retrieval results.
    condition     = var.ingestion_prefix == "" || endswith(var.ingestion_prefix, "/")
    error_message = "ingestion_prefix must be empty or end with \"/\" (e.g. \"documents/\"). A bare \"documents\" would also match \"documents-archive/\"."
  }
}

variable "enable_s3_trigger" {
  type        = bool
  default     = true
}

variable "ingestion_key_suffixes" {
  type        = list(string)
  default     = []
  description = <<-EOT
    Key suffixes the EventBridge rule matches in ADDITION to the prefix.

    Empty (the default) means no suffix filter, so any object created under
    ingestion_prefix triggers a job. That is the general case now that the
    corpus is not PDF-only; set [".pdf"] only if you want non-PDF uploads to
    stop triggering a run.

    This is a SCHEDULING filter, not a scope control. StartIngestionJob always
    re-syncs the whole data source regardless of what triggered it, so an
    object that does not match this list is still ingested -- it simply waits
    for the next matching upload. Scope is governed by the data source's
    inclusion_prefixes (derived from ingestion_prefix), not by this list.
  EOT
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
  description = "S3 URI of the JSONL golden dataset (e.g. s3://bucket/key.jsonl). The evaluation Lambda reads it via s3:GetObject; the IAM policy is scoped to this exact object, so changing the URI changes the granted permissions. Must NOT be inside the ingestion scope -- see the precondition on terraform_data.validate_golden_dataset_separation in main.tf."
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
  description = <<-EOT
    Model used by RetrieveAndGenerate.

    Three accepted forms, all resolved by local.evaluation_model_arn:

      1. A bare foundation-model ID, e.g. "amazon.titan-text-express-v1".
         Expanded to arn:aws:bedrock:<region>::foundation-model/<id>.

      2. A cross-region inference-profile ID, prefixed us./eu./apac./us-gov.,
         e.g. "apac.amazon.nova-lite-v1:0". Expanded to
         arn:aws:bedrock:<region>:<account>:inference-profile/<id>.

      3. A full ARN, passed through unchanged. Use this for an application
         inference profile, whose ID does not carry the geographic prefix.

    Form 2 is required for any model that cannot be invoked with on-demand
    throughput in this region. Nova models in ap-northeast-2 are an example:
    form 1 produces

      ValidationException: Invocation of model ID amazon.nova-lite-v1:0 with
      on-demand throughput isn't supported. Retry your request with the ID or
      ARN of an inference profile that contains this model.

    Per-item failures do not fail the execution -- the handler catches them --
    so a wrong form here shows up as aggregate.failed in the report, not as a
    failed Step Functions run.
  EOT

  validation {
    condition     = length(trimspace(var.evaluation_model_id)) > 0
    error_message = "evaluation_model_id must not be empty."
  }
}

variable "evaluation_number_of_results" {
  type        = number
  default     = 5
  description = <<-EOT
    Chunks RetrieveAndGenerate may ground each answer in.

    Recorded in every report's metadata because it is part of the measurement
    conditions: changing it moves citation_count and avg_token_overlap, so two
    reports at different values are not comparable.

    Larger values cost more input tokens per question and lengthen the run. At
    ~1.75 s per question for 20 questions there is ample headroom under the
    900 s Lambda timeout, but the timeout is the constraint to watch as the
    dataset grows.
  EOT

  validation {
    condition     = var.evaluation_number_of_results >= 1 && var.evaluation_number_of_results <= 25
    error_message = "evaluation_number_of_results must be between 1 and 25. More chunks cost more tokens per question and lengthen the run against the 900 s Lambda timeout."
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

variable "alarm_sns_topic_arns" {
  type        = list(string)
  default     = []
  description = <<-EOT
    SNS topics notified when a pipeline execution fails or the ingestion
    dead-letter queue is non-empty.

    Empty (the default, and sufficient for a dev environment) still creates
    both alarms. They enter ALARM state and are visible in describe-alarms and
    the console -- which is how the three SQLState 42703 ingestion failures
    would have been noticed without a manual investigation. Nothing is
    notified until a topic is supplied.

    This module does not create the topic: creating it plus a confirmed
    subscription is not something a module should do on the operator's behalf.
    Any topic supplied must permit cloudwatch.amazonaws.com to sns:Publish, or
    the alarm still fires but the notification is dropped.
  EOT
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
