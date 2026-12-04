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
    ARN of the Bedrock guardrail the proxy applies to every prompt and
    response. Pass module.<guardrail>.guardrail_arn -- the BASE ARN, without
    a /version/<n> suffix. The version is a request parameter, and scoping the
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
  EOT
  type        = string
  default     = null
}

variable "audit_write_mode" {
  description = <<-EOT
    Whether a failed audit write should fail the request or be dropped.

      "blocking"     (default) the request fails if Firehose rejects the
                     record. Chosen as the default because an audit trail with
                     holes is worse than an outage: a gap is indistinguishable
                     from a period of no traffic, so it cannot be detected
                     after the fact.
      "best_effort"  the request succeeds and the failure is logged.

    IAM is identical either way -- this is not a permission switch. The value
    is exported so the task definition can set it as AUDIT_WRITE_MODE, which
    keeps the policy and the behaviour declared in one place.
  EOT
  type        = string
  default     = "blocking"

  validation {
    condition     = contains(["blocking", "best_effort"], var.audit_write_mode)
    error_message = "audit_write_mode must be \"blocking\" or \"best_effort\"."
  }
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
    Optional Bedrock Knowledge Base id, for a proxy that performs retrieval
    itself rather than leaving it to the client.

    Null (the default) omits the RetrieveAndGenerate grant. Setting it enables
    a route where the caller posts a question and the proxy returns a grounded
    answer with citations.

    Read the generation-model caveat before enabling it: RetrieveAndGenerate
    invokes a model on the caller's behalf, and that invocation is NOT covered
    by the model_arns grant unless the same model also appears there. The
    symptom is a per-question AccessDenied inside an otherwise successful
    request.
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
  description = "ALB idle timeout in seconds. AWS accepts 1-4000."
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
  description = "Fargate task CPU units. 512 is half a vCPU and is the smallest size that comfortably runs a Python ASGI proxy."
  type        = number
  default     = 512

  validation {
    condition     = contains([256, 512, 1024, 2048, 4096, 8192, 16384], var.task_cpu)
    error_message = "task_cpu must be one of the Fargate-supported values: 256, 512, 1024, 2048, 4096, 8192, 16384."
  }
}

variable "task_memory" {
  description = "Fargate task memory in MiB. Must be a valid pairing for task_cpu; 1024 with 512 is the smallest that is not memory-starved."
  type        = number
  default     = 1024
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
  description = "Seconds ECS allows a new task to pass the target group health check before treating it as unhealthy. Covers LiteLLM's config parse at startup."
  type        = number
  default     = 60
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

# --- Preconditions ----------------------------------------------------------

variable "config_secret_version_written" {
  description = <<-EOT
    Whether the configuration secret actually holds a value. Pass
    module.litellm_config_secret.version_written.

    False means the container exists but is empty. The task would start, fetch
    an empty string, and abort at config parse -- after which the ECS service
    spends several minutes rolling back through the circuit breaker before
    reporting anything that points at the cause.

    The gate in validate_gateway_iam turns that into a plan error naming the
    command to run. Defaults to true so a caller that populates the secret
    entirely out of band, and does not track it in Terraform, is not blocked.
  EOT
  type        = bool
  default     = true
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
