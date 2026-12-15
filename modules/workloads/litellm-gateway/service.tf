# workloads/litellm-gateway/service.tf
#
# The Fargate service that runs the task definition behind the ALB.
#
# Placement is private: assign_public_ip is false, because the task reaches
# every AWS service it needs through the interface endpoints already
# default-on (ecr_api, ecr_dkr, logs, secretsmanager, bedrock_runtime,
# bedrock_agent_runtime, kinesis_firehose) plus the S3 gateway endpoint. That
# is also why sg_proxy is registered on module.vpc_endpoints_sg -- without
# that entry the endpoint traffic is dropped and the symptom looks like IAM.

resource "aws_ecs_service" "this" {
  name             = "${local.name_prefix}-service"
  cluster          = local.cluster_arn
  task_definition  = aws_ecs_task_definition.this.arn
  desired_count    = var.desired_count
  launch_type      = "FARGATE"
  platform_version = "1.4.0"

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [aws_security_group.proxy.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = "litellm"
    container_port   = var.container_port
  }

  # LiteLLM parses its config at startup, which takes several seconds on a
  # cold container. Too short a grace period and ECS kills a healthy task
  # because the target group has not seen a passing check yet.
  health_check_grace_period_seconds = var.health_check_grace_period_seconds

  # Without the breaker a bad image leaves the service half-deployed -- one
  # task on the old definition, one failing to start -- instead of reverting
  # to the last known-good state and reporting the failure.
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  # See var.enable_execute_command. Off by default: it grants a shell in the
  # task as the task role, which is a diagnostic capability rather than
  # something to leave running.
  enable_execute_command = var.enable_execute_command

  # Replica count is operational, not declarative: a manual scale or a future
  # autoscaling target must not show as a perpetual plan diff. Same reasoning
  # as asg_desired_capacity on the EC2 stack.
  lifecycle {
    ignore_changes = [desired_count]
  }

  depends_on = [
    # Both listeners: with certificate_arn set, the HTTP listener is a
    # redirect and aws_lb_listener.https is the one that forwards to the
    # target group. Depending on the HTTP listener alone would let the
    # service start against a target group nothing routes to yet.
    aws_lb_listener.http,
    aws_lb_listener.https,
    aws_iam_role_policy.task_execution,
    aws_cloudwatch_log_group.this,
  ]

  tags = merge(var.tags, { Component = "litellm-gateway" })
}
