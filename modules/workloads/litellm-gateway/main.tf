# workloads/litellm-gateway/main.tf
#
# The LiteLLM proxy layer: two IAM roles, an internal ALB, an ECS task
# definition and the Fargate service that runs it (ecs.tf, service.tf,
# alb.tf).
#
# Everything runs in the private app subnets, and the ALB has no ingress by
# default -- alb_ingress_cidr_blocks and alb_ingress_security_group_ids are
# both empty -- so the proxy is unreachable until a deployment supplies one.
# That is deliberate: a default of 0.0.0.0/0 would make this a public ALB in
# a stack whose design goal is no public application ingress.
#
# The IAM policies are the part that is easy to get subtly wrong and hard to
# notice afterwards -- a grant that is one ARN too wide still works, so it
# never surfaces as a failure. The eight preconditions on
# validate_gateway_iam exist to turn the silent combinations into plan
# errors.
#
# TWO ROLES, NOT ONE.
#
#   task execution role   what the Fargate agent needs BEFORE our code runs:
#                         ECR pull, CloudWatch Logs, Secrets Manager.
#   task role             what LiteLLM needs AT RUNTIME: the guardrail call,
#                         the audit write, and optionally model invocation
#                         and knowledge-base retrieval.
#
# Keeping them apart means a compromised container cannot pull arbitrary
# images, and an image-pull failure never presents as a mysteriously denied
# Bedrock call. Both roles are assumed by ecs-tasks.amazonaws.com.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  # Overridable, but derived by default. ecs.tf uses the same prefix for the
  # log group, so the logs statement below is scoped to an ARN that exists.
  name_prefix = coalesce(
    var.name_prefix,
    "${var.project}-${var.environment}-litellm",
  )

  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  # Repository ARNs the pull-through cache can create. The cache names
  # repositories <prefix>/<upstream-path>, so one wildcard per prefix covers
  # every image the proxy can ever pull, and nothing else in the account.
  #
  # This is narrower than modules/workloads/ec2-spot-llm-stack/asg-spot, which
  # uses repository/*. That wider grant exists because the ASG pulls from
  # arbitrary upstream paths as well as the cache; the proxy pulls one image.
  #
  # If a pull fails with AccessDenied on ecr:CreateRepository, widening to
  # "arn:aws:ecr:<region>:<account>:repository/*" is the fallback -- the
  # authorisation is checked against the repository ARN being created, which
  # for a pull-through cache is only known at pull time.
  ecr_repository_arns = [
    for prefix in var.container_repository_prefixes :
    "arn:aws:ecr:${local.region}:${local.account_id}:repository/${prefix}/*"
  ]

  # The awslogs driver in ecs.tf writes here, and ecs.tf creates the group at
  # exactly this name.
  # The account segment is explicit rather than a wildcard so the statement
  # cannot reach another account's log groups.
  log_group_arn = "arn:aws:logs:${local.region}:${local.account_id}:log-group:/aws/ecs/${local.name_prefix}"

  # Statements are built conditionally so that an unused capability grants
  # nothing at all. An empty Resource list is rejected by IAM, so each block
  # below is concat'd only when its inputs are present.
}

# ---------------------------------------------------------------------------
# Trust policies
# ---------------------------------------------------------------------------

resource "aws_iam_role" "task_execution" {
  name        = "${local.name_prefix}-task-execution"
  description = "Pre-runtime permissions for the LiteLLM proxy: ECR pull, logs, config secret"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = local.account_id
        }
      }
    }]
  })

  tags = merge(var.tags, { Component = "litellm-gateway" })
}

resource "aws_iam_role" "task" {
  name        = "${local.name_prefix}-task"
  description = "Runtime permissions for the LiteLLM proxy: guardrail, audit write, optional model invocation"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = local.account_id
        }
      }
    }]
  })

  tags = merge(var.tags, { Component = "litellm-gateway" })
}

# ---------------------------------------------------------------------------
# Task execution role policy
# ---------------------------------------------------------------------------

