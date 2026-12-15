#
# Two alarms for the two ways an audit record can be lost without anything
# else in the stack noticing.
#
# WHY THIS FILE EXISTS
#
# scripts/verify-audit-blocking.sh measured that AUDIT_WRITE_MODE=blocking does
# not block: with firehose:PutRecord explicitly denied on the task role, a
# request still returned HTTP 200 and the record was dropped. LiteLLM
# dispatches success callbacks as background tasks, so the callback's re-raise
# never reaches the caller. A lost record is therefore invisible in BOTH
# modes, which makes an out-of-band detector load-bearing rather than a
# nicety.
#
# TWO FAILURES, TWO DETECTORS
#
#   1. Producer-side. The callback could not call Firehose at all: an IAM
#      denial, throttling, a disabled kinesis_firehose endpoint, a region
#      mismatch. Firehose never sees the record, so no AWS/Firehose metric
#      moves at all. The only trace is the callback's own log line, which is
#      what the metric filter below watches. This is the failure the blocking
#      test actually produced, so it is the one that matters most.
#
#   2. Delivery-side. Firehose accepted the record and failed to put it to S3:
#      a bucket policy change, a deleted bucket, a denied customer-managed KMS
#      key. That lands in AWS/Firehose DeliveryToS3.Success, and the alarm for
#      it lives in the audit-log module because that module owns the stream.
#
# Neither covers "the proxy stopped serving traffic". No requests means no
# records, and both metrics stay healthy. That is a different question,
# answered by the ALB target group or the ECS service.
#
# THE LOG LINE THE FILTER MATCHES
#
# firehose_audit.py's _on_failure prints, in BOTH modes and before any
# re-raise:
#
#   firehose_audit: record dropped at <stage>: <exception repr>
#
# It prints rather than logging because the module is imported before the proxy
# configures its loggers, and it has to appear at default verbosity. That also
# makes it a stable, greppable string to build a metric on, which is the one
# thing the callback's own error handling is good for.
#
# BOTH CONTROLS ARE MEASURED.
#
# A quoted phrase in CloudWatch Logs filter syntax is an exact-substring
# match. Both directions were run against this deployment:
#
#   aws logs test-metric-filter --region ap-northeast-2 \
#     --filter-pattern '"firehose_audit: record dropped"' \
#     --log-event-messages 'firehose_audit: record dropped at success: ClientError(...)'
#
#   {"matches": [{"eventNumber": 1,
#                 "eventMessage": "firehose_audit: record dropped at success: ClientError(...)",
#                 "extractedValues": {}}]}
#
#   aws logs test-metric-filter --region ap-northeast-2 \
#     --filter-pattern '"firehose_audit: record dropped"' \
#     --log-event-messages 'File "/tmp/firehose_audit.py", line 237, in _on_failure'
#
#   {"matches": []}
#
# The negative control is the one worth having. A traceback frame carries the
# module name and the function name but not the phrase, so a filter reading
# the pattern loosely would match it -- and every frame of every LiteLLM
# traceback would then count as a dropped record, putting the alarm in ALARM
# for unrelated failures. It does not match.
#
# An earlier revision of this header said both controls had been checked when
# only the positive one had. That is the half which cannot fail: an
# exact-substring filter matching the exact substring proves the quoting is
# syntactically accepted and nothing more, so the header was asserting the
# weaker result as the stronger one.
#
# Worth re-running both if the callback's message text is ever edited, since
# the filter is a literal and will silently stop matching.

resource "aws_cloudwatch_log_metric_filter" "audit_dropped" {
  # Owned here because ecs.tf creates the log group at exactly this name. The
  # execution role deliberately lacks logs:CreateLogGroup, so the group is a
  # Terraform resource rather than something the awslogs driver makes.
  log_group_name = aws_cloudwatch_log_group.this.name
  name           = "${local.name_prefix}-audit-dropped"

  # A quoted phrase is an exact match in CloudWatch Logs filter syntax, so the
  # colon needs no escaping and the pattern cannot accidentally match a request
  # that merely mentions auditing.
  pattern = "\"firehose_audit: record dropped\""

  metric_transformation {
    name      = "AuditRecordDropped"
    namespace = "LiteLLM/Audit"
    value     = "1"

    # Log events that do not match contribute 0 rather than nothing, so the
    # metric is continuous once the task is logging. Without this the alarm
    # would sit in INSUFFICIENT_DATA between drops.
    default_value = "0"

    unit = "Count"
  }
}

resource "aws_cloudwatch_metric_alarm" "audit_dropped" {
  alarm_name        = "${local.name_prefix}-audit-records-dropped"
  alarm_description = "The LiteLLM proxy failed to write at least one audit record to Firehose. AUDIT_WRITE_MODE does not make this fail the request -- LiteLLM dispatches success callbacks as background tasks -- so no request-level symptom exists and this alarm is the only signal. The task log's 'firehose_audit: record dropped' line names the exception; the common causes are a denied firehose:PutRecord, a disabled kinesis_firehose endpoint, and a missing AUDIT_DELIVERY_STREAM."

  namespace   = "LiteLLM/Audit"
  metric_name = "AuditRecordDropped"

  # Sum, not Maximum: the metric filter emits 1 per matching log event and 0
  # per non-matching one, so Sum over the window counts drops. Maximum would
  # only ever be 0 or 1 and would report a single drop in five minutes the
  # same as five hundred.
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"

  # Not a missing-data alarm. A quiet proxy produces no matching lines, which
  # is the healthy case, and treating that as breaching would put the alarm in
  # ALARM during every idle period.
  treat_missing_data = "notBreaching"

  # Empty by default, which still creates the alarm: it enters ALARM state and
  # is visible in describe-alarms and the console. That is the same convention
  # modules/rag-pipeline uses, and it means the detector exists before anyone
  # has set up a topic.
  alarm_actions = var.audit_drop_alarm_topic_arns
  ok_actions    = var.audit_drop_alarm_topic_arns

  tags = merge(var.tags, { Component = "litellm-gateway" })
}
