# workloads/litellm-gateway/ecs.tf
#
# Cluster, log group and task definition for the LiteLLM proxy.
#
# ARM64 (Graviton) is the default. Fargate does not fall back: if the image
# manifest carries no arm64 variant, the task fails at pull with
#   CannotPullContainerError: image does not support platform
# which reads like a registry problem rather than an architecture one.
# Verify before the first apply:
#
#   docker manifest inspect ghcr.io/berriai/litellm:main-stable \
#     | jq -r '.manifests[].platform.architecture' | sort -u
#
# and set cpu_architecture = "X86_64" if arm64 is not listed.
#
# CONFIGURATION DELIVERY (the entrypoint wrapper).
#
# LiteLLM takes its configuration as a file path (--config), and ECS injects
# Secrets Manager values as environment variables. The wrapper bridges the
# two: it writes the secret body to /tmp, unsets the variable, then execs the
# proxy so the shell is replaced and signals reach LiteLLM directly.
#
# The unset is not cosmetic. Without it the whole config -- including the
# proxy master key -- stays readable from the process environment for the
# container's lifetime, which is the one exposure this approach has and the
# reason to remove it as early as possible.
#
# The secret body may be YAML or JSON; YAML is a superset of JSON and LiteLLM
# accepts either.

locals {
  # Exactly one of these has count 1. one(concat(...)) resolves to that single
  # element without a conditional that would index a zero-count resource.
  cluster_arn  = one(concat(aws_ecs_cluster.this[*].arn, data.aws_ecs_cluster.external[*].arn))
  cluster_name = coalesce(var.cluster_name, "${local.name_prefix}-cluster")

  # Container definition built as a local rather than inline: the entrypoint
  # wrapper is long, and a mis-quote inside a container_definitions JSON
  # string fails at task start with a message that names the JSON rather than
  # the wrapper line that is wrong.
  container_definition = {
    name      = "litellm"
    image     = var.container_image
    essential = true

    portMappings = [
      {
        containerPort = var.container_port
        hostPort      = var.container_port
        protocol      = "tcp"
      },
    ]

    # exec so the wrapper shell is replaced and SIGTERM from ECS reaches
    # LiteLLM rather than being swallowed by sh.
    entryPoint = ["/bin/sh", "-c"]
    command = [
      "printf '%s' \"$LITELLM_CONFIG\" > /tmp/litellm-config.yaml && unset LITELLM_CONFIG && exec litellm --config /tmp/litellm-config.yaml --port ${var.container_port}",
    ]

    # The config body, injected by the task execution role's
    # secretsmanager:GetSecretValue grant on var.config_secret_arn.
    secrets = [
      {
        name      = "LITELLM_CONFIG"
        valueFrom = var.config_secret_arn
      },
    ]

    # Exported from var.audit_write_mode so the policy description and the
    # runtime behaviour are declared in one place. "blocking" makes a failed
    # audit write fail the request.
    environment = [
      {
        name  = "AUDIT_WRITE_MODE"
        value = var.audit_write_mode
      },
    ]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.this.name
        "awslogs-region"        = local.region
        "awslogs-stream-prefix" = "litellm"
      }
    }

    # Liveliness, not readiness, at container level. Readiness checks upstream
    # connectivity, and a brief vLLM outage should take the task out of the
    # target group -- not cause ECS to kill and replace a healthy container.
    # The ALB target group probes readiness separately.
    #
    # python3 rather than curl: this is a Python image, and curl is not
    # guaranteed to be present in a slim base.
    healthCheck = {
      command = [
        "CMD-SHELL",
        "python3 -c \"import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:${var.container_port}/health/liveliness', timeout=3).status == 200 else 1)\"",
      ]
      interval    = 30
      timeout     = 10
      retries     = 3
      startPeriod = 120
    }
  }
}

# ---------------------------------------------------------------------------
# Log group
# ---------------------------------------------------------------------------
#
# The name is load-bearing. The task execution role's logs statement is scoped
# to arn:...:log-group:/aws/ecs/${local.name_prefix}:* and deliberately omits
# logs:CreateLogGroup, so the group must exist with exactly this name or the
# task fails at initialisation. Renaming it here requires the matching change
# in main.tf's local.log_group_arn.
resource "aws_cloudwatch_log_group" "this" {
  name              = "/aws/ecs/${local.name_prefix}"
  retention_in_days = var.log_retention_days

  tags = merge(var.tags, { Component = "litellm-gateway" })
}

# ---------------------------------------------------------------------------
# Cluster
# ---------------------------------------------------------------------------

resource "aws_ecs_cluster" "this" {
  count = var.create_cluster ? 1 : 0

  name = local.cluster_name

  setting {
    name  = "containerInsights"
    value = var.enable_container_insights ? "enabled" : "disabled"
  }

  tags = merge(var.tags, { Component = "litellm-gateway" })
}

# Looked up only when the caller supplies an existing cluster, so a later
# second service can share one without duplicating it.
# The dependency on validate_gateway_iam is deliberate. Without it, this
# data source reads during Terraform's refresh phase and its own "cluster not
# found" error fires before the catchable precondition on
# validate_gateway_iam. With it, the precondition fails the plan first and
# names the misconfiguration the reader actually made.
data "aws_ecs_cluster" "external" {
  count = var.create_cluster ? 0 : 1

  cluster_name = var.cluster_name

  depends_on = [terraform_data.validate_gateway_iam]
}

# ---------------------------------------------------------------------------
# Task definition
# ---------------------------------------------------------------------------

resource "aws_ecs_task_definition" "this" {
  family                   = local.name_prefix
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = tostring(var.task_cpu)
  memory                   = tostring(var.task_memory)

  execution_role_arn = aws_iam_role.task_execution.arn
  task_role_arn      = aws_iam_role.task.arn

  # The architecture is a property of the task definition, not the cluster,
  # and Fargate rejects a task whose image lacks a matching variant.
  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([local.container_definition])

  tags = merge(var.tags, { Component = "litellm-gateway" })

  # The inline policies are what let the agent pull the image and read the
  # secret. Role ARNs alone create a dependency on the role, not on its
  # policies, and a task started before the policy lands fails at pull.
  depends_on = [
    aws_iam_role_policy.task_execution,
    aws_iam_role_policy.task,
    aws_cloudwatch_log_group.this,
  ]
}
