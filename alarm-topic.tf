#
# Optional SNS topic for this stack's CloudWatch alarms, and the merge that
# points every alarm at whatever notification path the operator chose.
#
# WHY THIS IS OPT-IN AND NOT THE DEFAULT
#
# An alarm with no subscriber is still useful: it enters ALARM state and is
# visible in describe-alarms and the console, which is how a silently dropped
# audit record or a failed pipeline execution gets noticed without any
# plumbing. Creating a topic by default would add a resource nobody asked for
# and would imply a delivery guarantee the stack cannot make -- email in
# particular depends on the recipient confirming a link, and AWS deletes an
# unconfirmed subscription after three days.
#
# WHY A MERGED LOCAL RATHER THAN ONE VARIABLE
#
# Three modules create alarms: modules/platform/audit-log (Firehose delivery),
# modules/workloads/litellm-gateway (producer-side audit drop) and
# modules/rag-pipeline (execution failure, non-empty DLQ). They take separate
# variables because they were written at different times, and folding them
# into one would break their interfaces. local.alarm_topic_arns is what lets a
# single decision at the root reach all of them without that rewrite.

data "aws_caller_identity" "current" {}

locals {
  # distinct() because the same ARN can arrive from both sources -- an
  # operator who passes their shared topic to audit_alarm_sns_topic_arns AND
  # sets create_alarm_topic would otherwise hand each alarm a set containing
  # the topic twice. alarm_actions is a set so AWS would collapse it anyway,
  # but the plan reads better without the duplicate.
  alarm_topic_arns = distinct(concat(
    var.audit_alarm_sns_topic_arns,
    var.create_alarm_topic ? [aws_sns_topic.alarms[0].arn] : [],
  ))
}

resource "aws_sns_topic" "alarms" {
  count = var.create_alarm_topic ? 1 : 0

  name = "${var.project}-${var.environment}-alarms"

  tags = merge(var.tags, { Purpose = "CloudWatch alarm notifications" })
}

# The default topic policy -- owner can do everything -- is discarded the
# moment this resource exists, which is why the owner statement is repeated
# here rather than left implicit. Without it the topic works but becomes
# unmanageable from the console.
resource "aws_sns_topic_policy" "alarms" {
  count = var.create_alarm_topic ? 1 : 0

  arn = aws_sns_topic.alarms[0].arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Keeps the topic usable by the account that owns it. aws:SourceOwner
        # restricts the grant to this account, so the statement cannot become
        # a general "any AWS principal" permission if the ARN is ever copied
        # into another account's policy.
        Sid    = "AllowOwnerAccount"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action = [
          "sns:GetTopicAttributes",
          "sns:SetTopicAttributes",
          "sns:AddPermission",
          "sns:RemovePermission",
          "sns:DeleteTopic",
          "sns:Subscribe",
          "sns:ListSubscriptionsByTopic",
          "sns:Publish",
        ]
        Resource = aws_sns_topic.alarms[0].arn
        Condition = {
          StringEquals = {
            "aws:SourceOwner" = data.aws_caller_identity.current.account_id
          }
        }
      },
      {
        # What lets a CloudWatch alarm in this account publish to the topic.
        #
        # aws:SourceAccount is the confused-deputy guard: without it, an alarm
        # in any other account that names this topic ARN could publish to it,
        # which is a notification channel an attacker does not otherwise have.
        Sid    = "AllowCloudWatchAlarmsToPublish"
        Effect = "Allow"
        Principal = {
          Service = "cloudwatch.amazonaws.com"
        }
        Action   = "sns:Publish"
        Resource = aws_sns_topic.alarms[0].arn
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      },
    ]
  })
}

resource "aws_sns_topic_subscription" "alarm_email" {
  for_each = var.create_alarm_topic ? toset(var.alarm_email_subscriptions) : toset([])

  topic_arn = aws_sns_topic.alarms[0].arn
  protocol  = "email"
  endpoint  = each.value
}

output "alarm_topic_arn" {
  description = "ARN of the alarm topic created by this configuration, or null when create_alarm_topic is false. Null rather than an empty string so `tofu output -raw alarm_topic_arn` fails rather than printing nothing when the topic does not exist."
  value       = var.create_alarm_topic ? aws_sns_topic.alarms[0].arn : null
}
