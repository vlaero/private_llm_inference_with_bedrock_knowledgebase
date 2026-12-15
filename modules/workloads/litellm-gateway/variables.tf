# workloads/litellm-gateway/variables.tf
variable "project" {
  description = "Project name"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "name_prefix" {
  description = <<-EOT
    Override for the name prefix used on both roles and the log group ARN.

    Null (the default) derives "<project>-<environment>-litellm". Set it only
    when this module is instantiated more than once per project/environment,
    for example a second proxy in front of a different model fleet, because
    the roles' names are not otherwise disambiguated.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.name_prefix == null || length(trimspace(var.name_prefix)) > 0
    error_message = "name_prefix, when set, must be a non-empty string."
  }
}

variable "config_secret_arn" {
  description = <<-EOT
    ARN of the Secrets Manager secret holding the LiteLLM configuration and
    proxy master key.

    Required, and scoped to this single secret rather than "secretsmanager:*".
    The container has no legitimate use for the RDS master user secret or the
    ECR pull-through credentials, both of which live in the same account and
    service, so a wildcard here would widen the blast radius of a compromised
    container to everything this stack keeps in Secrets Manager.

    The secret itself is not created here: it holds environment-specific
    values (upstream base URLs, model list, master key) that belong with the
    deployment, not with a reusable module.
  EOT
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:.+$", var.config_secret_arn))
    error_message = "config_secret_arn must be a Secrets Manager secret ARN."
  }
}

variable "kms_key_arn" {
  description = <<-EOT
    Optional customer-managed KMS key encrypting config_secret_arn.

    Null (the default) means the secret uses the AWS-managed
    aws/secretsmanager key, which needs no explicit grant.

    When set, the execution role gains kms:Decrypt on exactly this key. The
    key's policy must also allow the account principal to decrypt, unless the
    default key policy already does, or the read fails at task start.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn == null || can(regex("^arn:aws[a-z-]*:kms:", var.kms_key_arn))
    error_message = "kms_key_arn, when set, must be a KMS key ARN."
  }
}

variable "guardrail_arn" {
  description = <<-EOT
    ARN of the Bedrock guardrail the proxy applies to every prompt and every
    response. Pass module.<guardrail>.guardrail_arn -- the BASE ARN, without a
    /version/<n> suffix. The version is a request parameter, and scoping the
    policy to a version-scoped ARN denies every call.

    Null (the default) omits the bedrock:ApplyGuardrail statement entirely.
    That is a deliberate fail-closed default: a proxy with no guardrail
    permission fails its sanitisation step rather than forwarding an
    unguarded prompt and recording it as audited.

    The guardrail is wired at the root as module "guardrail", so supply
    module.guardrail.guardrail_arn. Omitting it produces a proxy that starts
    normally and then fails every request at the sanitisation step, which is
    the intended direction but an easy one to mistake for a broken guardrail.
  EOT
  type        = string
  default     = null
}

variable "audit_delivery_stream_arn" {
  description = <<-EOT
    ARN of the Firehose delivery stream that receives sanitised
    prompt/response records. Pass module.audit_log.delivery_stream_arn.

    Null (the default) omits the firehose:PutRecord / PutRecordBatch
    statement. Unlike the guardrail, omitting this is a supported
    configuration: a proxy that does not audit still sanitises, it just
    leaves no trail.

    Set together with audit_delivery_stream_name. The ARN scopes the IAM
    grant; the name is what the callback passes to PutRecord. One without the
    other produces either a permitted write that never happens (ARN only) or
    a write that is denied at runtime (name only), which the precondition on
    validate_gateway_iam rejects at plan time.
  EOT
  type        = string
  default     = null
}

variable "audit_delivery_stream_name" {
  description = <<-EOT
    Name of the same delivery stream, passed to the task as
    AUDIT_DELIVERY_STREAM. Pass module.audit_log.delivery_stream_name.

    PutRecord takes a name, not an ARN, so the callback cannot derive this
    from audit_delivery_stream_arn without parsing it. The root already has
    both outputs; passing both keeps the coupling explicit.

    Null with a null ARN disables auditing. Null with a set ARN is a
    configuration error and fails the plan: the grant would exist and the
    write would silently no-op because the callback checks this value before
    calling Firehose.
  EOT
  type        = string
  default     = null
}

