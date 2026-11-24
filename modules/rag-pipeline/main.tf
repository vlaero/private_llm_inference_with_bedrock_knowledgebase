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
  message_retention_seconds = 1209600  # 14 days
  receive_wait_time_seconds = 20       # long polling for operator tooling

  tags = {
    Purpose = "Bedrock KB ingestion trigger dead-letter queue"
  }
}

resource "aws_sqs_queue" "ingestion_events" {
  name                       = "${var.name_prefix}-kb-ingestion-events"
  visibility_timeout_seconds = 300          # longer than Lambda timeout
  message_retention_seconds  = 86400
  receive_wait_time_seconds  = 10           # long polling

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
resource "aws_cloudwatch_event_rule" "s3_pdf_created" {
  count = var.enable_s3_trigger ? 1 : 0

  name        = "${var.name_prefix}-kb-pdf-created"
  description = "Trigger on new PDFs in the Knowledge Base ingestion prefix"

  event_pattern = jsonencode({
    source      = ["aws.s3"]
    detail-type = ["Object Created"]
    detail = {
      bucket = {
        name = [var.ingestion_bucket_name]
      }
      object = {
        key = [{
          prefix = var.ingestion_prefix
        }, {
          suffix = ".pdf"
        }]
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
  runtime     = "python3.14"
  timeout     = 60
  memory_size = 128

  filename         = data.archive_file.start_pipeline.output_path
  source_code_hash = data.archive_file.start_pipeline.output_base64sha256

  environment {
    variables = {
      STATE_MACHINE_ARN = aws_sfn_state_machine.ingest_evaluate.arn
    }
  }

  depends_on = [aws_iam_role_policy.lambda_start]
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
      Action = "sts:AssumeRole"
      Effect = "Allow"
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
      # Invoke the evaluation Lambda only
      # -------------------------------------------------
      {
        Sid      = "InvokeEvaluationLambda"
        Effect   = "Allow"
        Action   = ["lambda:InvokeFunction"]
        Resource = aws_lambda_function.evaluate.arn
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
# Lambda ARN and the golden dataset URI are injected at plan time rather than
# expected in the execution input. Without this, every execution started from
# SQS would arrive with only { trigger, object_keys, count } and the first
# state would fail on a missing $.knowledge_base_id.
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
    knowledge_base_id     = jsonencode(var.knowledge_base_id)
    data_source_id        = jsonencode(var.data_source_id)
    evaluation_lambda_arn = jsonencode(aws_lambda_function.evaluate.arn)
    golden_dataset_uri    = jsonencode(var.golden_dataset_s3_uri)
    results_prefix        = jsonencode(var.results_prefix)
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
    include_execution_data = true
    level                  = "ERROR"   # or "ALL" while developing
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
      # Read the golden dataset. Pinned to the exact object derived from
      # var.golden_dataset_s3_uri — see local.golden_dataset_arn.
      # -------------------------------------------------
      {
        Sid    = "ReadGoldenDataset"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion"
        ]
        Resource = [local.golden_dataset_arn]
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
        Sid      = "BedrockInferenceProfile"
        Effect   = "Allow"
        Action   = ["bedrock:GetInferenceProfile"]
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
  runtime = "python3.14"
  # 900 s rather than 300 s: one RetrieveAndGenerate per golden item at 2-5 s
  # each, plus cold start and the S3 round-trip, approaches 300 s for a
  # 55-question dataset and exceeds it on any growth.
  timeout     = 900
  memory_size = 512

  filename         = data.archive_file.evaluate.output_path
  source_code_hash = data.archive_file.evaluate.output_base64sha256

  environment {
    variables = {
      KNOWLEDGE_BASE_ID    = var.knowledge_base_id
      EVALUATION_MODEL_ARN = local.evaluation_model_arn
      GOLDEN_DATASET_URI   = var.golden_dataset_s3_uri
      RESULTS_BUCKET       = local.results_bucket_name
      RESULTS_PREFIX       = var.results_prefix
    }
  }

  vpc_config {
    subnet_ids         = var.vpc_subnet_ids
    security_group_ids = var.vpc_security_group_ids
  }

  # IAM must be in place before the Lambda is created — otherwise the first
  # apply can succeed for the function and only fail later, at invocation,
  # with an AccessDenied that the plan does not surface.
  depends_on = [
    aws_iam_role_policy.evaluate,
    aws_iam_role_policy_attachment.evaluate_vpc_access,
  ]
}

# Attach the AWS managed policy that lets Lambda create ENIs
resource "aws_iam_role_policy_attachment" "evaluate_vpc_access" {
  role       = aws_iam_role.evaluate.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}
