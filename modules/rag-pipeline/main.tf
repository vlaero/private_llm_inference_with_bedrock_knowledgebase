# modules/rag-pipeline/main.tf

# Get current AWS Account ID
data "aws_caller_identity" "current" {}

locals {
  # S3 ARNs are region-less and account-less: "arn:aws:s3:::bucket-name". The
  # bucket module returns exactly that, so trimming the prefix yields the
  # bucket name. Split on "/" so a caller that appended an object key still
  # resolves to the bucket name rather than "bucket/key".
  results_bucket_name = element(split("/", trimprefix(var.results_bucket_arn, "arn:aws:s3:::")), 0)

  # Derive a concrete object ARN from the s3:// URI so the IAM policy can pin
  # to a single object rather than the whole bucket. The regex captures the
  # bucket name up to the first "/", which is the only place an s3:// URI can
  # legally put it.
  golden_dataset_bucket = regex("^s3://([^/]+)/", var.golden_dataset_s3_uri)[0]
  golden_dataset_key    = replace(var.golden_dataset_s3_uri, "s3://${local.golden_dataset_bucket}/", "")
  golden_dataset_arn    = "arn:aws:s3:::${local.golden_dataset_bucket}/${local.golden_dataset_key}"

  # Same derivation for the optional second dataset.
  #
  # try() rather than a null test before the regex: regex() raises on a null
  # input instead of returning null, so a guarded form would need the test
  # wrapped around a call that still reads backwards next to
  # golden_dataset_bucket above. try() has the same effect in one expression
  # and additionally turns a malformed URI into null -- which the root's
  # validation already rejects earlier, so it cannot reach here in practice.
  #
  # A null bucket makes key and arn null too, and every consumer below
  # (the IAM resource list, the separation guard, the Lambda environment)
  # treats null as "no second dataset" without a further test.
  out_of_corpus_dataset_bucket = try(regex("^s3://([^/]+)/", var.out_of_corpus_dataset_s3_uri)[0], null)
  out_of_corpus_dataset_key = (
    local.out_of_corpus_dataset_bucket == null
    ? null
    : replace(
        var.out_of_corpus_dataset_s3_uri,
        "s3://${local.out_of_corpus_dataset_bucket}/",
        ""
      )
  )
  out_of_corpus_dataset_arn = (
    local.out_of_corpus_dataset_bucket == null
    ? null
    : "arn:aws:s3:::${local.out_of_corpus_dataset_bucket}/${local.out_of_corpus_dataset_key}"
  )

  ##########################################################################
  # Golden-dataset separation guard
  ##########################################################################
  # The evaluation dataset must not be reachable by the knowledge base. If it
  # were, the reference answers would be embedded into the vector store and
  # become retrievable, so the evaluation would be scoring the pipeline
  # against its own corpus: a self-fulfilling benchmark. Every number in the
  # report would still look plausible, which is what makes it dangerous.
  #
  # This guard only applies when the golden dataset lives in the ingestion
  # bucket. A dataset in a separate bucket is unreachable by construction and
  # needs no prefix discipline.
  #
  # An empty ingestion_prefix means "the whole bucket", which necessarily
  # includes the golden object -- so it is flagged too, not treated as
  # "unset".
  golden_in_ingestion_bucket = local.golden_dataset_bucket == var.ingestion_bucket_name

  golden_inside_ingestion_prefix = (
    local.golden_in_ingestion_bucket
    && (
      var.ingestion_prefix == ""
      || startswith(local.golden_dataset_key, var.ingestion_prefix)
    )
  )

  # Same guard for the optional second dataset. The consequence is different
  # from the golden case: not self-scoring, but a false over-retrieval
  # signal. An embedded out-of-corpus set becomes answerable, the items that
  # should return zero citations start returning citations, and the ungrounded
  # pass rate falls -- which reads as "the retriever grounds everything"
  # rather than "the test set was ingested". Guarded on null via
  # out_of_corpus_in_ingestion_bucket so a deployment without the variable
  # short-circuits to false here and the precondition below passes.
  out_of_corpus_in_ingestion_bucket = (
    local.out_of_corpus_dataset_bucket != null
    && local.out_of_corpus_dataset_bucket == var.ingestion_bucket_name
  )
  out_of_corpus_inside_ingestion_prefix = (
    local.out_of_corpus_in_ingestion_bucket
    && (
      var.ingestion_prefix == ""
      || startswith(local.out_of_corpus_dataset_key, var.ingestion_prefix)
    )
  )

  # EventBridge key filter list, built rather than hard-coded.
  #
  # An empty ingestion_key_suffixes yields a prefix-only filter, which matches
  # every object under the prefix regardless of extension. That is the desired
  # default now that the corpus is not PDF-only: the suffix list exists only to
  # narrow triggering for callers that need it, not as a security control.
  #
  # IMPORTANT: this filter decides WHEN a job starts, not WHAT it ingests.
  # StartIngestionJob always re-syncs the whole data source, so an object that
  # does not match this filter is still ingested -- it just waits for the next
  # matching upload. The data source's inclusion_prefixes (set in the knowledge
  # base module, derived from the same ingestion_prefix variable) is the
  # control that actually bounds scope.
  ingestion_key_filters = concat(
    [{ prefix = var.ingestion_prefix }],
    [for suffix in var.ingestion_key_suffixes : { suffix = suffix }],
  )

  # Cross-region inference profile IDs carry a geographic prefix -- see
  # https://docs.aws.amazon.com/bedrock/latest/userguide/cross-region-inference.html.
  # They are not foundation-model IDs: the ARN shape differs (inference-profile
  # resource, with an account segment, versus foundation-model with an empty
  # account segment), and the IAM action targets the profile rather than the
  # model.
  inference_profile_prefixes = ["us.", "eu.", "apac.", "us-gov."]

  is_inference_profile_id = anytrue([
    for prefix in local.inference_profile_prefixes :
    startswith(var.evaluation_model_id, prefix)
  ])

  # Three accepted forms for var.evaluation_model_id:
  #
  #   1. Full ARN (arn:...)              -- passed through unchanged
  #   2. Cross-region inference profile  -- an ID prefixed us./eu./apac./us-gov.,
  #                                         expanded to the inference-profile ARN
  #                                         in this account and region
  #   3. Bare foundation-model ID        -- expanded to the foundation-model ARN
  #
  # Form 2 exists because some models cannot be invoked on demand at all in
  # some regions, only through an inference profile. The Nova family in
  # ap-northeast-2 is one:
  #
  #   ValidationException: Invocation of model ID amazon.nova-lite-v1:0 with
  #   on-demand throughput isn't supported. Retry your request with the ID or
  #   ARN of an inference profile that contains this model.
  #
  # Treating the apac. form as a foundation-model ID (the previous behaviour,
  # which only distinguished arn: from everything else) produced
  # arn:aws:bedrock:<region>::foundation-model/apac.amazon.nova-lite-v1:0,
  # which does not exist -- so the shorthand silently resolved to a resource
  # the service rejects.
  evaluation_model_arn = (
    startswith(var.evaluation_model_id, "arn:")
    ? var.evaluation_model_id
    : local.is_inference_profile_id
    ? "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:inference-profile/${var.evaluation_model_id}"
    : "arn:aws:bedrock:${var.aws_region}::foundation-model/${var.evaluation_model_id}"
  )
}

