# platform/litellm-config-secret/variables.tf

variable "project" {
  description = "Project name"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "kms_key_arn" {
  description = <<-EOT
    Optional customer-managed KMS key encrypting the secret.

    Null (the default) uses the AWS-managed aws/secretsmanager key, which is
    encrypted at rest and needs no explicit grant.

    When set, the key's policy must allow the Fargate task execution role to
    kms:Decrypt, in addition to the identity-based grant that module
    modules/workloads/litellm-gateway adds when it is given the same ARN.
    Missing either side produces a task that starts and then fails its
    secrets fetch, which reads like a permissions problem on the secret
    itself.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn == null || can(regex("^arn:aws[a-z-]*:kms:", var.kms_key_arn))
    error_message = "kms_key_arn, when set, must be a KMS key ARN."
  }
}

variable "config_json" {
  description = <<-EOT
    Optional JSON body to write as the secret's current version.

    Null (the default) creates the secret container with no version. That is
    the recommended state: the real configuration contains a proxy master
    key, and anything passed here is stored in Terraform state in plaintext
    as well as in Secrets Manager.

    When supplied, it must be valid JSON — the module validates that at plan
    time rather than letting Secrets Manager accept an arbitrary string that
    LiteLLM then fails to parse at startup.
  EOT
  type        = string
  default     = null
  sensitive   = true

  validation {
    condition     = var.config_json == null || can(jsondecode(var.config_json))
    error_message = "config_json, when set, must be a valid JSON document. LiteLLM parses this value directly at startup."
  }
}

variable "recovery_window_in_days" {
  description = <<-EOT
    Recovery window applied to the secret.

    0 (the default) disables the window: `tofu destroy` force-deletes the
    secret and the name is immediately reusable. Any non-zero value is a
    deletion safety net, but it also reserves the name for that many days
    after destroy, so a rebuild in the same account and region fails with
    "a secret with this name is already scheduled for deletion" until you
    restore and force-delete it, or wait.

    AWS accepts exactly 0, or 7 through 30 inclusive.
  EOT
  type        = number
  default     = 0

  validation {
    condition = (
      var.recovery_window_in_days == 0 ||
      (var.recovery_window_in_days >= 7 && var.recovery_window_in_days <= 30)
    )
    error_message = "recovery_window_in_days must be 0, or between 7 and 30 inclusive. AWS rejects values of 1-6."
  }
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
