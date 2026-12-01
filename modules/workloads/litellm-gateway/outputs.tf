
output "task_role_arn" {
  description = "ARN of the runtime role. Set as task_role_arn on the ECS task definition in the next pass."
  value       = aws_iam_role.task.arn
}

output "task_role_name" {
  description = "Name of the runtime role."
  value       = aws_iam_role.task.name
}

output "task_execution_role_arn" {
  description = "ARN of the task execution role. Set as execution_role_arn on the ECS task definition."
  value       = aws_iam_role.task_execution.arn
}

output "task_execution_role_name" {
  description = "Name of the task execution role."
  value       = aws_iam_role.task_execution.name
}

output "audit_write_mode" {
  description = "Value the task definition should set as AUDIT_WRITE_MODE. Exported from here so the policy description and the runtime behaviour are declared in one place rather than two."
  value       = var.audit_write_mode
}

output "log_group_name" {
  description = "Log group name the execution role is scoped to write. The next pass should create this group with an explicit retention rather than letting the awslogs driver create it with no retention."
  value       = "/aws/ecs/${local.name_prefix}"
}

output "name_prefix" {
  description = "Resolved name prefix, for naming the cluster, service, target group and log group consistently in the next pass."
  value       = local.name_prefix
}