############################################################################
# Validation resources
############################################################################

# Fails the plan rather than silently producing polluted evaluation numbers.
#
# Plan-time, not runtime: by the time the pipeline runs, the answers are
# already in the vector store and the only remedy is to delete and re-ingest
# the corpus. An error here names both paths and costs nothing.
resource "terraform_data" "validate_golden_dataset_separation" {
  input = {
    golden_uri        = var.golden_dataset_s3_uri
    # Included so the guards below re-fire when the optional dataset changes,
    # not only when the primary one does.
    out_of_corpus_uri = var.out_of_corpus_dataset_s3_uri
    ingestion_bucket  = var.ingestion_bucket_name
    ingestion_prefix  = var.ingestion_prefix
  }

  lifecycle {
    precondition {
      condition     = !local.golden_inside_ingestion_prefix
      error_message = "The golden dataset '${var.golden_dataset_s3_uri}' is inside the ingestion scope 's3://${var.ingestion_bucket_name}/${var.ingestion_prefix}'. Its reference answers would be embedded into the knowledge base and become retrievable, so the evaluation would score the pipeline against its own corpus. Move the dataset to a prefix outside the ingestion scope (e.g. s3://${var.ingestion_bucket_name}/golden/...) and keep the corpus under a dedicated prefix (e.g. documents/), or keep the dataset in a separate bucket."
    }

    precondition {
      # A SECOND precondition rather than extending the first, so a failure
      # names the dataset at fault.
      #
      # THE MESSAGE MUST BE TOTAL, and an earlier revision was not. It used
      #
      #   coalesce(var.out_of_corpus_dataset_s3_uri, "")
      #
      # on the reasoning that this only rendered on failure, where the URI is
      # necessarily non-null. That is not what happens: the expression is
      # evaluated while planning the resource even though the condition
      # passes, and coalesce() skips null AND the empty string, so with the
      # variable unset -- the default, and every existing deployment -- both
      # arguments are discarded and the call itself fails:
      #
      #   Call to function "coalesce" failed: no non-null, non-empty-string
      #   arguments.
      #
      # The plan dies before the guard it belongs to is consulted, so the
      # optional second dataset could not be left unset at all. A ternary has
      # no such constraint: it yields "" for a null variable and the URI
      # otherwise, whatever order things are evaluated in.
      condition     = !local.out_of_corpus_inside_ingestion_prefix
      error_message = "The out-of-corpus dataset '${var.out_of_corpus_dataset_s3_uri == null ? "" : var.out_of_corpus_dataset_s3_uri}' is inside the ingestion scope 's3://${var.ingestion_bucket_name}/${var.ingestion_prefix}'. Its questions would be embedded and become retrievable, so the items that should return zero citations would start returning citations and the ungrounded pass rate would fall -- reading as catastrophic over-retrieval when the test set was simply ingested. Move the dataset outside the ingestion scope, or to a separate bucket. Null (the default) disables this check."
    }
  }
}

