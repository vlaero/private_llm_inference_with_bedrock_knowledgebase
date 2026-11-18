output "state_machine_arn" {
  description = "ARN of the ingest + evaluate Step Functions state machine."
  value       = aws_sfn_state_machine.ingest_evaluate.arn
}

output "evaluation_lambda_arn" {
  description = "ARN of the evaluation Lambda. Useful for direct invocation when re-evaluating against an existing ingestion job."
  value       = aws_lambda_function.evaluate.arn
}

output "evaluation_lambda_name" {
  description = "Name of the evaluation Lambda, for `aws lambda invoke` and log lookup."
  value       = aws_lambda_function.evaluate.function_name
}

output "start_pipeline_lambda_name" {
  description = "Name of the S3 -> Step Functions trigger Lambda."
  value       = aws_lambda_function.start_pipeline.function_name
}

output "sqs_queue_arn" {
  description = "ARN of the ingestion-events buffer queue."
  value       = aws_sqs_queue.ingestion_events.arn
}

output "sqs_queue_url" {
  description = "URL of the ingestion-events buffer queue, for replaying a batch or debugging."
  value       = aws_sqs_queue.ingestion_events.url
}
