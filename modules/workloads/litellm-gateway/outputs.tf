# workloads/litellm-gateway/outputs.tf
output "task_role_arn" {
  description = "ARN of the runtime role, set as task_role_arn on this module's task definition. Exported for a caller that needs the same grant without this module's compute."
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
  description = "Log group the execution role is scoped to write and the task's awslogs driver targets. Created by ecs.tf at exactly this name, because the logs statement lacks logs:CreateLogGroup."
  value       = "/aws/ecs/${local.name_prefix}"
}

output "name_prefix" {
  description = "Resolved name prefix shared by the roles, log group, cluster, service, ALB and target group."
  value       = local.name_prefix
}

output "security_group_id" {
  description = "Security group id of the proxy tasks. main.tf registers this on module.vpc_endpoints_sg.source_security_group_ids; without that entry the proxy's ApplyGuardrail and Firehose calls silently egress through NAT."
  value       = aws_security_group.proxy.id
}

output "alb_security_group_id" {
  description = "Security group id of the internal ALB. Distinct from security_group_id: this one accepts operator ingress and is never attached to a task."
  value       = aws_security_group.lb.id
}

output "alb_arn" {
  description = "ARN of the internal ALB."
  value       = aws_lb.this.arn
}

output "alb_dns_name" {
  description = "DNS name of the internal ALB. Resolvable only from inside the VPC. Pair with alb_zone_id for a Route 53 alias record."
  value       = aws_lb.this.dns_name
}

output "alb_zone_id" {
  description = "Hosted zone id of the internal ALB, for a Route 53 alias record."
  value       = aws_lb.this.zone_id
}

output "target_group_arn" {
  description = "ARN of the target group. Pinned so a future caller can attach tasks or add a second listener without reading it from state."
  value       = aws_lb_target_group.this.arn
}

output "cluster_arn" {
  description = "ARN of the ECS cluster the service runs in."
  value       = local.cluster_arn
}

output "cluster_name" {
  description = "Name of the ECS cluster. Useful for `aws ecs list-services --cluster` and for the `awslogs` group convention."
  value       = local.cluster_name
}

output "service_name" {
  description = "Name of the ECS service. Use with `aws ecs update-service --force-new-deployment` to roll the task after a config change that Terraform does not see (a new secret version, for example)."
  value       = aws_ecs_service.this.name
}

output "task_definition_arn" {
  description = "ARN of the current task definition revision."
  value       = aws_ecs_task_definition.this.arn
}
