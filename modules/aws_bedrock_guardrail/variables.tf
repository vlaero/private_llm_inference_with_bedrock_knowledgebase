variable "name" {
  description = "Name of the Amazon Bedrock guardrail."
  type        = string
}

variable "description" {
  description = "Description of the guardrail."
  type        = string
  default     = null
}

variable "blocked_input_messaging" {
  description = "Message returned when user input is blocked by the guardrail."
  type        = string
}

variable "blocked_outputs_messaging" {
  description = "Message returned when model output is blocked by the guardrail."
  type        = string
}

variable "kms_key_arn" {
  description = "Optional KMS key ARN used to encrypt the guardrail at rest."
  type        = string
  default     = null
}

variable "content_filters" {
  description = "List of content filter rules, including standard harm categories and PROMPT_ATTACK."
  type = list(object({
    type             = string # SEXUAL, VIOLENCE, HATE, INSULTS, MISCONDUCT, PROMPT_ATTACK
    input_strength   = string # NONE, LOW, MEDIUM, HIGH
    output_strength  = string # NONE, LOW, MEDIUM, HIGH (use NONE for PROMPT_ATTACK)
    input_action     = optional(string) # BLOCK, NONE
    output_action    = optional(string) # BLOCK, NONE
    input_enabled    = optional(bool)
    output_enabled   = optional(bool)
    input_modalities = optional(list(string))  # TEXT, IMAGE
    output_modalities = optional(list(string)) # TEXT, IMAGE
  }))
  default = []
}

variable "denied_topics" {
  description = "List of denied topics to block."
  type = list(object({
    name       = string
    definition = string
    examples   = optional(list(string), [])
  }))
  default = []
}

variable "pii_entities" {
  description = "List of PII entities to block or anonymize."
  type = list(object({
    type          = string # e.g., EMAIL, PHONE, NAME, US_SSN, CREDIT_DEBIT_CARD_NUMBER
    action        = string # BLOCK or ANONYMIZE
    input_action  = optional(string)
    output_action = optional(string)
    input_enabled = optional(bool)
    output_enabled = optional(bool)
  }))
  default = []
}

variable "regex_entities" {
  description = "List of custom regex patterns for sensitive information."
  type = list(object({
    name          = string
    pattern       = string
    action        = string # BLOCK or ANONYMIZE
    description   = optional(string)
    input_action  = optional(string)
    output_action = optional(string)
    input_enabled = optional(bool)
    output_enabled = optional(bool)
  }))
  default = []
}

variable "publish_version" {
  description = "Whether to publish an immutable guardrail version."
  type        = bool
  default     = true
}

variable "version_description" {
  description = "Description recorded on the published guardrail version."
  type        = string
  default     = null
}

variable "skip_destroy_version" {
  description = "Retain the published guardrail version in AWS if Terraform destroys or replaces the version resource."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags applied to the guardrail."
  type        = map(string)
  default     = {}
}