# Dead-letter queue for messages that repeatedly fail processing.
#
# The start-pipeline Lambda returns a plain 200 or errors; it does not use
# batchItemFailures, so a start_execution failure marks the whole batch as
# failed and SQS redelivers it. Without a redrive target that loop continues
# until message_retention_seconds on the main queue (24 h) elapses, at which
# point the messages are silently discarded. With the redrive policy below,
# each message parks here after ingestion_events has delivered it
# maxReceiveCount times, where it is inspectable and replayable.
#
# 14 days is the SQS maximum for message_retention_seconds, chosen because
# the only reason a message reaches this queue is that something needs a
# human to look at it.
resource "aws_sqs_queue" "ingestion_events_dlq" {
  name                      = "${var.name_prefix}-kb-ingestion-events-dlq"
  message_retention_seconds = 1209600 # 14 days
  receive_wait_time_seconds = 20      # long polling for operator tooling

  tags = {
    Purpose = "Bedrock KB ingestion trigger dead-letter queue"
  }
}

resource "aws_sqs_queue" "ingestion_events" {
  name                       = "${var.name_prefix}-kb-ingestion-events"
  visibility_timeout_seconds = 300 # longer than Lambda timeout
  message_retention_seconds  = 86400
  receive_wait_time_seconds  = 10 # long polling

  # After maxReceiveCount failed receives SQS moves the message to the DLQ.
  # The Lambda either returns 200 (batch considered successful, messages
  # deleted) or the whole invocation errors (batch retried); the current
  # handler never reports per-message failures, so 3 attempts is the point at
  # which a batch that keeps failing should be parked rather than retried.
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.ingestion_events_dlq.arn
    maxReceiveCount     = 3
  })

  tags = {
    Purpose = "Bedrock KB ingestion trigger buffer"
  }
}

############################################################################
# Alarms
############################################################################
# Two alarms, one per half of the pipeline.
#
# Nothing here creates an SNS topic. Topic creation plus a confirmed
# subscription is not something a module should do on the operator's behalf,
# and an alarm with no actions is still useful: it enters ALARM state and is
# visible in describe-alarms and the console, which is how the three SQLState
# 42703 failures would have been noticed without a manual investigation.
#
# If alarm_sns_topic_arns is populated, the topic's resource policy must allow
# cloudwatch.amazonaws.com to sns:Publish.

# Any failed execution. This covers more than it appears to:
#   - RunEvaluation rejected by IAM or concurrency        -> execution FAILED
#   - load_golden_dataset() raising (bad key, denied)     -> execution FAILED
#   - IngestionJobUnsuccessful (job status FAILED/STOPPED)-> Fail state
#   - IngestionTimedOut (polling budget exhausted)        -> Fail state
#   - States.Runtime from a bad reference path            -> execution FAILED
#
# What it does NOT cover, by design: per-item RetrieveAndGenerate exceptions.
# The handler catches those and still writes a report, so the execution
# succeeds. Those surface as aggregate.failed in the report, which is a
# measurement question rather than an operational one.
#
# period 300 with Sum >= 1 means a single failure in any five-minute window
# fires. There is no meaningful "rate" for a pipeline that runs a few times a
# day.
resource "aws_cloudwatch_metric_alarm" "sfn_executions_failed" {
  alarm_name        = "${var.name_prefix}-ingest-evaluate-failed"
  alarm_description = "Ingest+evaluate pipeline execution failed. Check the execution history for the failing state and its cause; see modules/rag-pipeline/templates/ingest_evaluate.asl.json.tftpl for what each Fail state reports."

  namespace   = "AWS/States"
  metric_name = "ExecutionsFailed"

  dimensions = {
    StateMachineArn = aws_sfn_state_machine.ingest_evaluate.arn
  }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"

  # Without this a pipeline that has not run for a week sits in
  # INSUFFICIENT_DATA instead of OK, which trains people to ignore the alarm.
  treat_missing_data = "notBreaching"

  alarm_actions = var.alarm_sns_topic_arns
  ok_actions    = var.alarm_sns_topic_arns

  tags = var.tags
}

# A message reaching the DLQ means the start-pipeline Lambda failed three times
# on it. That is the one condition no execution record can show, because the
# execution was never started.
#
# Maximum rather than Sum: the metric is a gauge (how many messages are sitting
# there), not a count of events. Any value >= 1 is a batch that never ran.
resource "aws_cloudwatch_metric_alarm" "kb_ingestion_dlq_not_empty" {
  alarm_name        = "${var.name_prefix}-kb-ingestion-dlq-not-empty"
  alarm_description = "Messages in the KB ingestion dead-letter queue. The start-pipeline Lambda failed three times on a batch, so no Step Functions execution was ever started for those uploads. Inspect with: aws sqs receive-message --queue-url <dlq-url>"

  namespace   = "AWS/SQS"
  metric_name = "ApproximateNumberOfMessagesVisible"

  dimensions = {
    QueueName = aws_sqs_queue.ingestion_events_dlq.name
  }

  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = var.alarm_sns_topic_arns
  ok_actions    = var.alarm_sns_topic_arns

  tags = var.tags
}

# SQS queue policy.
#
# Counted on enable_s3_trigger because it references the EventBridge rule's
# ARN: with the trigger disabled the rule has zero instances and the inline
# ARN expansion would fail with "Invalid index" at plan time. When the trigger
# is off the queue is unused and needs no sender policy.
resource "aws_sqs_queue_policy" "allow_eventbridge" {
  count     = var.enable_s3_trigger ? 1 : 0
  queue_url = aws_sqs_queue.ingestion_events.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sqs:SendMessage"
      Resource  = aws_sqs_queue.ingestion_events.arn
      Condition = {
        ArnEquals = {
          "aws:SourceArn" = aws_cloudwatch_event_rule.s3_pdf_created[0].arn
        }
      }
    }]
  })
}

