# modules/rag-pipeline/main.tf

# Get current AWS Account ID
data "aws_caller_identity" "current" {}

resource "aws_sqs_queue" "ingestion_events" {
  name                       = "${var.name_prefix}-kb-ingestion-events"
  visibility_timeout_seconds = 300          # longer than Lambda timeout
  message_retention_seconds  = 86400
  receive_wait_time_seconds  = 10           # long polling

  tags = {
    Purpose = "Bedrock KB ingestion trigger buffer"
  }
}

# SQS queue
# Allow EventBridge to send messages
resource "aws_sqs_queue_policy" "allow_eventbridge" {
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
    # event["Records"] contains the batched S3 events from SQS
    print(f"Received batch of {len(event.get('Records', []))} messages")

    # Optional: extract unique object keys if you want to pass them downstream
    keys = []
    for record in event.get("Records", []):
        body = json.loads(record["body"])
        # EventBridge → SQS wraps the original event
        detail = body.get("detail", {})
        obj = detail.get("object", {})
        if "key" in obj:
            keys.append(obj["key"])

    input_payload = {
        "trigger": "s3-batch",
        "object_keys": list(set(keys)),
        "count": len(set(keys))
    }

    response = sfn.start_execution(
        stateMachineArn=STATE_MACHINE_ARN,
        input=json.dumps(input_payload)
    )

    return {
        "statusCode": 200,
        "executionArn": response["executionArn"]
    }
EOF
    filename = "handler.py"
  }
}

resource "aws_lambda_function" "start_pipeline" {
  function_name = "${var.name_prefix}-start-kb-pipeline"
  role          = aws_iam_role.lambda_start.arn
  handler       = "handler.handler"
  runtime       = "python3.12"
  timeout       = 60
  memory_size   = 128

  filename         = data.archive_file.start_pipeline.output_path
  source_code_hash = data.archive_file.start_pipeline.output_base64sha256

  environment {
    variables = {
      STATE_MACHINE_ARN = var.state_machine_arn
    }
  }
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
        Effect   = "Allow"
        Action   = [
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes"
        ]
        Resource = aws_sqs_queue.ingestion_events.arn
      },
      {
        Effect   = "Allow"
        Action   = ["states:StartExecution"]
        Resource = var.state_machine_arn
      },
      {
        Effect   = "Allow"
        Action   = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Resource = "*"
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
resource "aws_sfn_state_machine" "ingest_evaluate" {
  name     = "${var.name_prefix}-ingest-evaluate"
  role_arn = aws_iam_role.sfn.arn

  definition = templatefile("${path.module}/templates/ingest_evaluate.asl.json", {
    # You can also inject values here if you prefer,
    # but the current ASL expects them in the execution input.
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
    include_execution_data = true
    level                  = "ERROR"   # or "ALL" while developing
  }

  tags = merge(var.tags, {
    Purpose = "Bedrock KB ingest + evaluation"
  })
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
      # Read the golden dataset
      # -------------------------------------------------
      {
        Sid      = "ReadGoldenDataset"
        Effect   = "Allow"
        Action   = [
          "s3:GetObject",
          "s3:GetObjectVersion"
        ]
        Resource = [
          # Adjust to your exact golden dataset object ARN
          "${var.golden_dataset_arn}"
          # or if you prefer bucket + prefix style:
          # "${var.golden_dataset_bucket_arn}/${var.golden_dataset_key}"
        ]
      },

      # -------------------------------------------------
      # Write evaluation results
      # -------------------------------------------------
      {
        Sid      = "WriteEvaluationResults"
        Effect   = "Allow"
        Action   = [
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

      # Required when RetrieveAndGenerate uses a foundation model
      {
        Sid    = "BedrockInvokeModel"
        Effect = "Allow"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream"
        ]
        Resource = [
          # Tighten to the specific model(s) you actually use
          "arn:aws:bedrock:${var.aws_region}::foundation-model/${var.evaluation_model_id}",
          # If you also use inference profiles later, add them here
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
  runtime       = "python3.12"
  timeout       = 300          # 5 minutes – adjust based on 55 questions
  memory_size   = 512

  filename         = data.archive_file.evaluate.output_path
  source_code_hash = data.archive_file.evaluate.output_base64sha256

  environment {
    variables = {
      KNOWLEDGE_BASE_ID      = var.knowledge_base_id
      EVALUATION_MODEL_ARN   = var.evaluation_model_arn
      GOLDEN_DATASET_URI     = var.golden_dataset_uri
      RESULTS_BUCKET         = var.results_bucket_name
      RESULTS_PREFIX         = var.results_prefix
    }
  }

  vpc_config {
    subnet_ids         = var.vpc_subnet_ids
    security_group_ids = var.vpc_security_group_ids
  }

  # When a Lambda is in a VPC it needs this managed policy
  # (or equivalent permissions on the role)
}

# Attach the AWS managed policy that lets Lambda create ENIs
resource "aws_iam_role_policy_attachment" "evaluate_vpc_access" {
  role       = aws_iam_role.evaluate.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

