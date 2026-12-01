# modules/aws_bedrock_guardrail/variables.tf

variable "name" {
  description = "Name of the Amazon Bedrock guardrail. Maximum 50 characters."
  type        = string

  validation {
    condition     = length(var.name) >= 1 && length(var.name) <= 50
    error_message = "Guardrail name must be 1-50 characters."
  }
}

variable "description" {
  description = "Description of the guardrail."
  type        = string
  default     = null
}

variable "blocked_input_messaging" {
  description = "Message returned when user input is blocked by the guardrail. Surfaced to the caller, so it should not disclose which policy matched."
  type        = string
}

variable "blocked_outputs_messaging" {
  description = "Message returned when model output is blocked by the guardrail. Surfaced to the caller, so it should not disclose which policy matched."
  type        = string
}

variable "kms_key_arn" {
  description = <<-EOT
    Optional KMS key ARN used to encrypt the guardrail at rest. Null uses the
    AWS-managed key for Bedrock.

    When set, the key's resource policy must allow bedrock.amazonaws.com to
    kms:Decrypt and kms:GenerateDataKey, or the guardrail create fails. The
    module does not modify the key policy: it belongs to the account, not to
    this stack.

    A customer-managed key is what makes the guardrail's stored configuration
    (denied topic definitions, regex patterns) independently auditable.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn == null || can(regex("^arn:aws[a-z-]*:kms:", var.kms_key_arn))
    error_message = "kms_key_arn, when set, must be a KMS key ARN."
  }
}

variable "content_filters" {
  description = <<-EOT
    Content filter rules, one per harm category to check.

    type must be one of:
      SEXUAL, VIOLENCE, HATE, INSULTS, MISCONDUCT  -- harm categories, which
        may be evaluated on both the input and the output side
      PROMPT_ATTACK  -- prompt-injection detection, input-side only

    input_strength / output_strength must be NONE, LOW, MEDIUM or HIGH.
    NONE disables that direction for this rule, which is the supported way to
    express a one-sided filter.

    input_modalities / output_modalities are optional lists drawn from TEXT
    and IMAGE. Leave unset to let AWS apply its defaults.

    Note there are deliberately no *_action or *_enabled attributes here: the
    provider schema for filters_config does not expose them, unlike
    pii_entities and regex_entities. Strength is the only lever.
  EOT
  type = list(object({
    type              = string
    input_strength    = string
    output_strength   = string
    input_modalities  = optional(list(string))
    output_modalities = optional(list(string))
  }))
  default = []

  validation {
    condition = alltrue([
      for f in var.content_filters :
      contains(["SEXUAL", "VIOLENCE", "HATE", "INSULTS", "MISCONDUCT", "PROMPT_ATTACK"], f.type)
    ])
    error_message = "content_filters.type must be one of: SEXUAL, VIOLENCE, HATE, INSULTS, MISCONDUCT, PROMPT_ATTACK."
  }

  validation {
    condition = alltrue([
      for f in var.content_filters : (
        contains(["NONE", "LOW", "MEDIUM", "HIGH"], f.input_strength) &&
        contains(["NONE", "LOW", "MEDIUM", "HIGH"], f.output_strength)
      )
    ])
    error_message = "content_filters.input_strength and output_strength must be one of: NONE, LOW, MEDIUM, HIGH."
  }

  validation {
    # AWS rejects PROMPT_ATTACK with any output strength other than NONE: the
    # classifier runs on the prompt only, so there is no output-side signal to
    # grade. Catching it here turns an apply-time API error into a plan error.
    condition = alltrue([
      for f in var.content_filters : f.type != "PROMPT_ATTACK" || f.output_strength == "NONE"
    ])
    error_message = "PROMPT_ATTACK content filters must set output_strength = \"NONE\". AWS supports prompt-attack detection on the input side only."
  }

  validation {
    condition = alltrue([
      for f in var.content_filters : (
        alltrue([for m in coalesce(f.input_modalities, []) : contains(["TEXT", "IMAGE"], m)]) &&
        alltrue([for m in coalesce(f.output_modalities, []) : contains(["TEXT", "IMAGE"], m)])
      )
    ])
    error_message = "content_filters.input_modalities and output_modalities entries must be TEXT or IMAGE."
  }
}

variable "denied_topics" {
  description = <<-EOT
    Topics the guardrail should refuse to discuss.

    definition is what the underlying classifier is evaluated against, so it
    needs to describe the topic in plain language, not just repeat its name.
    A one-line definition produces an unreliable classifier; two or three
    sentences with the boundaries stated explicitly is the working size.

    examples are illustrative prompts that unambiguously belong to the topic.
    They are optional but improve precision noticeably.
  EOT
  type = list(object({
    name       = string
    definition = string
    examples   = optional(list(string), [])
  }))
  default = []

  validation {
    condition     = alltrue([for t in var.denied_topics : length(t.name) >= 1 && length(t.name) <= 100])
    error_message = "denied_topics.name must be 1-100 characters."
  }

  validation {
    condition     = alltrue([for t in var.denied_topics : length(t.definition) >= 1 && length(t.definition) <= 200])
    error_message = "denied_topics.definition must be 1-200 characters. AWS enforces a 200-character limit, which is why a topic definition has to be concise."
  }
}