# EventBridge rule (S3 Object Created, filtered)
#
# The rule name still contains "pdf" for continuity with the deployed rule;
# the filter no longer assumes it. Changing the name would replace a resource
# that also owns the SQS target, which is not worth it for a cosmetic match.
#
# The key filter is local.ingestion_key_filters: prefix only by default, so any
# new object under ingestion_prefix triggers a job whatever its extension.
resource "aws_cloudwatch_event_rule" "s3_pdf_created" {
  count = var.enable_s3_trigger ? 1 : 0

  name        = "${var.name_prefix}-kb-pdf-created"
  description = "Trigger on new objects in the Knowledge Base ingestion prefix"

  event_pattern = jsonencode({
    source      = ["aws.s3"]
    detail-type = ["Object Created"]
    detail = {
      bucket = {
        name = [var.ingestion_bucket_name]
      }
      object = {
        key = local.ingestion_key_filters
      }
    }
  })
}

# Note: The bucket must have EventBridge notifications enabled (aws_s3_bucket_notification with eventbridge = true).
resource "aws_cloudwatch_event_target" "to_sqs" {
  count = var.enable_s3_trigger ? 1 : 0

  rule      = aws_cloudwatch_event_rule.s3_pdf_created[0].name
  target_id = "SendToSQS"
  arn       = aws_sqs_queue.ingestion_events.arn
}

############################################################################
# Lambda log groups
############################################################################
# Declared explicitly so they carry a retention policy.
#
# Without these each runtime creates its own group on first invocation, and the
# default there is no expiry at all -- CloudWatch keeps those logs forever.
# Every other log group in this repository sets a retention, including
# aws_cloudwatch_log_group.sfn further down this file.
#
# for_each rather than three resources: the names are derived from one variable
# and the only per-function difference is the suffix. Keeping them in a map also
# gives the import commands a stable key.
#
# The address MUST carry the module prefix when run from the repository root.
# This resource lives in module.rag_pipeline rather than in the root module, and
# tofu resolves import addresses relative to the root, so the short form fails
# with "resource address does not exist in the configuration" even though the
# resource is right there in this file:
#
#   tofu import 'module.rag_pipeline.aws_cloudwatch_log_group.lambda["evaluate"]' \
#     /aws/lambda/<name_prefix>-evaluate
#
# Import only groups that already exist. A Lambda creates its log group on
# first invocation, so a function that has never run has none, and the import
# fails with "Cannot import non-existent remote object" -- skip it in that case
# and let the apply create it with the retention above.
#
# The functions' IAM policies keep logs:CreateLogGroup. The runtime still calls
# it, and the call is a no-op once the group exists, so removing the grant would
# be a second change with no benefit -- and would break any function whose group
# was deleted out of band.
#
# A separate locals block from the one at the top of this file: that one is
# about evaluation-model resolution and would be harder to read with an
# unrelated map appended to it.
locals {
  lambda_log_group_names = {
    start_pipeline = "${var.name_prefix}-start-kb-pipeline"
    discover_job   = "${var.name_prefix}-discover-job"
    evaluate       = "${var.name_prefix}-evaluate"
  }
}

resource "aws_cloudwatch_log_group" "lambda" {
  for_each = local.lambda_log_group_names

  name              = "/aws/lambda/${each.value}"
  retention_in_days = var.lambda_log_retention_days

  tags = var.tags
}

# Lambda that starts Step Functions
data "archive_file" "start_pipeline" {
  type        = "zip"
  output_path = "${path.module}/start_pipeline.zip"

  source {
    content  = <<EOF
import boto3
import os
import json

sfn = boto3.client("stepfunctions")
STATE_MACHINE_ARN = os.environ["STATE_MACHINE_ARN"]

def handler(event, context):
    # event["Records"] contains the batched S3 events from SQS.
    print(f"Received batch of {len(event.get('Records', []))} messages")

    # Extract unique object keys for logging / future use. The state machine
    # itself does not need them: the ASL has the knowledge base and data
    # source IDs baked in via templatefile, and StartIngestionJob syncs the
    # whole data source rather than a per-file subset.
    keys = []
    for record in event.get("Records", []):
        # Scoped per record: one malformed message must not fail the entire
        # batch. With ReportBatchItemFailures and no batchItemFailures in the
        # response, SQS treats the whole batch as successful, so swallowing a
        # single bad body here is the intended behaviour.
        try:
            body = json.loads(record["body"])
        except Exception as e:
            print(f"Skipping malformed record: {e}")
            continue

        detail = body.get("detail", {})
        obj = detail.get("object", {})
        if "key" in obj:
            keys.append(obj["key"])

    unique_keys = sorted(set(keys))
    input_payload = {
        "trigger": "s3-batch",
        "object_keys": unique_keys,
        "count": len(unique_keys),
    }

    response = sfn.start_execution(
        stateMachineArn=STATE_MACHINE_ARN,
        input=json.dumps(input_payload),
    )

    return {
        "statusCode": 200,
        "executionArn": response["executionArn"],
    }
EOF
    filename = "handler.py"
  }
}

