# platform/audit-log/variables.tf
variable "project" {
  description = "Project name"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "aws_region" {
  description = "AWS Region. Also mixed into the bucket name hash, so two deployments of the same project/environment in different regions do not collide."
  type        = string
}

variable "buffer_interval_seconds" {
  description = <<-EOT
    How long Firehose buffers records before flushing to S3. AWS accepts 60
    to 900 seconds.

    This is the latency between a request being audited and the record being
    queryable in S3, not a durability window -- the record is durable in the
    Firehose buffer from the moment PutRecord succeeds. 60 is the right
    setting for investigation-after-incident use. Raising it reduces the
    number of small S3 objects, which matters only if the bucket is scanned
    frequently.
  EOT
  type        = number
  default     = 60

  validation {
    condition     = var.buffer_interval_seconds >= 60 && var.buffer_interval_seconds <= 900
    error_message = "buffer_interval_seconds must be between 60 and 900 (AWS limits for a Firehose delivery stream)."
  }
}

variable "buffer_size_mbs" {
  description = <<-EOT
    Buffer size in MiB before Firehose flushes to S3. AWS accepts 1 to 128.

    Whichever of this and buffer_interval_seconds trips first causes the
    flush. 5 MiB at typical audit-log volume means the interval almost always
    wins, so this is mainly a safety valve against writing one enormous
    object after a traffic spike.
  EOT
  type        = number
  default     = 5

  validation {
    condition     = var.buffer_size_mbs >= 1 && var.buffer_size_mbs <= 128
    error_message = "buffer_size_mbs must be between 1 and 128 (AWS limits for a Firehose delivery stream)."
  }
}

variable "retention_days" {
  description = <<-EOT
    Days before delivered audit records expire. Null disables the lifecycle
    rule entirely, for a deployment where retention is managed by a
    compliance tool with its own schedule.

    This is a cost control, not a compliance decision: choose it against
    whatever your audit requirement actually is, not against the default.
    Noncurrent object versions are expired separately at a fixed 30 days, so
    a short retention here does not also mean a deletion is unrecoverable.
  EOT
  type        = number
  default     = 90

  validation {
    condition     = var.retention_days == null || var.retention_days >= 1
    error_message = "retention_days must be null (no lifecycle rule) or at least 1."
  }
}

variable "kms_key_arn" {
  description = <<-EOT
    Optional customer-managed KMS key. Null uses AES256 at the bucket and an
    AWS-owned CMK for the Firehose buffer, which still encrypts at rest.

    Supplying a key changes two things at once:

      1. The bucket default encryption becomes aws:kms with this key, so
         every object Firehose writes is encrypted with it.
      2. The delivery stream's buffer is encrypted with the same key, and
         the Firehose role gains kms:Decrypt and kms:GenerateDataKey on it.

    The key's resource policy must also allow firehose.amazonaws.com to use
    it, or the stream create fails. This module does not modify the key
    policy: the key belongs to the account, not to this stack.

    A customer-managed key is what makes the audit store independently
    auditable and revocable: disabling the key makes existing records
    unreadable without deleting them, which is the correct response to a
    data-handling incident and is not possible with an AWS-owned key.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn == null || can(regex("^arn:aws[a-z-]*:kms:", var.kms_key_arn))
    error_message = "kms_key_arn, when set, must be a KMS key ARN."
  }
}

variable "log_retention_days" {
  description = "Retention for the Firehose delivery log group. These logs record delivery successes and failures, not the records themselves."
  type        = number
  default     = 14

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value CloudWatch Logs accepts: 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288 or 3653."
  }
}

variable "alarm_sns_topic_arns" {
  description = <<-EOT
    SNS topics notified when Firehose accepts a record and fails to deliver it
    to S3.

    Empty (the default) still creates the alarm: it enters ALARM state and is
    visible in describe-alarms and the console. Nothing is notified until a
    topic is supplied. Same convention as modules/rag-pipeline.

    This covers ONE of the two ways an audit record is lost. A record the
    producer never managed to send -- a denied firehose:PutRecord, a disabled
    kinesis_firehose endpoint -- never reaches Firehose, so no metric in this
    namespace moves for it. That failure is detected in
    modules/workloads/litellm-gateway/audit-alarms.tf, which watches the
    producer's log for its own "record dropped" line.

    Any topic supplied must permit cloudwatch.amazonaws.com to sns:Publish, or
    the alarm fires and the notification is dropped.
  EOT
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
