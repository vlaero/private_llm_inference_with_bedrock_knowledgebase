# platform/audit-log/main.tf
#
# Sanitised prompt/response audit log:
#
#   producer (LLM proxy) --firehose:PutRecord--> delivery stream --GZIP--> S3
#
# SANITISATION IS THE CALLER'S RESPONSIBILITY. This module stores what it is
# given and applies no filtering. The proxy must run each prompt and response
# through the guardrail module (modules/aws_bedrock_guardrail) BEFORE putting
# the record on the stream, or the "sanitised" qualifier is false and the
# bucket holds raw user content under an audit-friendly-looking name.
#
# INPUT FORMAT: newline-delimited JSON. Each PutRecord record body is written
# verbatim; PutRecordBatch adds a newline between records. A record body that
# contains a raw newline splits into two malformed JSON lines in the delivered
# object, so the producer should serialise with json.dumps, which escapes them.
#
# NO TRANSFORMATION LAMBDA. Records are delivered exactly as produced. That is
# deliberate: attaching processing_configuration would put a second function
# in the write path, and a failure there lands in the error prefix AFTER
# Firehose has acknowledged the record -- the producer sees success while the
# record quietly accumulates as failed. Keeping the path synchronous-to-S3 is
# what makes "acknowledged" mean "durable".

data "aws_caller_identity" "current" {}

locals {
  # S3 caps bucket names at 63 characters. A long project/environment pair
  # would overflow the literal form, so a compacted prefix plus a short hash
  # guarantees uniqueness and length in one step. Same reasoning as
  # modules/platform/evaluation-results-bucket.
  #
  # "audit-log" is mixed into the hash input so this bucket cannot collide
  # with any other module computing a hash from the same four values.
  name_hash = substr(md5(join("/", [
    var.project,
    var.environment,
    var.aws_region,
    data.aws_caller_identity.current.account_id,
    "audit-log",
  ])), 0, 8)

  name_prefix = substr(lower(
    "${var.project}-${var.environment}-audit-${var.aws_region}"
  ), 0, 54)

  bucket_name = "${trimsuffix(local.name_prefix, "-")}-${local.name_hash}"

  # Firehose delivery stream names cap at 64 characters and accept a narrower
  # character set than S3. substr is defensive: the literal form is short for
  # the expected inputs, but a caller with a long project name should fail
  # with a truncation rather than an opaque API error.
  delivery_stream_name = substr(
    lower("${var.project}-${var.environment}-llm-audit"),
    0, 64,
  )

  # Delivered and error records share a year=/month=/day= tree so an operator
  # listing by date sees both without two different prefixes to remember.
  # These are the Firehose timestamp placeholders, not Terraform
  # interpolation: "!{" is not "${".
  delivered_prefix = "records/year=!{timestamp:yyyy}/month=!{timestamp:MM}/day=!{timestamp:dd}/hour=!{timestamp:HH}/"

  error_output_prefix = "errors/year=!{timestamp:yyyy}/month=!{timestamp:MM}/day=!{timestamp:dd}/!{firehose:error-output-type}/"
}

# ---------------------------------------------------------------------------
# Bucket
# ---------------------------------------------------------------------------

# force_destroy is deliberately NOT set. The bucket accumulates audit records,
# so tofu destroy on a populated bucket fails with a clear error instead of
# silently erasing the audit trail -- the same guard the documents and
# evaluation-results buckets rely on. Emptying it is an explicit step.
resource "aws_s3_bucket" "audit" {
  bucket = local.bucket_name

  tags = merge(var.tags, {
    Purpose = "Sanitised LLM prompt/response audit log"
  })
}

