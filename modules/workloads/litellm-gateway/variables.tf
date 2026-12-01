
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

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