variable "audit_write_mode" {
  description = <<-EOT
    Whether a failed audit write should fail the request or be dropped.

      "blocking"     (default) the callback re-raises a delivery failure.
                     MEASURED: this does NOT propagate. The request still
                     succeeds and the record is still lost.

                     scripts/verify-audit-blocking.sh attaches an explicit
                     Deny for firehose:PutRecord to the task role as a
                     separate inline policy (invisible to Terraform, so no
                     plan drift), sends one request, and removes the policy.
                     Run against a healthy deployment, the request returned
                     HTTP 200 with the Deny in place. LiteLLM dispatches
                     success callbacks as background tasks, so the raise from
                     firehose_audit.py never reaches the response.

                     So the name of this value describes an intent the image
                     does not implement. It is kept rather than renamed
                     because renaming it would imply a behaviour change and
                     there is none.
      "best_effort"  the failure is printed to the task log and the request
                     succeeds.

                     BOTH MODES PRINT, so this is not the more observable of
                     the two. _on_failure() prints
                     "firehose_audit: record dropped" before the blocking
                     branch re-raises, so the line appears either way and the
                     producer-side metric filter matches in both modes. What
                     the value changes is only whether an exception is raised
                     afterwards -- into a handler that discards it.

                     An earlier revision of this description claimed the
                     opposite: that best_effort produces the log line and
                     blocking re-raises "without logging it". The source
                     contradicts it -- the print precedes the branch -- and
                     the claim mattered because the producer-side alarm is a
                     metric filter over exactly that line.

    IAM is identical either way -- this is not a permission switch. The value
    is exported so the task definition can set it as AUDIT_WRITE_MODE, which
    keeps the policy and the behaviour declared in one place.

    An audit trail with holes is worse than an outage, because a gap is
    indistinguishable from a period of no traffic and cannot be detected after
    the fact. That was the argument for defaulting to "blocking".

    The measurement above removes it. Neither value fails the request, so this
    variable currently selects between two ways of logging a drop, not between
    failing closed and failing open. Do not read "blocking" as a guarantee.

    Closing the gap properly needs the callback to be awaited, which is
    LiteLLM's scheduling rather than this module's. What this module CAN do is
    detect the drop, and it does: audit-alarms.tf watches the task log for the
    callback's "record dropped" line, and modules/platform/audit-log alarms on
    AWS/Firehose DeliveryToS3.Success for the delivery half. See
    var.audit_drop_alarm_topic_arns for the notification target.
  EOT
  type        = string
  default     = "blocking"

  validation {
    condition     = contains(["blocking", "best_effort"], var.audit_write_mode)
    error_message = "audit_write_mode must be \"blocking\" or \"best_effort\"."
  }
}

variable "audit_drop_alarm_topic_arns" {
  description = <<-EOT
    SNS topics notified when the proxy drops an audit record.

    Empty (the default) still creates the alarm. It enters ALARM state and is
    visible in describe-alarms and in the console, which is how a silently
    dropped record gets noticed without anyone having set up a topic first.
    Nothing is notified until a topic is supplied.

    Two alarms cover the two failure shapes, and only one of them is here:

      this module          the callback could not call Firehose at all. A
                           CloudWatch Logs metric filter watches the task log
                           for "firehose_audit: record dropped" and alarms on
                           any occurrence. Firehose never sees these records,
                           so no AWS/Firehose metric moves.
      modules/platform/audit-log
                           Firehose accepted the record and failed to put it
                           to S3. Alarms on AWS/Firehose DeliveryToS3.Success.

    Any topic supplied must permit cloudwatch.amazonaws.com to sns:Publish, or
    the alarm fires and the notification is dropped. This module does not
    create the topic: creating it plus a confirmed subscription is not
    something a workload module should do on the operator's behalf.
  EOT
  type        = list(string)
  default     = []
}

variable "enable_model_invocation" {
  description = <<-EOT
    Whether the proxy may call Bedrock foundation models directly, in
    addition to routing to the vLLM/Ollama ASG.

    Default true. Setting it false omits both the InvokeModel grant and the
    inference-profile describe, leaving a proxy that can only forward to the
    self-hosted endpoint.

    When true, model_arns must be non-empty; there is no wildcard default.
  EOT
  type        = bool
  default     = true
}

