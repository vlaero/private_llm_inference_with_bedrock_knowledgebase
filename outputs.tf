# modules/platform/audit-log/outputs.tf

output "bucket_id" {
  description = "Name of the audit-log bucket. Useful for lifecycle inspection and for scoping a later read-only grant."
  value       = aws_s3_bucket.audit.id
}

output "bucket_arn" {
  description = "ARN of the audit-log bucket."
  value       = aws_s3_bucket.audit.arn
}

output "delivery_stream_arn" {
  description = <<-EOT
    ARN of the Firehose delivery stream.

    This is the resource the LLM proxy's task role must be granted
    firehose:PutRecord and firehose:PutRecordBatch on. The module does not
    create that grant, because the producing role belongs to the proxy, not
    to this module -- same pattern as bedrock:ApplyGuardrail in
    modules/aws_bedrock_guardrail.
  EOT
  value = aws_kinesis_firehose_delivery_stream.audit.arn
}

output "delivery_stream_name" {
  description = "Name of the Firehose delivery stream. Convenient for `aws firehose put-record --delivery-stream-name` during testing and for CloudWatch metric dimensions."
  value       = aws_kinesis_firehose_delivery_stream.audit.name
}

output "firehose_role_arn" {
  description = "ARN of the role Firehose assumes to write into the bucket. Exported for troubleshooting: a delivery failure in the log group is almost always a policy on this role rather than on the producer."
  value       = aws_iam_role.firehose.arn
}

output "delivered_prefix" {
  description = "S3 key prefix delivered records land under, with the Firehose timestamp placeholders rendered at delivery time."
  value       = local.delivered_prefix
}

output "error_output_prefix" {
  description = "S3 key prefix for records Firehose could not deliver. A non-empty area here means the producer is sending something S3 rejects -- wrong content type, exceeding the record size limit, or a bucket-policy change."
  value       = local.error_output_prefix
}