resource "aws_s3_bucket_public_access_block" "audit" {
  bucket = aws_s3_bucket.audit.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "audit" {
  bucket = aws_s3_bucket.audit.id

  # Versioning is what makes a mistaken lifecycle rule recoverable: without
  # it, a misconfigured expiration deletes records permanently and there is
  # nothing to restore. Firehose writes new objects on each flush rather than
  # overwriting a key, so versioning does not multiply objects in normal
  # operation -- only deletions and lifecycle actions create noncurrent
  # versions, and those are in turn expired below.
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id

  rule {
    apply_server_side_encryption_by_default {
      # kms_master_key_id is only meaningful for aws:kms, and passing it
      # alongside AES256 is a validation error rather than an ignored
      # argument -- so the algorithm and the key move together.
      sse_algorithm     = var.kms_key_arn == null ? "AES256" : "aws:kms"
      kms_master_key_id = var.kms_key_arn
    }
  }

  # Same suppression as the other buckets in this repo: the AWS provider
  # re-plans this resource on every apply otherwise.
  lifecycle {
    ignore_changes = [rule]
  }
}

# Retention. Counted rather than an empty-rule list, because a lifecycle
# configuration with no rule is rejected: setting retention_days = null must
# remove the resource, not emit a rule that does nothing.
resource "aws_s3_bucket_lifecycle_configuration" "audit" {
  count = var.retention_days == null ? 0 : 1

  bucket = aws_s3_bucket.audit.id

  rule {
    id     = "expire-audit-records"
    status = "Enabled"

    # An empty filter is required when neither prefix nor tag filtering is
    # used; omitting it is a provider validation error.
    filter {}

    expiration {
      days = var.retention_days
    }

    # Versioning is enabled above, so noncurrent versions must expire too.
    # Without this the bucket grows forever even though live objects expire.
    # 30 days is a fixed "recoverable after accidental deletion" window,
    # independent of retention_days, so a short retention does not also mean
    # an unrecoverable deletion.
    noncurrent_version_expiration {
      noncurrent_days = 30
    }

    # Orphaned multipart uploads from an interrupted Firehose flush are
    # invisible to ListObjects but bill as storage forever.
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# ---------------------------------------------------------------------------
# Firehose IAM
# ---------------------------------------------------------------------------

resource "aws_iam_role" "firehose" {
  name = substr("${local.delivery_stream_name}-role", 0, 64)

  # aws:SourceAccount constrains the trust policy so another account cannot
  # create a delivery stream that assumes this role by naming it. The
  # confused-deputy path here would be writing into someone else's audit
  # bucket.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "firehose.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = data.aws_caller_identity.current.account_id
        }
      }
    }]
  })

  tags = var.tags
}

resource "aws_cloudwatch_log_group" "firehose" {
  name              = "/aws/kinesisfirehose/${local.delivery_stream_name}"
  retention_in_days = var.log_retention_days

  tags = var.tags
}

resource "aws_iam_role_policy" "firehose" {
  name = "audit-log-firehose-policy"
  role = aws_iam_role.firehose.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          # Scoped to this bucket and its objects, not to "*". The S3
          # sub-resource actions that Firehose needs beyond PutObject
          # (GetBucketLocation, ListBucketMultipartUploads, and the
          # multipart actions) apply to the bucket ARN while PutObject
          # applies to object ARNs, so both are listed.
          Sid    = "WriteAuditObjects"
          Effect = "Allow"
          Action = [
            "s3:AbortMultipartUpload",
            "s3:GetBucketLocation",
            "s3:ListBucket",
            "s3:ListBucketMultipartUploads",
            "s3:PutObject",
          ]
          Resource = [
            aws_s3_bucket.audit.arn,
            "${aws_s3_bucket.audit.arn}/*",
          ]
        },
        {
          Sid    = "WriteFirehoseLogs"
          Effect = "Allow"
          Action = [
            "logs:CreateLogStream",
            "logs:PutLogEvents",
          ]
          Resource = ["${aws_cloudwatch_log_group.firehose.arn}:*"]
        },
      ],
      # Only appended when a customer-managed key is supplied: granting kms
      # actions on a null key ARN would fail the policy create, and granting
      # them broadly on the AWS-owned key is neither possible nor needed.
      var.kms_key_arn == null ? [] : [
        {
          Sid    = "UseAuditKmsKey"
          Effect = "Allow"
          Action = [
            "kms:Decrypt",
            "kms:GenerateDataKey",
          ]
          Resource = [var.kms_key_arn]
        },
      ],
    )
  })
}

# ---------------------------------------------------------------------------
# Delivery stream
# ---------------------------------------------------------------------------

