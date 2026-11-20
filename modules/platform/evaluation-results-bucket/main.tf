# platform/evaluation-results-bucket/main.tf
#
# S3 bucket holding the evaluation results for the Bedrock Knowledge Base.
#
# This module knows nothing about Bedrock. The evaluation resources live in
# modules/rag-pipeline, which receives this
# bucket's ARN as an input.
#
# No bucket policy is attached. Access is granted to the evaluation workflow via its own IAM policy, scoped to this bucket's ARN.

data "aws_caller_identity" "current" {}

locals {
  # S3 caps bucket names at 63 characters. The literal form
  # <project>-<environment>-evaluation-results-<region>-<account> is 64 for
  # project=myapp, environment=dyn-dev, region=ap-northeast-2, so the name is
  # assembled from a compacted, length-bounded prefix plus a short hash.
  #
  # The hash is what keeps this correct rather than merely shorter.
  # Truncation alone can make two deployments agree on a name — same account
  # and region, project or environment differing only past the truncation
  # point — and because S3 names are globally unique, the second deployment
  # gets BucketAlreadyExists for a bucket it cannot see. Hashing the
  # untruncated identity removes that: different inputs, different suffix.
  #
  # md5() of a fixed string is stable across applies and machines, so the
  # name does not drift and the bucket is not replaced on later plans.
  name_hash = substr(md5(join("/", [
    var.project,
    var.environment,
    var.aws_region,
    data.aws_caller_identity.current.account_id,
  ])), 0, 8)

  # 63 - 1 separator - 8 hash = 54 characters available before the hash, so
  # substr can never push the total over the limit. lower() because S3 rejects
  # uppercase, and trimsuffix so a truncation landing on a separator does not
  # emit a double hyphen.
  name_prefix = substr(lower(
    "${var.project}-${var.environment}-eval-${var.aws_region}"
  ), 0, 54)

  bucket_name = "${trimsuffix(local.name_prefix, "-")}-${local.name_hash}"
}

resource "aws_s3_bucket" "evaluation-results" {
  bucket = local.bucket_name

  tags = merge(var.tags, {
    Purpose = "Bedrock Knowledge Base evaluation results"
  })
}

resource "aws_s3_bucket_public_access_block" "evaluation-results" {
  bucket = aws_s3_bucket.evaluation-results.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "evaluation-results" {
  bucket = aws_s3_bucket.evaluation-results.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "evaluation-results" {
  bucket = aws_s3_bucket.evaluation-results.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

  # Matches the userdata and model-cache buckets: suppresses the permanent
  # diff the AWS provider produces for this resource.
  lifecycle {
    ignore_changes = [rule]
  }
}

# Enable EventBridge notifications for this bucket
resource "aws_s3_bucket_notification" "evaluation-results" {
  bucket = aws_s3_bucket.evaluation-results.id

  eventbridge = true
}

# Create a root-level folder
resource "aws_s3_object" "folder_evaluation-results" {
  bucket = aws_s3_bucket.evaluation-results.id
  key    = "evaluation-results/"
}