resource "aws_lambda_function" "start_pipeline" {
  function_name = "${var.name_prefix}-start-kb-pipeline"
  role          = aws_iam_role.lambda_start.arn
  handler       = "handler.handler"
  runtime       = "python3.14"
  timeout       = 60
  memory_size   = 128

  filename         = data.archive_file.start_pipeline.output_path
  source_code_hash = data.archive_file.start_pipeline.output_base64sha256

  environment {
    variables = {
      STATE_MACHINE_ARN = aws_sfn_state_machine.ingest_evaluate.arn
    }
  }

  # The only function in this module that previously lacked this, so it alone
  # was missing the Owner and Team tags that come from var.tags rather than
  # from the provider's default_tags.
  tags = var.tags

  # Depends on its log group so Terraform creates the group -- with the
  # retention above -- before the runtime can create one implicitly. Without
  # this the two race, and if the runtime wins, the Terraform create fails with
  # ResourceAlreadyExistsException naming a group it never made.
  depends_on = [
    aws_iam_role_policy.lambda_start,
    aws_cloudwatch_log_group.lambda["start_pipeline"],
  ]
}

# Event source mapping
resource "aws_lambda_event_source_mapping" "sqs_to_lambda" {
  event_source_arn                   = aws_sqs_queue.ingestion_events.arn
  function_name                      = aws_lambda_function.start_pipeline.arn
  batch_size                         = var.lambda_batch_size
  maximum_batching_window_in_seconds = var.batching_window_seconds
  enabled                            = var.enable_s3_trigger

  # Optional but useful
  function_response_types = ["ReportBatchItemFailures"]

  # The polling role must be able to read the queue before the mapping is
  # created, otherwise the first apply can fail with an authorisation error.
  depends_on = [
    aws_sqs_queue.ingestion_events,
    aws_iam_role_policy.lambda_start,
  ]
}

# IAM role and policy
resource "aws_iam_role" "lambda_start" {
  name = "${var.name_prefix}-start-pipeline-lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "lambda_start" {
  name = "start-pipeline"
  role = aws_iam_role.lambda_start.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes"
        ]
        Resource = aws_sqs_queue.ingestion_events.arn
      },
      {
        Effect = "Allow"
        Action = ["states:StartExecution"]
        # Scoped to the state machine this module creates. There is no
        # var.state_machine_arn to reference.
        Resource = aws_sfn_state_machine.ingest_evaluate.arn
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        # Scoped to this Lambda's log group. The wildcard covers the
        # "/aws/lambda/<name>" group and its streams.
        Resource = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${var.name_prefix}-start-kb-pipeline*"
      }
    ]
  })
}

############################################################################
# Discovery Lambda
############################################################################
# Finds the ingestion job that currently holds the data source's concurrency
# lock, so a colliding execution can adopt it instead of failing.
#
# Why a Lambda instead of the listIngestionJobs SDK integration the state
# machine used previously, observed on the live data source:
#
#   1. The returned summaries are NOT in chronological order, so
#      IngestionJobSummaries[0] is not "the newest job". Selecting [0] was
#      reading an arbitrary job.
#   2. A call with Filters STATUS = IN_PROGRESS and MaxResults 5 returned an
#      empty summary list together with a nextToken, so matches can live
#      beyond the first page. Relying on MaxResults 10 to contain the running
#      job was a silent-failure design: the state machine would conclude "no
#      running job" while one held the lock, park on WaitForAdoptableJob, and
#      end in NoRunningJobFound.
#   3. A Filters-based test cannot see a STARTING job, and STARTING holds the
#      concurrency lock just as IN_PROGRESS does.
#
# Step Functions has no array-scan primitive, so paginating and selecting
# client-side needs a function. A useful side effect: this is the only part of
# the adoption path that can be exercised without provoking a collision --
# invoke it by hand during any real ingest to confirm it finds the job.
data "archive_file" "discover_job" {
  type        = "zip"
  output_path = "${path.module}/discover_job.zip"

  source {
    content  = <<EOF
import os
import boto3

agent = boto3.client("bedrock-agent")

KNOWLEDGE_BASE_ID = os.environ["KNOWLEDGE_BASE_ID"]
DATA_SOURCE_ID    = os.environ["DATA_SOURCE_ID"]

# Statuses that hold the data source's concurrency lock.
#
# STARTING must be included. startIngestionJob takes the lock before the job
# reaches IN_PROGRESS, so a colliding execution can see a job that is STARTING
# and nothing else -- especially on a cold Aurora Serverless v2 cluster, where
# that window is measured in tens of seconds. Testing only for IN_PROGRESS
# leaves the adoption path polling a data source that looks idle while its
# lock is held by a job the filter cannot see.
RUNNING_STATUSES = ("STARTING", "IN_PROGRESS")

def handler(event, context):
    # Paginate the FULL job list and select client-side. See the module
    # comment above data.archive_file.discover_job for why the API's own
    # Filters / MaxResults / ordering cannot be relied on here.
    paginator = agent.get_paginator("list_ingestion_jobs")

    newest_running = None
    scanned = 0
    pages = 0

    for page in paginator.paginate(
        knowledgeBaseId=KNOWLEDGE_BASE_ID,
        dataSourceId=DATA_SOURCE_ID,
    ):
        pages += 1
        for summary in page.get("ingestionJobSummaries", []):
            scanned += 1
            if summary.get("status") not in RUNNING_STATUSES:
                continue
            # The API should permit at most one running job per data source.
            # Keeping the newest by startedAt means that if that invariant is
            # ever violated, the decision degrades to "adopt the newest"
            # rather than "adopt whichever happened to sort first".
            if newest_running is None or summary["startedAt"] > newest_running["startedAt"]:
                newest_running = summary

    if newest_running is None:
        print(f"No STARTING or IN_PROGRESS job among {scanned} summary(ies) over {pages} page(s)")
        return {"job_id": None, "status": None, "scanned": scanned, "pages": pages}

    print(f"Adoptable job {newest_running['ingestionJobId']} "
          f"status={newest_running['status']} "
          f"among {scanned} summary(ies) over {pages} page(s)")

    return {
        "job_id": newest_running["ingestionJobId"],
        "status": newest_running["status"],
        "scanned": scanned,
        "pages": pages,
    }
EOF
    filename = "handler.py"
  }
}

