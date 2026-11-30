# modules/aws_bedrock_guardrail/outputs.tf

output "guardrail_id" {
  description = "ID of the Bedrock guardrail. Pass alongside effective_version to ApplyGuardrail, or to RetrieveAndGenerate's guardrailConfiguration."
  value       = aws_bedrock_guardrail.this.guardrail_id
}

output "guardrail_arn" {
  description = "ARN of the Bedrock guardrail, without a version suffix. This is the resource an IAM policy grants bedrock:ApplyGuardrail on; the version is passed as a request parameter, not embedded in the ARN."
  value       = aws_bedrock_guardrail.this.guardrail_arn
}

output "draft_version" {
  description = "Draft version identifier, which is the literal string DRAFT. Useful only while developing; anything persisted should use effective_version."
  value       = aws_bedrock_guardrail.this.version
}

output "published_version" {
  description = "Immutable numbered version published by aws_bedrock_guardrail_version. Null when publish_version = false."
  value       = try(aws_bedrock_guardrail_version.this[0].version, null)
}

output "effective_version" {
  description = "The version a caller should pass to ApplyGuardrail or RetrieveAndGenerate: the published version when publish_version = true, otherwise DRAFT. This is the value to record alongside a proxy's own configuration so a change can be audited after the fact."
  value       = try(aws_bedrock_guardrail_version.this[0].version, aws_bedrock_guardrail.this.version)
}

output "guardrail_version_arn" {
  description = "Version-scoped ARN of the published guardrail, in the form arn:aws:bedrock:<region>:<account>:guardrail/<id>/version/<version>. Null when publish_version = false. Most IAM policies use guardrail_arn instead; this exists for callers that log or assert against a version-specific identifier."
  value = try(
    "arn:aws:bedrock:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:guardrail/${aws_bedrock_guardrail.this.guardrail_id}/version/${aws_bedrock_guardrail_version.this[0].version}",
    null,
  )
}
