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
# never surfaces as a failure. The preconditions on validate_gateway_iam
# exist to turn the silent combinations into plan errors. They are not
# counted in this sentence on purpose: the number drifted four times as
# preconditions were added, and a stale count in a comment is worse than no
# count at all.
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

# The configuration secret's current version.
#
# This exists because the previous gate could not work. It read
# module.litellm_config_secret.version_written, which is
# length(aws_secretsmanager_secret_version.this) > 0, and that resource has
# count = var.config_json == null ? 0 : 1. Nothing sets config_json at the
# root -- the secret is populated out of band with put-secret-value -- so the
# flag was permanently false and the precondition could never pass no matter
# what the operator did. The plan failed, so the secret was never created, so
# there was nothing to populate: an unbreakable cycle.
#
# A data source reads what is actually in Secrets Manager, so it reflects the
# out-of-band write. When the secret has no version, the read itself fails
# with Secrets Manager's "can't find the specified secret value for staging
# label: AWSCURRENT", which blocks the plan at the same point
# the precondition was meant to.
data "aws_secretsmanager_secret_version" "config" {
  secret_id = var.config_secret_arn
}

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
      # ONE TERNARY PER STATEMENT, each yielding 0 or 1 element.
      #
      # A single ternary yielding 0 or 2 elements fails plan with
      #
      #   The "true" tuple has length 0, but the "false" tuple has length 2.
      #
      # because the two objects below have different attribute sets -- the
      # first carries a Condition, the second must not -- so the false branch
      # is a TUPLE of two distinct object types rather than a list, and an
      # empty tuple cannot be converted to it. The audit and model-invocation
      # blocks elsewhere in this policy are single ternaries and work because
      # all their objects share one attribute set, which unifies to a list.
      var.guardrail_arn == null ? [] : [
        {
          # ApplyGuardrail is the data-plane call. It is authorised against
          # the guardrail ARN with NO version suffix; the version travels as a
          # request parameter, so scoping to a version-scoped ARN denies every
          # call.
          #
          # No aws:ResourceAccount condition, unlike the audit statement.
          # Resource is already this account's specific guardrail ARN, so the
          # condition added nothing -- and it is not free: a StringEquals
          # condition whose key is absent from the request context evaluates
          # to false, which is an implicit deny with no error naming the
          # condition. simulate-principal-policy did not catch that, because
          # it ignores Condition blocks unless given --context-entries.
          Sid      = "ApplyGuardrail"
          Effect   = "Allow"
          Action   = ["bedrock:ApplyGuardrail"]
          Resource = [var.guardrail_arn]
        },
      ],

      var.guardrail_arn == null ? [] : [
        {
          # GetGuardrail is the CONTROL-PLANE read, on bedrock.amazonaws.com
          # rather than bedrock-runtime.amazonaws.com, and it is a separate
          # authorisation from ApplyGuardrail.
          #
          # This was added on the theory that a post_call 403 was the missing
          # resolve on this hook. It is kept because the read is legitimate and
          # read-only, but it did NOT fix that failure and must not be cited as
          # the remedy: with this statement in place, a boto3
          # apply_guardrail(source=OUTPUT) from inside the task returned
          # action=NONE while the same call from LiteLLM's post_call hook
          # returned
          #
          #   {"error":{"message":"Bedrock guardrail request failed",
          #             "type":"permission_error","code":"403"}}
          #
          # so IAM was not the cause. The cause was the model entry's api_key,
          # which LiteLLM's guardrail hook reads as a Bedrock bearer token --
          # see the api_key comment in scripts/write-litellm-config.sh and the
          # guardrail row in README.d/13-operations.md. That is fixed, so this
          # statement is not currently load-bearing for anything: it is kept
          # because the read is legitimate and read-only.
          #
          # An earlier note here claimed the ~9 ms failure was "too fast for a
          # round trip" and therefore raised client-side inside the image. That
          # was wrong: over an interface endpoint in the same region, 9 ms is
          # an ordinary round trip.
          #
          # Resource is "*", not var.guardrail_arn, for two reasons:
          #
          #   1. GetGuardrail is authorised against "*" regardless of the ARN
          #      in the request, so a statement naming the concrete ARN
          #      matches nothing. Confirmed by simulation on this deployment:
          #      ApplyGuardrail evaluated as allowed on the guardrail ARN
          #      while GetGuardrail evaluated as implicitDeny on the same
          #      ARN. With Resource = "*" and no condition it simulates as
          #      allowed. That does not by itself explain the hook: the 403
          #      also cleared only after the proxy config was regenerated,
          #      and an identical call under the same role always succeeded.
          #      See the troubleshooting row in README.d/13-operations.md.
          #   2. aws:ResourceAccount is not necessarily present on this
          #      action, and a condition that cannot be satisfied fails the
          #      statement without naming itself.
          #
          # Read-only, so the wider resource adds no write surface. The write
          # path -- ApplyGuardrail -- stays scoped to var.guardrail_arn above.
          Sid      = "ReadGuardrail"
          Effect   = "Allow"
          Action   = ["bedrock:GetGuardrail"]
          Resource = ["*"]
        },
      ],

      # --- audit -----------------------------------------------------------
      # PutRecord and PutRecordBatch against the one delivery stream this
      # stack owns.
      #
      # Only PutRecord is exercised. firehose_audit.py calls it once per
      # request and appends its own trailing newline, so the batch form --
      # which inserts separators BETWEEN records -- would not change the
      # delivered shape. An earlier version of this comment had it backwards,
      # claiming PutRecordBatch was the runtime path.
      #
      # PutRecordBatch is kept granted rather than removed: it is not a
      # broadening of anything the callback could do differently, and dropping
      # it would only be worth the change if a producer that genuinely needs
      # the batch form is never wired. Tighten it in one line if that is
      # settled.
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
      # Emitted only when a knowledge base is named.
      #
      # The action the proxy actually exercises is bedrock:Retrieve, reached
      # through the `local-grounded` model entry's vector_store_registry
      # reference: LiteLLM retrieves chunks, prepends them to the conversation,
      # then dispatches to the named model -- so generation runs on the
      # self-hosted vLLM and bedrock:RetrieveAndGenerate is granted but unused
      # by that route.
      #
      # It stays granted because a caller doing server-side RAG would need it,
      # and because the model underneath is authorised separately from the
      # knowledge base: that is the pairing validate_gateway_iam guards, and
      # what model_arns has to cover.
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

      # --- ECS Exec --------------------------------------------------------
      # The four actions the SSM agent inside the task needs to open the
      # control and data channels. Resource must be "*": these are not
      # resource-scoped actions, and narrowing them simply denies.
      #
      # Gated on enable_execute_command so the capability and the permission
      # cannot get out of step -- a service with Exec enabled and no
      # ssmmessages grant fails at session start with an opaque timeout.
      var.enable_execute_command ? [
        {
          Sid    = "EcsExec"
          Effect = "Allow"
          Action = [
            "ssmmessages:CreateControlChannel",
            "ssmmessages:CreateDataChannel",
            "ssmmessages:OpenControlChannel",
            "ssmmessages:OpenDataChannel",
          ]
          Resource = "*"
        },
      ] : [],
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
    # The callback needs both the ARN (for IAM) and the name (for PutRecord).
    # Included so the pairing precondition below re-fires when either changes.
    audit_stream_name = var.audit_delivery_stream_name
    # Included so that the RAG on/off switch always perturbs this resource.
    # A precondition is evaluated when its resource plans a change, so keeping
    # this here means toggling retrieval re-evaluates every guard below rather
    # than only the ones whose own variable changed.
    #
    # No guard below tests this value on its own any more: the
    # knowledge_base_id / enable_model_invocation pairing was removed. See the
    # note where it used to be.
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
    # Included so the CPU/memory pairing guard below re-fires when either
    # changes. Both are otherwise invisible to this resource.
    task_cpu    = var.task_cpu
    task_memory = var.task_memory
    # lb.tf derives both the ALB and the target group name from this, and ELBv2
    # caps both at 32 characters. Included so the length guard below re-fires
    # when the prefix changes rather than only when something else does.
    name_prefix = local.name_prefix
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
      # The ARN scopes the IAM grant; the name is what PutRecord takes. An
      # ARN without a name produces a permitted write the callback never
      # attempts, which looks exactly like a working audit path with no
      # traffic. A name without an ARN produces a callback that tries and is
      # denied, which reads as a broken stream rather than a missing grant.
      condition = (
        (var.audit_delivery_stream_arn == null) == (var.audit_delivery_stream_name == null)
      )
      error_message = "audit_delivery_stream_arn and audit_delivery_stream_name must be set together or left null together. The ARN scopes the firehose:PutRecord grant and the name is what the callback passes to PutRecord, so setting one without the other produces either a write that never happens or a write that is denied."
    }

    # REMOVED, NOT RELAXED: knowledge_base_id required enable_model_invocation.
    #
    # The guard required model invocation whenever a knowledge base was named,
    # on the grounds that RetrieveAndGenerate invokes a generation model
    # authorised against the MODEL rather than the knowledge base. That is
    # true of RetrieveAndGenerate. It is not the call this module makes.
    #
    # `local-grounded` calls bedrock:Retrieve and then dispatches to the
    # self-hosted vLLM over the upstream security-group rule, so it needs
    # neither InvokeModel nor model_arns. Measured rather than assumed: the
    # route works and /v1/models lists it with model invocation granted solely
    # for the evaluate Lambda's ARN.
    #
    # So the pairing rejected a configuration that is valid -- a proxy with a
    # knowledge base and no Bedrock model invocation -- and told the operator
    # to add a grant for a call nothing here makes. It was left in place for
    # several revisions on the argument that relaxing an IAM precondition is a
    # behaviour change; the counter-argument is that the change it was making
    # was to fail a correct plan, which is worse than the risk of a caller
    # wiring RetrieveAndGenerate through this module without model_arns.
    #
    # There is no narrower condition available: nothing at plan time
    # distinguishes "this proxy only Retrieves" from "this proxy might later
    # RetrieveAndGenerate", and inferring intent from a knowledge base id is
    # exactly what produced the false failure.
    #
    # What a caller doing RetrieveAndGenerate through this proxy still needs is
    # documented where it belongs -- knowledge_base_id and model_arns in
    # variables.tf state that model invocation plus a model ARN is required for
    # that path, and that the symptom is a per-question AccessDenied inside an
    # otherwise successful request. A plan-time refusal that fires for every
    # Retrieve-only deployment is not the right place to say it.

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
      # that costs minutes and names the wrong subsystem.
      #
      # Testing the data source rather than var.config_secret_version_written:
      # that variable is computed from a Terraform-managed
      # aws_secretsmanager_secret_version that this stack never creates, so it
      # is false forever. See the comment above
      # data.aws_secretsmanager_secret_version.config. The OR is kept so the
      # Terraform-managed path still satisfies the guard if a caller ever sets
      # config_json on the secret module.
      condition = (
        var.config_secret_version_written
        || data.aws_secretsmanager_secret_version.config.version_id != null
      )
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

    precondition {
      # Fargate accepts a small closed set of CPU/memory pairs and rejects
      # anything else at apply with "Invalid combination of CPU and memory",
      # which names neither variable and arrives after the plan has
      # succeeded. var.task_memory's description already tabulates the rules;
      # this encodes them.
      #
      # Written arithmetically rather than as a list of pairs because the
      # upper CPU sizes have wide ranges: 4096 runs 8192-30720 in 1024 steps,
      # 8192 runs 16384-61440 in 4096 steps, 16384 runs 32768-122880 in 8192
      # steps. A literal set would be 60-odd entries and would drift the first
      # time anyone edited it by hand.
      condition = (
        (var.task_cpu == 256 && contains([512, 1024, 2048], var.task_memory)) ||
        (var.task_cpu == 512 && var.task_memory >= 1024 && var.task_memory <= 4096 && var.task_memory % 1024 == 0) ||
        (var.task_cpu == 1024 && var.task_memory >= 2048 && var.task_memory <= 8192 && var.task_memory % 1024 == 0) ||
        (var.task_cpu == 2048 && var.task_memory >= 4096 && var.task_memory <= 16384 && var.task_memory % 1024 == 0) ||
        (var.task_cpu == 4096 && var.task_memory >= 8192 && var.task_memory <= 30720 && var.task_memory % 1024 == 0) ||
        (var.task_cpu == 8192 && var.task_memory >= 16384 && var.task_memory <= 61440 && var.task_memory % 4096 == 0) ||
        (var.task_cpu == 16384 && var.task_memory >= 32768 && var.task_memory <= 122880 && var.task_memory % 8192 == 0)
      )
      error_message = "task_cpu = ${var.task_cpu} and task_memory = ${var.task_memory} is not a valid Fargate pair. Valid: 256 CPU with 512/1024/2048; 512 with 1024-4096 in 1024 steps; 1024 with 2048-8192 in 1024 steps; 2048 with 4096-16384 in 1024 steps; 4096 with 8192-30720 in 1024 steps; 8192 with 16384-61440 in 4096 steps; 16384 with 32768-122880 in 8192 steps."
    }

    precondition {
      # alb.tf names both resources by concatenation rather than by
      # name_prefix, because aws_lb_target_group.name_prefix is capped at six
      # characters -- too short to carry <project>-<environment> -- and the
      # ALB's sibling has to stay legible. The cost of that choice is these
      # names are not truncation-safe:
      #
      #   aws_lb.this.name               "${local.name_prefix}-alb"
      #   aws_lb_target_group.this.name  "${local.name_prefix}-tg"
      #
      # ELBv2 caps both fields at 32 characters. The default prefix is 25
      # characters for the myapp-dyn / dev-dyn pair, so -alb lands at 29 and
      # fits with three characters to spare. A project or environment pair
      # four characters longer fails at apply with
      #
      #   ValidationError: name must contain only alphanumeric characters or
      #   hyphens, must not begin or end with a hyphen, and must be no more
      #   than 32 characters
      #
      # which names neither this variable nor the arithmetic that produced it,
      # and arrives after a plan that looked clean.
      #
      # -alb rather than -tg because it is the longer suffix, so one test
      # covers both.
      condition     = length("${local.name_prefix}-alb") <= 32
      error_message = "local.name_prefix = \"${local.name_prefix}\" produces a ${length("${local.name_prefix}-alb")}-character ALB name (\"${local.name_prefix}-alb\"), and ELBv2 caps both the load balancer and target group names at 32. Shorten var.project or var.environment, or set var.name_prefix explicitly to something shorter. The target group name is \"${local.name_prefix}-tg\", which is also over the limit whenever this fires."
    }
  }
}