resource "aws_iam_role" "discover_job" {
  name = "${var.name_prefix}-discover-job-lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy" "discover_job" {
  name = "discover-job"
  role = aws_iam_role.discover_job.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ListIngestionJobs"
        Effect = "Allow"
        Action = ["bedrock:ListIngestionJobs"]
        # Both ARNs, matching the state machine's own grant: some accounts
        # authorise the data-source path, some only the knowledge-base ARN.
        Resource = [
          "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:knowledge-base/${var.knowledge_base_id}",
          "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:knowledge-base/${var.knowledge_base_id}/data-source/${var.data_source_id}",
        ]
      },
      {
        Sid    = "Logs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${var.name_prefix}-discover-job*"
      }
    ]
  })
}

resource "aws_lambda_function" "discover_job" {
  function_name = "${var.name_prefix}-discover-job"
  role          = aws_iam_role.discover_job.arn
  handler       = "handler.handler"
  runtime       = "python3.14"

  # Generous relative to the work: a handful of paginated API calls over a
  # list that is one entry per execution. Anything near the timeout means the
  # job count has grown unexpectedly large, which is worth seeing rather than
  # silently truncating.
  timeout     = 30
  memory_size = 128

  filename         = data.archive_file.discover_job.output_path
  source_code_hash = data.archive_file.discover_job.output_base64sha256

  environment {
    variables = {
      KNOWLEDGE_BASE_ID = var.knowledge_base_id
      DATA_SOURCE_ID    = var.data_source_id
    }
  }

  depends_on = [
    aws_iam_role_policy.discover_job,
    aws_cloudwatch_log_group.lambda["discover_job"],
  ]

  tags = var.tags
}

# -------------------------------------------------
# IAM role for the state machine
# -------------------------------------------------
resource "aws_iam_role" "sfn" {
  name = "${var.name_prefix}-rag-pipeline-sfn"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "states.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "sfn" {
  name = "rag-pipeline-sfn"
  role = aws_iam_role.sfn.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # -------------------------------------------------
      # Bedrock Knowledge Base ingestion (scoped)
      # -------------------------------------------------
      {
        Sid    = "StartAndGetIngestionJob"
        Effect = "Allow"
        Action = [
          "bedrock:StartIngestionJob",
          "bedrock:GetIngestionJob",
          "bedrock:ListIngestionJobs"
        ]
        Resource = [
          # Knowledge Base itself
          "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:knowledge-base/${var.knowledge_base_id}",

          # Some accounts/regions also evaluate the data-source path
          "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:knowledge-base/${var.knowledge_base_id}/data-source/${var.data_source_id}"
        ]
      },

      # -------------------------------------------------
      # Invoke the two Lambdas this pipeline owns.
      #
      # Scoped to exactly those ARNs rather than a wildcard: the state machine
      # invokes the evaluation Lambda directly and the discovery Lambda on the
      # adoption path, and nothing else. Listing both here means a future
      # third integration fails at plan review rather than silently inheriting
      # permission.
      # -------------------------------------------------
      {
        Sid    = "InvokePipelineLambdas"
        Effect = "Allow"
        Action = ["lambda:InvokeFunction"]
        Resource = [
          aws_lambda_function.evaluate.arn,
          aws_lambda_function.discover_job.arn,
        ]
      },

      # -------------------------------------------------
      # CloudWatch Logs for Step Functions (required for logging_configuration)
      # -------------------------------------------------
      {
        Sid    = "StepFunctionsLogging"
        Effect = "Allow"
        Action = [
          "logs:CreateLogDelivery",
          "logs:GetLogDelivery",
          "logs:UpdateLogDelivery",
          "logs:DeleteLogDelivery",
          "logs:ListLogDeliveries",
          "logs:PutResourcePolicy",
          "logs:DescribeResourcePolicies",
          "logs:DescribeLogGroups"
        ]
        Resource = "*"
      }
    ]
  })
}