variable "model_arns" {
  description = <<-EOT
    Foundation-model and inference-profile ARNs the proxy may invoke.

    No default and no wildcard. "Every model in the account" is a far wider
    surface than a router needs, and the caller is the only one that knows
    which models it routes to.

    Two forms are needed when a model is reached through a cross-region
    inference profile:

      arn:aws:bedrock:ap-southeast-4:<account>:inference-profile/apac.amazon.nova-lite-v1:0
      arn:aws:bedrock:*::foundation-model/amazon.nova-lite-v1:0

    The first is the profile the request names; the second is the underlying
    model in the peer region, which is invoked on the profile's behalf and
    authorised separately. Supplying only the profile produces an
    AccessDenied that looks like a missing grant rather than a partial one.

    For a self-hosted-only deployment, set enable_model_invocation = false
    and leave this empty.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for arn in var.model_arns : can(regex("^arn:aws[a-z-]*:bedrock:", arn))
    ])
    error_message = "Every entry in model_arns must be a Bedrock ARN (foundation-model or inference-profile)."
  }
}

variable "knowledge_base_id" {
  description = <<-EOT
    Optional Bedrock Knowledge Base id. Grants this task role
    bedrock:Retrieve and bedrock:RetrieveAndGenerate on that knowledge base.

    EXERCISED BY THE PROXY. The `local-grounded` model entry that
    scripts/write-litellm-config.sh emits references this knowledge base
    through a `vector_store_registry` block, and LiteLLM's vector store
    registry calls bedrock:Retrieve on it before dispatching to the named
    model. Generation stays on the self-hosted vLLM, which is why
    RetrieveAndGenerate is not the action on this path despite being granted
    alongside it. See "Knowledge-base retrieval" in README.d/03-architecture.md.

    NOT paired with enable_model_invocation. A knowledge base can be named with
    model invocation off, which is the configuration this proxy actually runs:
    `local-grounded` calls bedrock:Retrieve and then dispatches to the
    self-hosted vLLM, authorised by the upstream security-group rule rather
    than model_arns.

    An earlier revision required enable_model_invocation = true here and was
    wrong about which call this module makes -- it would have rejected a valid
    Retrieve-only deployment. See the note in main.tf where that precondition
    used to be.

    RetrieveAndGenerate is a different path, used by the evaluate Lambda rather
    than by this proxy. There the generation model IS authorised separately
    from the knowledge base, so a caller that wires RetrieveAndGenerate
    through this proxy must set enable_model_invocation and list the model in
    model_arns, or see a per-question AccessDenied inside an otherwise
    successful request.
  EOT
  type        = string
  default     = null
}

variable "container_repository_prefixes" {
  description = <<-EOT
    ECR pull-through cache prefixes the proxy pulls its image through.

    Defaults match the three caches modules/ecr_pull_through creates. The
    policy scopes to "<prefix>/*" for each, so changing a prefix at the root
    (dockerhub_ecr_repository_prefix and friends) requires passing the same
    value here or the pull fails with AccessDenied on ecr:BatchGetImage.

    An empty list produces an empty Resource list, which IAM rejects; leave
    the default unless the cache layout genuinely changed.
  EOT
  type        = list(string)
  default     = ["docker-hub", "ghcr", "ecr-public"]

  validation {
    condition     = length(var.container_repository_prefixes) > 0
    error_message = "container_repository_prefixes must contain at least one prefix; an empty list produces an IAM statement with no resources."
  }
}

# --- Network placement ------------------------------------------------------

variable "vpc_id" {
  description = "VPC the proxy, its ALB and its security groups live in."
  type        = string
}

variable "private_subnet_ids" {
  description = <<-EOT
    Private subnets the ALB and the Fargate tasks run in.

    At least two, in different AZs: an Application Load Balancer rejects an
    attachment set spanning fewer than two AZs, and a single-AZ ALB has no
    availability story.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "private_subnet_ids must contain at least 2 entries in different AZs; an ALB with a single subnet cannot be created."
  }
}

variable "container_port" {
  description = "TCP port the LiteLLM container listens on. Also the ALB target group port and the only ingress port on the task's security group."
  type        = number
  default     = 4000

  validation {
    condition     = var.container_port > 0 && var.container_port <= 65535
    error_message = "container_port must be between 1 and 65535."
  }
}