variable "pii_entities" {
  description = <<-EOT
    Managed PII recognisers, one per entity type to inspect.

    type is an AWS entity name, for example EMAIL, PHONE, NAME, ADDRESS,
    US_SSN, CREDIT_DEBIT_CARD_NUMBER or IP_ADDRESS. The full list is in the
    Guardrails API reference; it changes as AWS adds recognisers, so it is not
    enumerated here as a validation.

    action is what to do on a match:
      BLOCK      reject the request or response outright
      ANONYMIZE  replace the entity with a placeholder and continue

    input_action / output_action optionally override action per direction.
    input_enabled / output_enabled optionally disable a direction entirely.
    Both pairs default to inheriting action, which is the common case.
  EOT
  type = list(object({
    type           = string
    action         = string
    input_action   = optional(string)
    output_action  = optional(string)
    input_enabled  = optional(bool)
    output_enabled = optional(bool)
  }))
  default = []

  validation {
    condition     = alltrue([for p in var.pii_entities : contains(["BLOCK", "ANONYMIZE"], p.action)])
    error_message = "pii_entities.action must be BLOCK or ANONYMIZE."
  }

  validation {
    condition = alltrue([
      for p in var.pii_entities : (
        p.input_action == null || contains(["BLOCK", "ANONYMIZE"], p.input_action)
        ) && (
        p.output_action == null || contains(["BLOCK", "ANONYMIZE"], p.output_action)
      )
    ])
    error_message = "pii_entities.input_action and output_action, when set, must be BLOCK or ANONYMIZE."
  }
}

variable "regex_entities" {
  description = <<-EOT
    Custom pattern-based sensitive information rules.

    pattern is a RE2 regular expression, not a PCRE one. RE2 has no
    backreferences and no lookarounds; both are common in patterns copied from
    other tools and both fail here with an AWS-side validation error. AWS also
    caps the pattern at 100 characters, which is short enough that complex
    validation logic generally has to become several simpler patterns.

    action is BLOCK or ANONYMIZE, with the same per-direction overrides as
    pii_entities.
  EOT
  type = list(object({
    name           = string
    pattern        = string
    action         = string
    description    = optional(string)
    input_action   = optional(string)
    output_action  = optional(string)
    input_enabled  = optional(bool)
    output_enabled = optional(bool)
  }))
  default = []

  validation {
    condition     = alltrue([for r in var.regex_entities : contains(["BLOCK", "ANONYMIZE"], r.action)])
    error_message = "regex_entities.action must be BLOCK or ANONYMIZE."
  }

  validation {
    condition = alltrue([
      for r in var.regex_entities : (
        r.input_action == null || contains(["BLOCK", "ANONYMIZE"], r.input_action)
        ) && (
        r.output_action == null || contains(["BLOCK", "ANONYMIZE"], r.output_action)
      )
    ])
    error_message = "regex_entities.input_action and output_action, when set, must be BLOCK or ANONYMIZE."
  }

  validation {
    condition     = alltrue([for r in var.regex_entities : length(r.pattern) >= 1 && length(r.pattern) <= 100])
    error_message = "regex_entities.pattern must be 1-100 characters. AWS enforces a 100-character limit on guardrail regex patterns, which is why several short patterns are usually needed rather than one long one."
  }

  validation {
    condition     = alltrue([for r in var.regex_entities : length(r.name) >= 1 && length(r.name) <= 100])
    error_message = "regex_entities.name must be 1-100 characters."
  }
}

variable "banned_words" {
  description = <<-EOT
    Exact or substring terms to block outright, in both directions.

    Matching is case-insensitive. A single-word entry matches that word; a
    multi-word entry matches the phrase as a contiguous substring, so
    "credit card" also matches "my credit card number".

    This is the only fully deterministic control in the guardrail — no model
    inference, no per-token cost, no false positives on paraphrase. It belongs
    in the guardrail even when the semantic controls above are configured,
    because it is the one thing that behaves identically at every load level.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for w in var.banned_words : trimspace(w) != ""])
    error_message = "banned_words entries must not be empty or whitespace-only."
  }
}

variable "publish_version" {
  description = <<-EOT
    Whether to publish an immutable numbered version of the guardrail.

    A proxy should pin to a published version rather than DRAFT. DRAFT changes
    the moment the guardrail body is edited, so a request can be evaluated
    against a policy that was different a second earlier — impossible to
    correlate with a log entry and impossible to roll back cleanly. A
    published version is a stable identifier.

    Setting this false is reasonable while developing: the module still
    returns the DRAFT identifier, and switching to true later publishes a
    version from whatever the guardrail body has become.
  EOT
  type        = bool
  default     = true
}

variable "version_description" {
  description = "Description recorded on the published guardrail version. Useful for recording why this particular version exists, since versions accumulate."
  type        = string
  default     = null
}

variable "skip_destroy_version" {
  description = <<-EOT
    Retain the published guardrail version in AWS if Terraform destroys or
    replaces the version resource.

    Default true. Two consequences worth knowing:

      - Replacing the guardrail body creates a new version and leaves the old
        one in AWS. Every apply that changes a policy therefore adds a
        version, and they are not cleaned up automatically.
      - tofu destroy on the whole stack also leaves the versions behind,
        because skip_destroy applies to destroy as well as replace.

    Setting this false deletes the version on replace, which breaks any caller
    still pinned to it — the opposite of what immutable versioning is for. The
    version accumulation is the correct trade; prune old versions with the
    Bedrock API if the account-level limit becomes a constraint.
  EOT
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags applied to the guardrail. Versions are not taggable; these are what Cost Explorer attributes ApplyGuardrail text-unit charges to."
  type        = map(string)
  default     = {}
}
