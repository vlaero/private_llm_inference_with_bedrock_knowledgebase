#
# Secrets Manager container for the LiteLLM proxy configuration.
#
# The container is created here; the value is not. LiteLLM's config holds the
# upstream base URLs, the model list and the proxy master key, all of which are
# environment-specific and one of which is a credential. Writing that through
# Terraform puts it in state in plaintext, which is a worse trade than a
# one-line put-secret-value at deploy time.
#
# Populate it out of band:
#
#   aws secretsmanager put-secret-value \
#     --secret-id "$(tofu output -raw litellm_config_secret_arn)" \
#     --secret-string file://litellm-config.json
#
# var.config_json exists for the case where a caller genuinely wants the value
# managed by Terraform (an ephemeral test deployment, say). It defaults to null
# and, when null, no version resource is created at all.
#
# No secret resource policy is attached. The reader is the Fargate task
# execution role, which is granted secretsmanager:GetSecretValue on this ARN
# by identity-based IAM in modules/workloads/litellm-gateway. A resource policy
# here would grant a principal that already has the identity grant, and would
# need updating in two places whenever the reader changes.

data "aws_caller_identity" "current" {}

locals {
  # Secrets Manager names accept / _ + = . @ - and cap at 512 characters, so
  # no compaction is needed the way it is for S3 bucket names.
  secret_name = lower("${var.project}-${var.environment}-litellm-config")
}

resource "aws_secretsmanager_secret" "this" {
  name        = local.secret_name
  description = "LiteLLM proxy configuration and master key"

  # Null uses the AWS-managed aws/secretsmanager key. When a customer-managed
  # key is supplied, its policy must allow the task execution role to
  # kms:Decrypt, or the task fails at start rather than at first use.
  kms_key_id = var.kms_key_arn

  # 0 force-deletes on destroy, so the name is immediately reusable. Any
  # non-zero value reserves the name for that many days and the next apply in
  # the same account and region fails with "scheduled for deletion". Same
  # convention as modules/ecr_pull_through.
  recovery_window_in_days = var.recovery_window_in_days

  tags = merge(var.tags, {
    Purpose = "LiteLLM proxy configuration"
  })
}

# Created only when a value is supplied. An empty secret is a supported and
# preferred state: the container exists, so its ARN can be wired into the
# task definition today, and the operator fills it when the configuration is
# decided.
resource "aws_secretsmanager_secret_version" "this" {
  count = var.config_json == null ? 0 : 1

  secret_id     = aws_secretsmanager_secret.this.id
  secret_string = var.config_json
}