# --- ALB behaviour ----------------------------------------------------------

variable "health_check_path" {
  description = <<-EOT
    HTTP path the target group probes.

    /health/readiness, not /health/liveliness: readiness checks upstream
    connectivity and returns non-200 when the router cannot reach the model it
    is meant to serve, which is exactly what the target group needs to know.
    Liveliness only proves the process is up and would mark a task healthy
    while it could not serve a single request.

    A brief upstream outage will therefore take every task out of service
    together. That is the correct signal for this proxy: a healthy task that
    cannot answer is not useful.
  EOT
  type        = string
  default     = "/health/readiness"
}

variable "certificate_arn" {
  description = <<-EOT
    Optional ACM certificate for HTTPS on the ALB.

    Null (the default) creates an HTTP-only listener that forwards straight to
    the target group. Setting it creates a TLS listener on 443 AND rewrites
    the HTTP listener into a permanent redirect to HTTPS, so plaintext never
    reaches the task.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.certificate_arn == null || can(regex("^arn:aws[a-z-]*:acm:", var.certificate_arn))
    error_message = "certificate_arn, when set, must be an ACM certificate ARN."
  }
}

variable "alb_ingress_cidr_blocks" {
  description = <<-EOT
    CIDR blocks allowed to reach the ALB's listeners.

    Empty (the default) creates no CIDR ingress, so the ALB is unreachable
    until something supplies this or alb_ingress_security_group_ids. That is
    deliberate: a default of 0.0.0.0/0 would make this a public ALB, and the
    stack is private by design.
  EOT
  type        = list(string)
  default     = []
}

variable "alb_ingress_security_group_ids" {
  description = <<-EOT
    Security group IDs allowed to reach the ALB's listeners. Use this where
    the operator already has a security group -- a bastion, a VPN endpoint, an
    ECS service in the same VPC.

    Merged with alb_ingress_cidr_blocks rather than replacing it.
  EOT
  type        = list(string)
  default     = []
}

variable "alb_idle_timeout" {
  description = <<-EOT
    ALB idle timeout in seconds. AWS accepts 1-4000.

    This is an INACTIVITY timer, not a request timeout: a non-streamed
    generation sends no bytes while the model works, so the clock runs from
    request arrival to the single response byte. The 60 s default is too short
    for anything writing a long chain of thought, and it fails as a 504 from
    the load balancer with nothing in the proxy log naming the cause. The root
    raises it to 300.

    The full reasoning, and the cost of setting it very high, is on `aws_lb.this`
    in `alb.tf` rather than repeated here -- one authoritative copy, because two
    copies of the same explanation is how this module's comments drifted before.
  EOT
  type        = number
  default     = 60

  validation {
    condition     = var.alb_idle_timeout >= 1 && var.alb_idle_timeout <= 4000
    error_message = "alb_idle_timeout must be between 1 and 4000 (AWS limits for an ALB)."
  }
}

variable "alb_deletion_protection" {
  description = "Prevent `tofu destroy` from removing the ALB. Default false; set true in production so a stray destroy fails loudly rather than succeeding quietly."
  type        = bool
  default     = false
}

# --- Upstream ---------------------------------------------------------------

variable "upstream_security_group_id" {
  description = <<-EOT
    Security group of the app tier's inference server. Pass
    module.security_groups.sg_app.security_group_id.

    When both this and upstream_port are set, the module adds an ingress rule
    on that group allowing this proxy's security group to reach the inference
    port. Leaving it null creates the proxy without upstream access, which is
    a valid intermediate state: the ALB exists and serves 502s until the rule
    is added.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.upstream_security_group_id == null || can(regex("^sg-[0-9a-f]+$", var.upstream_security_group_id))
    error_message = "upstream_security_group_id, when set, must be a security group id (sg-...)."
  }
}

variable "upstream_port" {
  description = "Port the upstream inference server listens on. Pass module.security_groups.llm_port."
  type        = number
  default     = null

  validation {
    condition     = var.upstream_port == null || (var.upstream_port > 0 && var.upstream_port <= 65535)
    error_message = "upstream_port, when set, must be between 1 and 65535."
  }
}

# --- Compute ----------------------------------------------------------------

