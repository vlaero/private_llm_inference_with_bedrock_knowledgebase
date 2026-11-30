output "guardrail_id" {
  description = "ID of the Bedrock guardrail."
  value       = aws_bedrock_guardrail.this.guardrail_id
}

output "guardrail_arn" {
  description = "ARN of the Bedrock guardrail."
  value       = aws_bedrock_guardrail.this.guardrail_arn
}

output "draft_version" {
  description = "Draft version identifier (typically DRAFT)."
  value       = aws_bedrock_guardrail.this.version
}

output "published_version" {
  description = "Immutable numbered version published by aws_bedrock_guardrail_version."
  value       = try(aws_bedrock_guardrail_version.this[0].version, null)
}