resource "aws_iam_role_policy" "task_execution" {
  name = "${local.name_prefix}-task-execution"
  role = aws_iam_role.task_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          # Account-level call with no repository in the request, so it
          # cannot be scoped to a resource. Any narrower form simply fails;
          # this is not an over-grant that could be tightened.
          Sid      = "EcrAuthToken"
          Effect   = "Allow"
          Action   = ["ecr:GetAuthorizationToken"]
          Resource = "*"
        },
        {
          # The four actions a Fargate node needs to resolve a pull-through
          # cache image. BatchImportUpstreamImage is the one that triggers the
          # upstream fetch on a cache miss; CreateRepository is what makes the
          # first pull of a given image work at all.
          Sid    = "EcrPullThroughCache"
          Effect = "Allow"
          Action = [
            "ecr:BatchGetImage",
            "ecr:GetDownloadUrlForLayer",
            "ecr:BatchImportUpstreamImage",
            "ecr:CreateRepository",
          ]
          Resource = local.ecr_repository_arns
        },
        {
          # Scoped to this service's own log group and its streams. The
          # ":*" suffix covers log streams, which is what PutLogEvents needs.
          #
          # CreateLogGroup is deliberately absent: ecs.tf creates the group in
          # Terraform so retention is managed declaratively, rather than
          # leaving the awslogs driver to create it with no retention and bill
          # indefinitely.
          Sid    = "WriteOwnLogs"
          Effect = "Allow"
          Action = [
            "logs:CreateLogStream",
            "logs:PutLogEvents",
          ]
          Resource = ["${local.log_group_arn}:*"]
        },
        {
          # LiteLLM's config and proxy master key live in Secrets Manager.
          # Scoped to the specific secret: a wildcard here would let the
          # container read the RDS master user secret and the ECR
          # pull-through credentials, neither of which it has any use for.
          Sid    = "ReadConfigSecret"
          Effect = "Allow"
          Action = [
            "secretsmanager:GetSecretValue",
            "secretsmanager:DescribeSecret",
          ]
          Resource = [var.config_secret_arn]
          Condition = {
            StringEquals = {
              "aws:ResourceAccount" = local.account_id
            }
          }
        },
      ],
      # Only when the secret is encrypted with a customer-managed key.
      # Granting kms:Decrypt on a null ARN fails the policy create, and the
      # AWS-managed aws/secretsmanager key needs no explicit grant.
      var.kms_key_arn == null ? [] : [
        {
          Sid      = "DecryptConfigSecret"
          Effect   = "Allow"
          Action   = ["kms:Decrypt"]
          Resource = [var.kms_key_arn]
        },
      ],
    )
  })
}

# ---------------------------------------------------------------------------
# Task role policy
# ---------------------------------------------------------------------------