resource "aws_kinesis_firehose_delivery_stream" "audit" {
  name        = local.delivery_stream_name
  destination = "extended_s3"

  # No kinesis_source_configuration: this is a Direct Put stream, which is
  # the right shape for a Lambda producer pushing a few records per request.
  # A Kinesis Streams source would add a shard minimum and a second IAM
  # grant for no throughput benefit at this volume.

  extended_s3_configuration {
    role_arn   = aws_iam_role.firehose.arn
    bucket_arn = aws_s3_bucket.audit.arn

    prefix              = local.delivered_prefix
    error_output_prefix = local.error_output_prefix

    # Audit records are JSON log lines and compress roughly 10x. UNCOMPRESSED
    # would make any later read (and therefore any investigation) that much
    # slower and more expensive for the same content.
    compression_format = "GZIP"

    # Buffering is two flat arguments on extended_s3_configuration, not a
    # buffering_hints block: the provider flattens the API's BufferingHints
    # structure into buffering_interval / buffering_size.
    # buffering_interval is 0-900 seconds, buffering_size 1-128 MB.
    buffering_interval = var.buffer_interval_seconds
    buffering_size     = var.buffer_size_mbs

    cloudwatch_logging_options {
      enabled         = true
      log_group_name  = aws_cloudwatch_log_group.firehose.name
      log_stream_name = "DestinationDelivery"
    }

    # Neither processing_configuration nor data_format_conversion_configuration
    # is set, for the reasons in the file header: no Lambda in the delivery
    # path, and the producer owns its own JSON schema.
  }

  # Stream-level encryption, which is a TOP-LEVEL block on this resource
  # rather than a child of extended_s3_configuration. The provider separates
  # the delivery stream's own ServerSideEncryption setting (here) from
  # encryption of the delivered S3 objects (the bucket's default encryption,
  # which this module sets from the same var.kms_key_arn).
  #
  # When null the block is omitted and Firehose uses an AWS-owned CMK, which
  # still encrypts at rest -- the difference is key custody and the CloudTrail
  # audit trail, not whether encryption happens.
  dynamic "server_side_encryption" {
    for_each = var.kms_key_arn == null ? [] : [1]
    content {
      enabled  = true
      key_type = "CUSTOMER_MANAGED_CMK"
      key_arn  = var.kms_key_arn
    }
  }

  tags = merge(var.tags, {
    Purpose = "Sanitised LLM prompt/response audit log"
  })

  depends_on = [
    aws_iam_role_policy.firehose,
    aws_cloudwatch_log_group.firehose,
  ]
}

# ---------------------------------------------------------------------------
# Delivery alarm
# ---------------------------------------------------------------------------
#
# Detects the half of the audit path this module can see: Firehose accepted the
# record and then failed to put it to S3. The causes are all bucket-side -- a
# changed bucket policy, a deleted bucket, a denied customer-managed KMS key,
# a lifecycle rule deleting the destination prefix.
#
# The other half -- the producer never reaching Firehose at all -- cannot be
# detected here, because a record that is never sent moves no metric in this
# namespace. That one is watched in
# modules/workloads/litellm-gateway/audit-alarms.tf.
#
# WHY Minimum AND A THRESHOLD OF 1
#
# DeliveryToS3.Success is reported per minute as 1 when every record in that
# minute was delivered and 0 when one or more was not. It is not a percentage
# and it is not a count, so:
#
#   Maximum < 1   would only fire if EVERY datapoint in the window were 0,
#                 i.e. five consecutive failing minutes. A single losing
#                 minute inside an otherwise healthy window would be missed.
#   Average < 1   would fire correctly but the value carries no information
#                 about how many records were affected.
#   Minimum < 1   fires if ANY minute in the window reported a failure, which
#                 is the intended sensitivity for an audit trail.
#
# period 300 aggregates five 1-minute datapoints, so the minimum covers the
# whole window rather than a single sample.
resource "aws_cloudwatch_metric_alarm" "delivery_unsuccessful" {
  alarm_name        = "${local.delivery_stream_name}-delivery-unsuccessful"
  alarm_description = "Firehose failed to deliver at least one audit record to S3. The record has NOT been lost silently: it is either retried or written under the errors/ prefix, where the error-type sub-prefix names the cause. Check the delivery stream's log group /aws/kinesisfirehose/${local.delivery_stream_name} and the bucket policy or KMS grant on ${local.bucket_name}."

  namespace   = "AWS/Firehose"
  metric_name = "DeliveryToS3.Success"

  dimensions = {
    DeliveryStreamName = local.delivery_stream_name
  }

  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "LessThanThreshold"

  # A stream with no traffic emits no datapoints. That is the healthy idle
  # case, not a failure, and treating it as breaching would leave the alarm in
  # ALARM for every quiet period.
  treat_missing_data = "notBreaching"

  alarm_actions = var.alarm_sns_topic_arns
  ok_actions    = var.alarm_sns_topic_arns

  tags = var.tags
}