variable "container_image" {
  description = <<-EOT
    Full image reference, including tag or digest.

    Resolved through the ECR pull-through cache rather than the upstream
    registry, which is what the ECR grants on the task execution role are
    scoped to. At the root it is built as the GHCR cache URL followed by
    /berriai/litellm:<tag>.

    Prefer a digest (image@sha256:...) over a moving tag. A tag such as
    main-stable can change under you, and a rebuild then picks up different
    code without any Terraform diff to review.
  EOT
  type        = string

  validation {
    condition     = length(trimspace(var.container_image)) > 0
    error_message = "container_image must not be empty."
  }
}

variable "task_cpu" {
  description = <<-EOT
    Fargate task CPU units. 512 is half a vCPU, and it is the module default.

    It is NOT the cheapest legal pair with 2048 MB. Fargate accepts 256
    units with 2048 MB, and that is cheaper still. 512 is the lowest this
    module will default to, for the startPeriod reason given below -- not the
    lowest Fargate permits. An earlier revision of this line said "cheapest",
    which would have argued for 256.

    It is NOT the size the root runs, and an earlier revision of this
    description called it "the smallest size that comfortably runs a Python
    ASGI proxy", which the root's measurement contradicts. The root sets
    litellm_task_cpu to 1024 because the 120 s startPeriod has to cover
    LiteLLM's import graph -- FastAPI, Uvicorn, Pydantic and the provider SDK
    tree -- and on a shared half-vCPU a cold start can approach that.

    Note what CPU does not do here: the startup failure this stack actually
    hit was a memory ceiling, fixed by litellm_task_memory at 2048. Adding CPU
    does not stop a hard memory limit from SIGKILLing the process. The two
    variables were raised for different reasons and only one of them was the
    OOM.

    512 remains legal and is the module default, so a direct consumer gets the
    pair whose cold start the 120 s startPeriod can cover; the root overrides
    it with 1024. "Working" here means "meets the startPeriod", not "cheapest"
    -- 256 with 2048 is cheaper and this module accepts it, which is why the
    paragraph above distinguishes the two. The pairing itself is checked at
    plan time by validate_gateway_iam.
  EOT
  type        = number
  default     = 512

  validation {
    condition     = contains([256, 512, 1024, 2048, 4096, 8192, 16384], var.task_cpu)
    error_message = "task_cpu must be one of the Fargate-supported values: 256, 512, 1024, 2048, 4096, 8192, 16384."
  }
}

variable "task_memory" {
  description = <<-EOT
    Fargate task memory in MiB. Must be a valid pairing for task_cpu.

    That pairing is NOT checked by a variable validation, and this description
    used to point at var.task_cpu's for it. A validation cannot reference
    another variable, so the CPU-side condition only lists legal CPU values
    and says nothing about memory. The pairing is enforced by the precondition
    on validate_gateway_iam in main.tf, which can see both and which spells
    out the full set of legal pairs.

    Default 2048, matching the root. It was 1024, described as "the smallest
    that is not memory-starved" -- that was wrong, and measurably so. The root
    raised litellm_task_memory to 2048 after the container was OOM-killed with
    exit code 137 at 1024, before it had served a request. LiteLLM's import
    graph alone -- FastAPI, Uvicorn, Pydantic and the provider SDK tree -- is
    enough to reach a 1 GiB hard limit at startup.

    The old default was worse than merely too small. The root overrode it, so
    the root worked while a direct module consumer with no override got a task
    that started and was then SIGKILLed. Two defaults disagreeing about the
    same image reads as a flaky deployment rather than as a configuration
    error, which is why this now matches the value that is known to work.

    1024 remains legal because it is the cheapest pair for task_cpu = 512, but
    it is not a working value for this image. Use 2048 or more unless you have
    measured otherwise.
  EOT
  type        = number
  default     = 2048
}

variable "cpu_architecture" {
  description = <<-EOT
    Task CPU architecture: "ARM64" (Graviton) or "X86_64".

    ARM64 is materially cheaper per vCPU-hour, but Fargate does not fall back.
    If the image manifest carries no arm64 variant the task fails at pull with
    "image does not support platform", which reads like a registry fault
    rather than an architecture mismatch. Check first:

      docker manifest inspect <image> \
        | jq -r '.manifests[].platform.architecture' | sort -u
  EOT
  type        = string
  default     = "ARM64"

  validation {
    condition     = contains(["ARM64", "X86_64"], var.cpu_architecture)
    error_message = "cpu_architecture must be \"ARM64\" or \"X86_64\"."
  }
}

