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

resource "aws_s3_bucket" "evaluation-results" {
  bucket = "${var.project}-${var.environment}-evaluation-results-${var.aws_region}-${data.aws_caller_identity.current.account_id}"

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