# -------------------------------------------------
# State machine
# -------------------------------------------------
# The ASL is a template: knowledge base / data source IDs, the evaluation
# Lambda ARN, the discovery Lambda ARN and the golden dataset URI are injected
# at plan time rather than expected in the execution input. Without this, every
# execution started from SQS would arrive with only
# { trigger, object_keys, count } and the first state would fail on a missing
# $.knowledge_base_id.
#
# The template file ends in .tftpl rather than .json so JSON linters do not
# try to parse the un-rendered ${...} interpolation sites as JSON literals.
# templatefile() does not care about the extension.
resource "aws_sfn_state_machine" "ingest_evaluate" {
  name     = "${var.name_prefix}-ingest-evaluate"
  role_arn = aws_iam_role.sfn.arn

  definition = templatefile("${path.module}/templates/ingest_evaluate.asl.json.tftpl", {
    # jsonencode emits a valid JSON string literal (quoted and escaped), so a
    # value containing a quote or backslash cannot break the definition.
    knowledge_base_id       = jsonencode(var.knowledge_base_id)
    data_source_id          = jsonencode(var.data_source_id)
    evaluation_lambda_arn   = jsonencode(aws_lambda_function.evaluate.arn)
    discover_job_lambda_arn = jsonencode(aws_lambda_function.discover_job.arn)
    golden_dataset_uri      = jsonencode(var.golden_dataset_s3_uri)
    results_prefix          = jsonencode(var.results_prefix)
    # Two new inputs for the optional second evaluation:
    #
    #   out_of_corpus_dataset_uri   a JSON string (or JSON null) for
    #                               RunOutOfCorpusEvaluation's Payload. The
    #                               Task is never entered when the flag below
    #                               is false, so a null literal there is inert.
    #   out_of_corpus_enabled       a JSON boolean. Interpolated into
    #                               InitOutOfCorpusCheck's Result, which
    #                               CheckOutOfCorpusConfigured tests with
    #                               BooleanEquals.
    #
    # Both derive from the same variable that gates the Terraform resources,
    # so the definition and the IAM/environment cannot disagree.
    out_of_corpus_dataset_uri = jsonencode(var.out_of_corpus_dataset_s3_uri)
    out_of_corpus_enabled     = jsonencode(var.out_of_corpus_dataset_s3_uri != null)
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
    include_execution_data = true
    level                  = "ERROR" # or "ALL" while developing
  }

  tags = merge(var.tags, {
    Purpose = "Bedrock KB ingest + evaluation"
  })

  depends_on = [
    aws_iam_role_policy.sfn,
    aws_cloudwatch_log_group.sfn,
  ]
}

resource "aws_cloudwatch_log_group" "sfn" {
  name              = "/aws/vendedlogs/states/${var.name_prefix}-ingest-evaluate"
  retention_in_days = 14
}

# -------------------------------------------------
# IAM role for the evaluation Lambda
# -------------------------------------------------
resource "aws_iam_role" "evaluate" {
  name = "${var.name_prefix}-evaluate-lambda"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "evaluate" {
  name = "evaluate-lambda"
  role = aws_iam_role.evaluate.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # -------------------------------------------------
      # CloudWatch Logs (basic Lambda execution)
      # -------------------------------------------------
      {
        Sid    = "Logs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${var.name_prefix}-evaluate*"
      },

      # -------------------------------------------------
      # Read the golden dataset(s). Pinned to the exact objects derived from
      # var.golden_dataset_s3_uri and (when present)
      # var.out_of_corpus_dataset_s3_uri — see the locals above.
      #
      # compact() drops the null when the optional dataset is unset, so the
      # statement stays scoped to exactly one object in that case rather than
      # being emitted with an empty resource entry (which IAM rejects at
      # apply anyway, but with a message that names neither the variable nor
      # the SID).
      # -------------------------------------------------
      {
        Sid    = "ReadGoldenDataset"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion"
        ]
        Resource = compact([
          local.golden_dataset_arn,
          local.out_of_corpus_dataset_arn,
        ])
      },

      # -------------------------------------------------
      # Write evaluation results
      # -------------------------------------------------
      {
        Sid    = "WriteEvaluationResults"
        Effect = "Allow"
        Action = [
          "s3:PutObject",
          "s3:AbortMultipartUpload"
        ]
        Resource = [
          "${var.results_bucket_arn}/${var.results_prefix}*"
        ]
      },

      # Optional but useful – list the results prefix
      {
        Sid      = "ListResultsPrefix"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = var.results_bucket_arn
        Condition = {
          StringLike = {
            "s3:prefix" = ["${var.results_prefix}*"]
          }
        }
      },

      # -------------------------------------------------
      # Bedrock Knowledge Base – Retrieve / RetrieveAndGenerate
      # -------------------------------------------------
      {
        Sid    = "BedrockRetrieve"
        Effect = "Allow"
        Action = [
          "bedrock:Retrieve",
          "bedrock:RetrieveAndGenerate"
        ]
        Resource = [
          "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:knowledge-base/${var.knowledge_base_id}"
        ]
      },

      # -------------------------------------------------
      # Read the ingestion job that produced the corpus, so the report can
      # carry its statistics in metadata.ingestion_job.
      #
      # bedrock:GetIngestionJob is on the bedrock-agent control plane, not
      # bedrock-agent-runtime -- a different API from the two actions above.
      # The handler calls it once per invocation and records status, startedAt,
      # updatedAt and statistics; numberOfDocumentsScanned in that statistics
      # object is the corpus document count, because every ingestion job
      # re-syncs the whole data source regardless of what triggered it. That
      # is what makes two reports comparable on document count from the files
      # alone instead of by rerunning verify_ingestion.sh section 2 beside
      # them.
      #
      # Both ARNs, matching the state-machine role's StartAndGetIngestionJob:
      # some accounts authorise the data-source path, some only the
      # knowledge-base ARN. Without the grant the handler gets AccessDenied,
      # which it catches into metadata.ingestion_job {"unavailable": ...} --
      # a report that cannot show its corpus state, rather than a failed run.
      # -------------------------------------------------
      {
        Sid    = "ReadIngestionJob"
        Effect = "Allow"
        Action = ["bedrock:GetIngestionJob"]
        Resource = [
          "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:knowledge-base/${var.knowledge_base_id}",
          "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:knowledge-base/${var.knowledge_base_id}/data-source/${var.data_source_id}"
        ]
      },

      # -------------------------------------------------
      # Invoke the model used by RetrieveAndGenerate.
      #
      # local.evaluation_model_arn is one of three forms -- see the comment on
      # the local for which. All three end up covered here:
      #
      #   local.evaluation_model_arn       the exact resource named by config
      #   arn:aws:bedrock:*::foundation-model/*
      #                                    the underlying model, which is a
      #                                    peer region when the config names a
      #                                    cross-region inference profile
      # -------------------------------------------------
      {
        Sid    = "BedrockInvokeModel"
        Effect = "Allow"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream"
        ]
        Resource = [
          local.evaluation_model_arn,
          "arn:aws:bedrock:*::foundation-model/*",
        ]
      },

      # Reading an inference profile is authorised against the profile
      # resource, not the model resource, so it cannot share the statement
      # above.
      {
        Sid    = "BedrockInferenceProfile"
        Effect = "Allow"
        Action = ["bedrock:GetInferenceProfile"]
        Resource = [
          "arn:aws:bedrock:*:${data.aws_caller_identity.current.account_id}:inference-profile/*"
        ]
      }
    ]
  })
}