variable "desired_count" {
  description = "Number of tasks behind the ALB. Two gives a rolling deployment with no gap; one is cheaper and makes every image change a brief outage. Ignored after creation."
  type        = number
  default     = 2

  validation {
    condition     = var.desired_count >= 1
    error_message = "desired_count must be at least 1; the service is fronted by an ALB and zero tasks makes it unreachable."
  }
}

variable "health_check_grace_period_seconds" {
  description = <<-EOT
    Seconds ECS allows a new task to register healthy with the target group
    before the deployment circuit breaker treats it as failed.

    Default 180, raised from 60 because 60 cannot work. The arithmetic, with
    the target group settings in alb.tf:

      interval            30 s per check
      healthy_threshold   2 consecutive successes to go healthy

    so a task whose process answers at t=0 is not HEALTHY until t=60 -- which
    is the same instant the grace period expires. Any nonzero startup time
    therefore misses the window, and LiteLLM's is far from zero: it parses its
    config at startup and imports FastAPI, Uvicorn, Pydantic and the provider
    SDK tree first, which on a shared vCPU is tens of seconds.

    Because service.tf enables the circuit breaker (enable = true,
    rollback = true) the consequence is not a slow deploy but a rolled-back
    one: ECS replaces a task that was about to pass, and the service events
    name the health check rather than the timing. That reads as a broken proxy.

    180 gives a cold start roughly 120 s to bind plus the 60 s of health
    checks. A generous window costs only that a genuinely broken task takes
    longer to be replaced.

    Lowering healthy_threshold to 1 would also fit inside 60 s and is the wrong
    fix: one passing check is not evidence of a serving task, and it makes the
    target group flap on a partially-initialised proxy.
  EOT
  type        = number
  default     = 180

  validation {
    condition     = var.health_check_grace_period_seconds >= 0
    error_message = "health_check_grace_period_seconds must not be negative."
  }
}

variable "enable_execute_command" {
  description = <<-EOT
    Enable ECS Exec on the service, so a shell can be opened in a running
    task with `aws ecs execute-command`.

    Off by default. It is a diagnostic capability, not a runtime one: it lets
    anyone with ecs:ExecuteCommand in this account run arbitrary commands as
    the task role, inside the task's network namespace. Leave it off except
    while investigating.

    It exists because LiteLLM's error handling defeats every external
    diagnostic. Its guardrail hooks catch botocore's ClientError and re-raise
    their own exception with type=permission_error and code=403 whatever the
    underlying AWS error was, so an IAM denial, a ValidationException and a
    missing-authentication-token all produce an identical response body and
    an identical log line at INFO. The request LiteLLM sent is logged at
    DEBUG, but not the response it got back.

    A shell in the task answers a narrower question than it appears to: does
    the AWS call work at all under this role. It does NOT reproduce LiteLLM's
    failure -- when the guardrail 403 was finally explained, the equivalent
    boto3 call under the task role succeeded (action=NONE) while LiteLLM's own
    call failed. See the longer note on the root
    litellm_enable_execute_command variable.

    Requires the task role to hold the four ssmmessages actions, which are
    added to its policy when this is true.

    A CHANGE HERE DOES NOT REACH RUNNING TASKS. enableExecuteCommand is a
    service attribute applied when a task is started, not a property of the
    task definition, so flipping it updates the service and leaves the
    existing tasks exactly as they were. The symptom is

      InvalidParameterException: The execute command failed because execute
      command was not enabled when the task was run or the execute command
      agent isn't running

    which reads like a broken role or a missing agent and is neither. After
    apply, force a deployment so the tasks are recreated with the flag:

      aws ecs update-service \
        --cluster <cluster> --service <service> --force-new-deployment

    Confirm per-task rather than per-service before retrying:

      aws ecs describe-tasks --cluster <cluster> --tasks <arn> \
        --query 'tasks[0].enableExecuteCommand'

    Related: an instance recycled for a different reason -- an image tag
    change, a task_memory bump -- picks the flag up incidentally, which makes
    this look intermittent.
  EOT
  type        = bool
  default     = false
}

