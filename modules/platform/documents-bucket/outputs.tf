output "bucket_arn" {
  description = "ARN of the documents bucket. Pass to modules/aurora-postgres-bedrock-knowledge-base as data_source_bucket_arn."
  value       = aws_s3_bucket.documents.arn
}

output "bucket_id" {
  description = "Name of the documents bucket. Upload source documents here before running the first ingestion job."
  value       = aws_s3_bucket.documents.id
}
