resource "aws_s3_bucket" "spot_backup" {
  bucket = "${var.project}-${var.environment}-spot-backups-${var.aws_region}-${data.aws_caller_identity.current.account_id}"

  tags = merge(var.tags, {
    Purpose     = "Spot Instance State Backup"
    ManagedBy   = "Terraform"
    Environment = var.environment
  })
}

resource "aws_s3_bucket_versioning" "spot_backup" {
  bucket = aws_s3_bucket.spot_backup.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "spot_backup" {
  bucket = aws_s3_bucket.spot_backup.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

  # Suppress permanent diff caused by AWS provider
  lifecycle {
    ignore_changes = [rule]
  }
}

resource "aws_s3_bucket_public_access_block" "spot_backup" {
  bucket = aws_s3_bucket.spot_backup.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_caller_identity" "current" {}

output "bucket_name" {
  value = aws_s3_bucket.spot_backup.id
}

output "bucket_arn" {
  value = aws_s3_bucket.spot_backup.arn
}