data "archive_file" "evaluate" {
  type        = "zip"
  output_path = "${path.module}/evaluate.zip"

  source {
    content  = file("${path.module}/evaluate/handler.py")
    filename = "handler.py"
  }
}

resource "aws_lambda_function" "evaluate" {
  function_name = "${var.name_prefix}-evaluate"
  role          = aws_iam_role.evaluate.arn
  handler       = "handler.handler"
  runtime       = "python3.14"
  # 900 s rather than 300 s: one RetrieveAndGenerate per golden item at 2-5 s
  # each, plus cold start and the S3 round-trip, approaches 300 s for a
  # 55-question dataset and exceeds it on any growth.
  timeout     = 900
  memory_size = 512

  filename         = data.archive_file.evaluate.output_path
  source_code_hash = data.archive_file.evaluate.output_base64sha256

  environment {
    variables = merge(
      {
        # DATA_SOURCE_ID is the fallback for an ad-hoc invoke whose event
        # carries no data_source_id. The ASL passes both ids in the Payload for
        # RunEvaluation and RunOutOfCorpusEvaluation; the handler uses them to
        # read the ingestion job's statistics into metadata.ingestion_job,
        # which is what makes two reports comparable on document count.
        KNOWLEDGE_BASE_ID    = var.knowledge_base_id
        DATA_SOURCE_ID       = var.data_source_id
        EVALUATION_MODEL_ARN = local.evaluation_model_arn
        GOLDEN_DATASET_URI   = var.golden_dataset_s3_uri
        RESULTS_BUCKET       = local.results_bucket_name
        RESULTS_PREFIX       = var.results_prefix
        # Threaded into knowledgeBaseConfiguration.retrievalConfiguration so the
        # evaluation retrieves the same number of chunks as an ad-hoc probe.
        # Recorded in each report so a change does not silently move the
        # avg_token_overlap baseline.
        EVALUATION_NUMBER_OF_RESULTS = tostring(var.evaluation_number_of_results)
      },
      # Omitted entirely when null rather than set to an empty string. An
      # empty value would read as "configured but blank" in the console, and
      # the root's validation rejects it anyway: the URI pattern requires at
      # least one character after the bucket's "/".
      #
      # SET FOR VISIBILITY, NOT AS A FALLBACK. The ASL passes the URI in
      # RunOutOfCorpusEvaluation's own Payload, so handler() never reads this
      # variable -- it reads event["golden_dataset_uri"] and falls back to
      # GOLDEN_DATASET_URI, which is the IN-CORPUS dataset. An earlier
      # revision of this comment claimed the handler used this as a fallback
      # for an ad-hoc invoke that omitted golden_dataset_uri. It does not, and
      # an invoke relying on that would silently evaluate the in-corpus file a
      # second time: the report would carry dataset_kind "in_corpus", no
      # behaviour_breakdown, and a -ingestion- filename, which reads as "the
      # second evaluation did not run" rather than as "it ran against the
      # wrong dataset".
      #
      # What it IS good for is the console and section 7 of
      # scripts/verify_ingestion.sh, where reading the resolved value back is
      # how a deployment confirms the variable reached the plan at all -- the
      # ASL gate is decided at plan time, so a value set after an apply has no
      # effect until the next one.
      var.out_of_corpus_dataset_s3_uri == null ? {} : {
        OUT_OF_CORPUS_DATASET_URI = var.out_of_corpus_dataset_s3_uri
      },
    )
  }

  vpc_config {
    subnet_ids         = var.vpc_subnet_ids
    security_group_ids = var.vpc_security_group_ids
  }

  tags = var.tags

  # IAM must be in place before the Lambda is created — otherwise the first
  # apply can succeed for the function and only fail later, at invocation,
  # with an AccessDenied that the plan does not surface.
  depends_on = [
    aws_iam_role_policy.evaluate,
    aws_iam_role_policy_attachment.evaluate_vpc_access,
    terraform_data.validate_golden_dataset_separation,
    aws_cloudwatch_log_group.lambda["evaluate"],
  ]
}

# Attach the AWS managed policy that lets Lambda create ENIs
resource "aws_iam_role_policy_attachment" "evaluate_vpc_access" {
  role       = aws_iam_role.evaluate.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}