resource "aws_iam_role_policy" "task" {
  name = "${local.name_prefix}-task"
  role = aws_iam_role.task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      # --- guardrail -------------------------------------------------------
      # bedrock:ApplyGuardrail is authorised against the guardrail ARN with no
      # version suffix; the version is a request parameter. Scoping to the
      # version-scoped ARN would deny every call.
      #
      # Emitted only when guardrail_arn is set, which remains a fail-closed
      # default: a call that omits the ARN grants no guardrail access at all,
      # so the proxy fails its sanitisation step rather than forwarding an
      # unguarded prompt and recording it as audited.
      #
      # The guardrail is wired at the root as module "guardrail", so the value
      # to pass is module.guardrail.guardrail_arn -- the BASE ARN. The version
      # travels as a request parameter, and scoping this policy to
      # guardrail_version_arn would deny every call.
      var.guardrail_arn == null ? [] : [
        {
          Sid      = "ApplyGuardrail"
          Effect   = "Allow"
          Action   = ["bedrock:ApplyGuardrail"]
          Resource = [var.guardrail_arn]
          Condition = {
            StringEquals = {
              "aws:ResourceAccount" = local.account_id
            }
          }
        },
      ],

      # --- audit -----------------------------------------------------------
      # PutRecord and PutRecordBatch against the one delivery stream this
      # stack owns. PutRecordBatch is what the proxy will actually use (one
      # call per request rather than two); PutRecord is kept for the single
      # retry path.
      #
      # IAM cannot express "block on failure" versus "best effort" -- both
      # are the same two actions. var.audit_write_mode is exported for the
      # task definition to consume, not enforced here.
      var.audit_delivery_stream_arn == null ? [] : [
        {
          Sid      = "PutAuditRecords"
          Effect   = "Allow"
          Action   = ["firehose:PutRecord", "firehose:PutRecordBatch"]
          Resource = [var.audit_delivery_stream_arn]
          Condition = {
            StringEquals = {
              "aws:ResourceAccount" = local.account_id
            }
          }
        },
      ],

      # --- direct model invocation ----------------------------------------
      # Only the ARNs the caller names. There is deliberately no wildcard
      # default: "all foundation models in the account" is a much wider
      # surface than a router needs, and the caller is the only one who knows
      # which models it routes to.
      #
      # CROSS-REGION CAVEAT: if a model is reached through a cross-region
      # inference profile, the proxy invokes the profile AND, underneath it,
      # the model in the peer region. Both ARNs must appear in model_arns.
      # A profile-only list fails at runtime with AccessDenied on the model,
      # which reads like a missing grant rather than a partial one.
      var.enable_model_invocation && length(var.model_arns) > 0 ? [
        {
          Sid    = "InvokeFoundationModels"
          Effect = "Allow"
          Action = [
            "bedrock:InvokeModel",
            "bedrock:InvokeModelWithResponseStream",
          ]
          Resource = var.model_arns
        },
        {
          # Read-only describe of the inference-profile resource, which is
          # authorised separately from the model it fronts. Included whenever
          # model invocation is on because the router resolves profiles at
          # startup and a missing describe fails the whole route rather than
          # one request.
          Sid      = "ReadInferenceProfiles"
          Effect   = "Allow"
          Action   = ["bedrock:GetInferenceProfile"]
          Resource = ["arn:aws:bedrock:*:${local.account_id}:inference-profile/*"]
        },
      ] : [],

      # --- managed RAG ----------------------------------------------------
      # Emitted only when a knowledge base is named. RetrieveAndGenerate
      # invokes a generation model on the caller's behalf, and THAT call is
      # not covered by the model_arns grant above unless the generation model
      # is also listed there -- a detail that surfaces as a per-question
      # AccessDenied rather than a failed request, so it is worth reading the
      # variable description before wiring this.
      var.knowledge_base_id == null ? [] : [
        {
          Sid    = "KnowledgeBaseRetrieval"
          Effect = "Allow"
          Action = [
            "bedrock:Retrieve",
            "bedrock:RetrieveAndGenerate",
          ]
          Resource = [
            "arn:aws:bedrock:${local.region}:${local.account_id}:knowledge-base/${var.knowledge_base_id}",
          ]
        },
      ],
    )
  })
}

# ---------------------------------------------------------------------------
# Plan-time validation
# ---------------------------------------------------------------------------

