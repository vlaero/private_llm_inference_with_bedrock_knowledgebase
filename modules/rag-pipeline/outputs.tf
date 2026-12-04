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

# The dead-letter queue's two identifiers are exported for the same reason as
# the main queue's: inspecting or replaying a parked batch is an operator task
# that should not require `tofu state show`. The URL is what
# `aws sqs receive-message` and `aws sqs send-message` take, and the ARN is
# what a redrive or an IAM statement would reference.
output "sqs_dlq_arn" {
  description = "ARN of the ingestion dead-letter queue. Messages land here after the start Lambda fails three times on a batch."
  value       = aws_sqs_queue.ingestion_events_dlq.arn
}

output "sqs_dlq_url" {
  description = "URL of the ingestion dead-letter queue, for `aws sqs receive-message` (inspect) and `aws sqs send-message` (replay after fixing the cause)."
  value       = aws_sqs_queue.ingestion_events_dlq.url
}

output "evaluation_model_arn" {
  description = <<-EOT
    The generation model ARN that local.evaluation_model_arn resolved from
    var.evaluation_model_id, in whichever of the three accepted forms applied
    (foundation-model ARN, inference-profile ARN, or a full ARN passed through
    unchanged).

    Exported so a caller that also invokes this model does not have to
    re-derive it. The LitellM proxy uses it as one of its model_arns: the
    proxy's RetrieveAndGenerate and this pipeline's must target the same
    model, or the evaluation baseline stops describing production.

    Re-deriving the ARN at the call site would duplicate the inference-profile
    prefix detection in main.tf and invite exactly the drift this output
    prevents.

    Note it is the ONE resource named by configuration. A cross-region
    inference profile also needs the underlying foundation-model ARN, which
    cannot be known here; pair this with
    "arn:aws:bedrock:*::foundation-model/*" when granting InvokeModel.
  EOT
  value       = local.evaluation_model_arn
}