# --- Cluster ----------------------------------------------------------------

variable "create_cluster" {
  description = "Create an ECS cluster in this module. Set false to attach to an existing one, naming it in cluster_name."
  type        = bool
  default     = true
}

variable "cluster_name" {
  description = "Name of the ECS cluster. Null (the default) derives \"<name_prefix>-cluster\" when create_cluster is true, and is required when it is false."
  type        = string
  default     = null

  validation {
    # The precondition on validate_gateway_iam tests `var.cluster_name != null`,
    # so an empty string passes it. The data source read then fails with
    # "cluster not found" for a name that was never intended. This rejects the
    # empty case at the same layer as the null case.
    condition     = var.cluster_name == null || length(trimspace(var.cluster_name)) > 0
    error_message = "cluster_name, when set, must be a non-empty string. Leave it null to derive \"<name_prefix>-cluster\" (create_cluster = true), or supply a real cluster name (create_cluster = false)."
  }
}

variable "enable_container_insights" {
  description = "Enable CloudWatch Container Insights on the cluster. It is billed per metric, so it is off by default; turn it on when you need task-level CPU and memory history rather than just service events."
  type        = bool
  default     = false
}

variable "log_retention_days" {
  description = "Retention for the task's CloudWatch log group, /aws/ecs/<name_prefix>. The group is created here because the execution role deliberately lacks logs:CreateLogGroup."
  type        = number
  default     = 14

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value CloudWatch Logs accepts: 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288 or 3653."
  }
}

variable "log_level" {
  description = <<-EOT
    Log level for the LiteLLM process, passed as LITELLM_LOG.

    "INFO" (the default) logs requests and errors. INFO is not enough to
    diagnose a failed guardrail hook, because LiteLLM's error mapping is
    lossy: it catches the botocore ClientError and re-raises its own
    exception with type=permission_error and code=403 regardless of the
    underlying AWS error code, and the original message never reaches the
    task log. That is why a guardrail failure looks identical whether the
    cause is an IAM denial, a malformed request or a missing parameter.

    "DEBUG" logs the request LiteLLM sent -- URL, headers and JSON body --
    which is enough to confirm the body is well formed. It does NOT log the
    underlying botocore exception.

    That was measured on this deployment: with DEBUG set, LiteLLM logged the
    request it sent and the URL it posted to, then re-raised its own wrapper
    with the exception absent from the task log. An earlier revision of this
    description claimed DEBUG revealed it, and the claim sent at least one
    investigation looking for a log line that is never emitted.

    Turn it on to diagnose, then set it back. DEBUG logs full request and
    response bodies to CloudWatch, including prompt content, which is the
    same material the audit-log path exists to handle deliberately rather
    than incidentally.

    LiteLLM reads this at import time, so a change produces a new task
    definition revision and ECS rolls the service automatically. No secret
    update and no image change is involved.
  EOT
  type        = string
  default     = "INFO"

  validation {
    condition     = contains(["DEBUG", "INFO", "WARNING", "ERROR"], var.log_level)
    error_message = "log_level must be one of DEBUG, INFO, WARNING or ERROR."
  }
}

# --- Preconditions ----------------------------------------------------------

variable "config_secret_version_written" {
  description = <<-EOT
    Whether the configuration secret actually holds a value. Pass
    module.litellm_config_secret.version_written.

    False means the container exists but is empty. The task would start, fetch
    an empty string, and abort at config parse -- after which the ECS service
    spends several minutes rolling back through the circuit breaker before
    reporting anything that points at the cause.

    THE GATE DOES NOT FIRE FOR THAT CASE, and an earlier revision of this
    description claimed it turned the above into a plan error naming the
    command. It does not, for two reasons:

      - The default is true, so the condition short-circuits and the
        precondition is never evaluated. It exists for a caller that sets this
        false deliberately, not for the out-of-band-populated case.
      - When the secret genuinely has no version, the data source in main.tf
        fails first, with "can't find the specified secret value for staging
        label: AWSCURRENT". That names neither this variable nor the command
        that fixes it.

    The recovery is the two-phase first apply documented in
    README.d/01-overview.md: target the secret module, populate it, apply the
    rest.
  EOT
  type        = bool
  default     = true
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