resource "terraform_data" "validate_gateway_iam" {
  input = {
    enable_model_invocation = var.enable_model_invocation
    model_arns              = var.model_arns
    guardrail_arn           = var.guardrail_arn
    audit_stream_arn        = var.audit_delivery_stream_arn
    # Included so that the RAG on/off switch always perturbs this resource.
    # knowledge_base_id is the only input the fifth precondition tests, and a
    # precondition is evaluated when its resource plans a change: leaving it
    # out of this map means flipping it to null on an otherwise stable
    # configuration produces no diff here and the guard may not re-fire.
    knowledge_base_id = var.knowledge_base_id
    # Same reasoning for the upstream pair: supplying one without the other
    # is exactly the misconfiguration the new precondition exists to catch,
    # and it should re-plan this resource rather than being silent.
    upstream_security_group_id = var.upstream_security_group_id
    upstream_port              = var.upstream_port
    # The compute layer's precondition reads this. Flipping it -- once the
    # secret is populated -- must re-plan this resource so the guard re-fires.
    config_secret_version_written = var.config_secret_version_written
    # ecs.tf looks up an existing cluster through a data source when
    # create_cluster is false, and needs a name to look it up by. Both are
    # included so the guard below re-fires when either changes.
    create_cluster = var.create_cluster
    cluster_name   = var.cluster_name
  }

  lifecycle {
    precondition {
      # An enabled capability with no ARNs would emit an IAM statement whose
      # Resource list is empty, which IAM rejects at apply with a message
      # that does not name the variable. Catching it here names it.
      condition     = !var.enable_model_invocation || length(var.model_arns) > 0
      error_message = "enable_model_invocation = true requires at least one entry in model_arns. There is no wildcard default: name the model or inference-profile ARNs the proxy routes to. See the cross-region caveat in the variable description."
    }

    precondition {
      # The complement, and the more insidious direction. ARNs listed while
      # invocation is disabled are not an error at apply -- the statement is
      # simply never emitted -- so the configuration reads as "I granted
      # these models and it still denies". Nothing at runtime connects the
      # denial back to the flag.
      condition     = var.enable_model_invocation || length(var.model_arns) == 0
      error_message = "model_arns is non-empty while enable_model_invocation = false, so every ARN listed would be silently discarded and the proxy would be denied at runtime. Either set enable_model_invocation = true, or empty model_arns for a self-hosted-only proxy."
    }

    precondition {
      # A malformed ARN here produces an IAM statement that silently never
      # matches, which is the failure mode this module exists to prevent.
      condition = (
        var.guardrail_arn == null
        || can(regex("^arn:aws[a-z-]*:bedrock:[a-z0-9-]+:[0-9]{12}:guardrail/[a-z0-9]+$", var.guardrail_arn))
      )
      error_message = "guardrail_arn, when set, must be the guardrail ARN without a version suffix (arn:aws:bedrock:<region>:<account>:guardrail/<id>). Pass module.<guardrail>.guardrail_arn, not guardrail_version_arn."
    }

    precondition {
      condition = (
        var.audit_delivery_stream_arn == null
        || can(regex("^arn:aws[a-z-]*:firehose:[a-z0-9-]+:[0-9]{12}:deliverystream/.+$", var.audit_delivery_stream_arn))
      )
      error_message = "audit_delivery_stream_arn, when set, must be a Firehose delivery stream ARN (arn:aws:firehose:<region>:<account>:deliverystream/<name>). Pass module.audit_log.delivery_stream_arn."
    }

    precondition {
      # RetrieveAndGenerate invokes a generation model on the caller's behalf,
      # and that invocation is authorised against the MODEL, not the knowledge
      # base. The KnowledgeBaseRetrieval statement grants bedrock:Retrieve and
      # bedrock:RetrieveAndGenerate on the KB ARN, which cannot cover the model
      # underneath it.
      #
      # So granting retrieval while model invocation is off produces a RAG
      # route that authenticates, calls Bedrock, and is denied per request on
      # the model -- a symptom that reads as a missing knowledge-base grant
      # rather than a missing model one. Nothing else in this module can grant
      # that model, which is what makes the combination unsatisfiable rather
      # than merely risky.
      condition     = var.knowledge_base_id == null || var.enable_model_invocation
      error_message = "knowledge_base_id is set while enable_model_invocation = false. RetrieveAndGenerate invokes a generation model that this module can only grant through model_arns, so the RAG route would fail every request with AccessDenied on the model. Either set enable_model_invocation = true and add the generation model to model_arns (module.rag_pipeline.evaluation_model_arn, plus \"arn:aws:bedrock:*::foundation-model/*\" for a cross-region profile), or leave knowledge_base_id null for a self-hosted-only proxy."
    }

    precondition {
      # upstream_security_group_id and upstream_port drive a single ingress
      # rule. Supplying one without the other produces no rule at all, so the
      # proxy starts, the ALB serves it, and every upstream call is dropped --
      # with no error at the IAM or SG layer that names the cause.
      condition = (
        (var.upstream_security_group_id == null) == (var.upstream_port == null)
      )
      error_message = "upstream_security_group_id and upstream_port must be set together or left null together. Setting one without the other creates no ingress rule on the app tier, so the proxy starts and cannot reach the model it is meant to front."
    }

    precondition {
      # The config secret is provisioned as a container only, and is populated
      # out of band. An empty secret produces a task that starts, fails at
      # config parse, and is rolled back by the circuit breaker -- a failure
      # that costs minutes and names the wrong subsystem. This moves it to
      # plan time and names the command.
      condition     = var.config_secret_version_written
      error_message = "The LiteLLM configuration secret has no version, so the task would start and fail at config parse. Populate it first: aws secretsmanager put-secret-value --secret-id <name> --secret-string file://litellm-config.yaml (the name is the litellm_config_secret_name root output). See modules/platform/litellm-config-secret for why this is not managed by Terraform."
    }

    precondition {
      # data.aws_ecs_cluster.external is only declared when create_cluster is
      # false, and its cluster_name argument does not accept null. Without
      # this the failure surfaces from the data source with a message that
      # names the lookup rather than the variable that needs setting.
      condition     = var.create_cluster || var.cluster_name != null
      error_message = "create_cluster = false requires cluster_name. ecs.tf looks the cluster up by name through a data source, so a null name fails there rather than here."
    }
  }
}
