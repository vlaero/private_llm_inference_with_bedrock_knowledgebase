output "bucket_arn" {
  description = "ARN of the evaluation-results bucket. Pass to modules/rag-pipeline as results_bucket_arn."
  value       = aws_s3_bucket.evaluation-results.arn
}

output "bucket_id" {
  description = "Name of the evaluation-results bucket. This is what the evaluation Lambda needs as the S3 PutObject Bucket argument."
  value       = aws_s3_bucket.evaluation-results.id
}
