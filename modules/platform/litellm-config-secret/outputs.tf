# platform/litellm-config-secret/outputs.tf

output "secret_arn" {
  description = "ARN of the configuration secret. Pass to modules/workloads/litellm-gateway as config_secret_arn; that module scopes the task execution role's secretsmanager:GetSecretValue to exactly this ARN."
  value       = aws_secretsmanager_secret.this.arn
}

output "secret_name" {
  description = "Name of the configuration secret. Convenient for `aws secretsmanager put-secret-value --secret-id` when populating it out of band."
  value       = aws_secretsmanager_secret.this.name
}

output "secret_id" {
  description = "ID of the configuration secret, which is the name for a Secrets Manager secret referenced by name rather than ARN."
  value       = aws_secretsmanager_secret.this.id
}

output "version_written" {
  description = "Whether a secret version was created by this apply. False means the container exists but is empty and must be populated out of band before the proxy starts."
  value       = length(aws_secretsmanager_secret_version.this) > 0
}
