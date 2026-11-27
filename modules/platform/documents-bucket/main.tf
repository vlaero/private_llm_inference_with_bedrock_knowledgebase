# platform/documents-bucket/main.tf
#
# S3 bucket holding the source documents for a Bedrock Knowledge Base.
#
# Deliberately separate from the knowledge base module. The corpus and the
# vector store have very different durability requirements: rebuilding the
# Aurora cluster (engine upgrade, vector dimension migration, AZ change) must
# never risk the documents. Vectors are recomputable from documents;
# documents usually are not.
#
# This module knows nothing about Bedrock. The data source resource lives in
# modules/aurora-postgres-bedrock-knowledge-base, which receives this
# bucket's ARN as an input.
#
# No bucket policy is attached. Access is granted to the Bedrock execution
# role via its own IAM policy, scoped to this bucket's ARN.

data "aws_caller_identity" "current" {}

resource "aws_s3_bucket" "documents" {
  bucket = "${var.project}-${var.environment}-documents-${var.aws_region}-${data.aws_caller_identity.current.account_id}"

  tags = merge(var.tags, {
    Purpose = "Bedrock Knowledge Base source documents"
  })
}

resource "aws_s3_bucket_public_access_block" "documents" {
  bucket = aws_s3_bucket.documents.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "documents" {
  bucket = aws_s3_bucket.documents.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "documents" {
  bucket = aws_s3_bucket.documents.id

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
resource "aws_s3_bucket_notification" "documents" {
  bucket = aws_s3_bucket.documents.id

  eventbridge = true
}
