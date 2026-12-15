# workloads/litellm-gateway/ecs.tf
#
# Cluster, log group and task definition for the LiteLLM proxy.
#
# ARM64 (Graviton) is the default. Fargate does not fall back: if the image
# manifest carries no arm64 variant, the task fails at pull with
#   CannotPullContainerError: image does not support platform
# which reads like a registry problem rather than an architecture one.
# Verify before the first apply. Check the manifest's MEDIA TYPE, not
# `docker manifest inspect | jq -r '.manifests[]...'`: a single-architecture
# tag has no .manifests array at all, so that filter prints nothing and reads
# as "no architectures listed" rather than "this is not a multi-arch index".
# That ambiguity is what made an earlier investigation conclude the tag did
# not exist.
#
# main-stable IS a multi-arch index (amd64 + arm64). Some main-vX.Y.Z tags are
# amd64 only, so this check matters whenever the tag changes:
#
#   TOK=$(curl -s "https://ghcr.io/token?service=ghcr.io&scope=repository:berriai/litellm:pull" | jq -r .token)
#   curl -s -H "Authorization: Bearer $TOK" \
#     -H 'Accept: application/vnd.oci.image.index.v1+json' \
#     "https://ghcr.io/v2/berriai/litellm/manifests/<tag>" \
#     | jq -r '.manifests[]?.platform.architecture' | sort -u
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

  # Base64 of the audit callback module, written into the container by the
  # entrypoint wrapper below.
  #
  # Computed here rather than inline in the command so the nesting stays
  # readable: the command already interpolates the container port, and
  # embedding a file() call inside an interpolation inside a shell string is
  # the kind of thing that fails with a brace-matching error rather than a
  # useful message. base64's alphabet (A-Za-z0-9+/=) contains no character
  # that is special inside the single quotes the wrapper uses.
  audit_callback_b64 = base64encode(file("${path.module}/audit/firehose_audit.py"))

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
    #
    # Two secrets become two files: the proxy config, and the Firehose audit
    # callback. PYTHONPATH=/tmp is what makes `import firehose_audit` resolve,
    # which is how LiteLLM's litellm_settings.callbacks entry names it.
    #
    # Both env vars are unset before exec. The config carries the proxy master
    # key and the callback file is inert once written, but the more important
    # reason is consistency: nothing later in the container's life should be
    # able to read either from /proc/<pid>/environ.
    entryPoint = ["/bin/sh", "-c"]
    command = [
      join(" && ", [
        "printf '%s' \"$LITELLM_CONFIG\" > /tmp/litellm-config.yaml",
        "printf '%s' '${local.audit_callback_b64}' | base64 -d > /tmp/firehose_audit.py",
        "unset LITELLM_CONFIG",
        "export PYTHONPATH=/tmp",
        "exec litellm --config /tmp/litellm-config.yaml --port ${var.container_port}",
      ]),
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
    # runtime behaviour are declared in one place.
    #
    # The name is misleading, and the measurement is the reason: "blocking"
    # does NOT make a failed audit write fail the request. LiteLLM dispatches
    # success callbacks as background tasks, so firehose_audit.py's re-raise
    # is discarded and the request still returns 200 while the record is
    # lost. scripts/verify-audit-blocking.sh measured this by denying
    # firehose:PutRecord on the task role and sending a request.
    #
    # Both values therefore select between two ways of LOGGING a drop, not
    # between failing closed and failing open. "best_effort" is the more
    # observable of the two, because it prints a line where "blocking"
    # re-raises into a handler that discards the exception. Detection is out
    # of band: see audit-alarms.tf for the metric filter over that log line,
    # and var.audit_write_mode for the full measurement.
    environment = [
      {
        # The value the OpenAI SDK falls back to when the model entry's own
        # api_key is falsy, and the reason the two live in different places.
        #
        # The generated config sets `api_key: ""` on every model entry so that
        # LiteLLM's Bedrock guardrail hook sees an empty string, which
        # bedrock_bearer_token() maps to None -- the hook then signs with
        # SigV4 under the task role instead of sending
        # `Authorization: Bearer unused` to bedrock-runtime.
        #
        # But the OpenAI client treats a falsy api_key as unset and looks for
        # this variable. With the model entry empty and this variable absent,
        # every request failed with
        #
        #   AuthenticationError: The api_key client option must be set either
        #   by passing api_key to the client or by setting the
        #   OPENAI_API_KEY environment variable
        #
        # measured on this deployment with scripts/verify-guardrail.sh. vLLM
        # ignores the value; it only has to be non-empty for the SDK's own
        # check. Do NOT move it into the model entry: a non-empty
        # litellm_params.api_key is what the guardrail hook turns into a
        # bearer token.
        name  = "OPENAI_API_KEY"
        value = "not-used-by-vllm"
      },
      {
        name  = "AUDIT_WRITE_MODE"
        value = var.audit_write_mode
      },
      {
        # See var.log_level. Default INFO; DEBUG is what surfaces the
        # botocore exception behind a guardrail hook failure, which
        # LiteLLM otherwise reports as a generic 403 with no detail.
        name  = "LITELLM_LOG"
        value = var.log_level
      },
      {
        # Read by firehose_audit.py. PutRecord takes the stream NAME, not the
        # ARN, so this travels separately from audit_delivery_stream_arn,
        # which only scopes the IAM grant.
        #
        # Empty when auditing is disabled, and the callback treats empty as a
        # no-op rather than an error -- that is what lets the config name the
        # callback unconditionally.
        name  = "AUDIT_DELIVERY_STREAM"
        value = var.audit_delivery_stream_name == null ? "" : var.audit_delivery_stream_name
      },
      {
        # ECS does not set AWS_REGION for the container. The awslogs driver
        # already needs it explicitly, and boto3 in the audit callback needs
        # it for the same reason: without it the SDK falls back to
        # AWS_DEFAULT_REGION, which is not guaranteed to be set either, and
        # the failure is NoRegionError raised inside a success callback.
        name  = "AWS_REGION"
        value = local.region
      },
      {
        # LiteLLM's own region convention, for a different reader than the SDK
        # entry above.
        #
        # The bedrock-agent-runtime pass-through in
        # proxy/pass_through_endpoints/llm_passthrough_endpoints.py resolves
        #
        #   aws_region_name = await run_aws_signing(get_secret_str,
        #                                          secret_name="AWS_REGION_NAME")
        #
        # and hands it to SigV4Auth as an explicit ARGUMENT:
        #
        #   SigV4Auth(get_credentials(), service_name, aws_region_name).add_auth(...)
        #
        # Because it is an argument, botocore never falls back to the
        # environment, so AWS_REGION above is invisible to this path. When the
        # value is None the failure is NOT the handler's own check
        # ("AWS region not found. Set AWS_REGION_NAME in the proxy environment")
        # but a TypeError raised earlier, inside botocore:
        #
        #   File "botocore/auth.py", line 406, in credential_scope
        #     return '/'.join(scope)
        #   TypeError: sequence item 1: expected str instance, NoneType found
        #
        # which surfaces as a bare 500 naming a string join rather than a
        # missing configuration value. Item 1 of the credential scope is the
        # region, and that is the only clue in the message.
        #
        # Both variables come from the same local so they cannot drift. This
        # entry is inert for every code path that does not read it.
        name  = "AWS_REGION_NAME"
        value = local.region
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
