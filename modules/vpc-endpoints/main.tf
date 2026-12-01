# vpc-endpoints/main.tf

data "aws_region" "current" {}

############################################
# Endpoint catalogue
############################################
# Single source of truth for every endpoint this module can create.
#
#   service         Endpoint service name. Short names are expanded by the
#                   upstream module to com.amazonaws.<region>.<service>.
#                   Supply a full name when the AWS prefix is not
#                   com.amazonaws (see sagemaker_studio).
#   type            "Gateway" (route-table attached; no SG, no private DNS)
#                   or "Interface"
#   private_dns     private_dns_enabled for Interface endpoints; null for
#                   Gateway
#   default_enabled created when var.endpoints does not mention the key
#
# Adding an endpoint: add an entry below. Toggling one: set its key in
# var.endpoints (root: var.vpc_endpoints).
#
# DEFAULT-ON SET: s3, ecr_api, ecr_dkr, ssm, ssmmessages, logs,
# bedrock_agent_runtime, bedrock_runtime, secretsmanager, kinesis_firehose.
# Everything else is default-off.
#
# bedrock_agent_runtime is on by default because the RAG pipeline's evaluate
# Lambda runs inside a private subnet, and RetrieveAndGenerate would otherwise
# be the one line of regular operation egressing through NAT. Enabling the
# endpoint removes that dependency without touching the security group: every
# interface endpoint shares the same SG, and sg_app is already a registered
# source on it for the ECR endpoints.
locals {
  endpoint_catalogue = {

    # --- Default-on endpoints (preserve pre-refactor behaviour) ---

    s3 = {
      service         = "s3"
      type            = "Gateway"
      private_dns     = null
      default_enabled = true
    }

    ecr_api = {
      service         = "ecr.api"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    ecr_dkr = {
      service         = "ecr.dkr"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    ssm = {
      service         = "ssm"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    ssmmessages = {
      service         = "ssmmessages"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    logs = {
      service         = "logs"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    # --- Default-on endpoint added for the RAG pipeline ---

    # On by default: the evaluate Lambda calls
    # bedrock-agent-runtime:RetrieveAndGenerate from a private subnet on every
    # run, and without this endpoint each call leaves via the NAT gateway.
    #
    # Availability is per-region. It is published in ap-northeast-2; it is NOT
    # published in ap-southeast-4, so a deployment there must disable it
    # explicitly (vpc_endpoints = { bedrock_agent_runtime = false }) or the
    # apply fails on an endpoint AWS does not offer. This is a supported
    # configuration, not a degradation to work around silently: every
    # RetrieveAndGenerate call then egresses through NAT, which is the
    # behaviour before this endpoint was defaulted on.
    bedrock_agent_runtime = {
      service         = "bedrock-agent-runtime"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    # On by default for the same reason as bedrock_agent_runtime above, and
    # for the LLM proxy layer planned in front of the inference port:
    # bedrock-runtime:ApplyGuardrail is the call that sanitises a prompt or a
    # response before it is audited, and it is a data-plane call on the
    # bedrock-runtime service.
    #
    # The two service names are easy to confuse and neither endpoint carries
    # the other's operations. bedrock-agent-runtime serves
    # RetrieveAndGenerate and the ingestion APIs; bedrock-runtime serves
    # ApplyGuardrail, InvokeModel and InvokeModelWithResponseStream. A proxy
    # doing guardrail checks with only bedrock_agent_runtime enabled will
    # work -- the call simply egresses through NAT -- which is what makes the
    # omission invisible: nothing in IAM or the application logs reports it,
    # and the "no NAT on the audit path" property is quietly false.
    #
    # The same per-region caveat as bedrock_agent_runtime applies. This
    # endpoint is widely published, but a deployment that fails at apply on
    # it should disable it explicitly rather than assume regional support.
    bedrock_runtime = {
      service         = "bedrock-runtime"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    # --- Default-on endpoints added for the LLM proxy layer ---

    # Secrets Manager, for the proxy's configuration and proxy master key.
    #
    # Default-on because a Fargate task resolves its secrets at start: without
    # this endpoint every task launch egresses through NAT, which is both a
    # latency cost on every scale-out and an availability dependency on the
    # NAT gateway that has nothing to do with the secret itself.
    #
    # It is NOT needed for the ECR pull-through cache. The ECR service
    # resolves those credentials itself, AWS-side, so an EC2-only deployment
    # gains nothing from this endpoint and can disable it:
    #
    #   vpc_endpoints = { secretsmanager = false }
    secretsmanager = {
      service         = "secretsmanager"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    # Kinesis Data Firehose, for the audit-log path.
    #
    # Default-on because the proxy's default audit_write_mode is "blocking": a
    # failed audit write fails the request. Sending that write through NAT
    # would make request success depend on the NAT gateway, which is a much
    # stronger coupling than a routing detail.
    #
    # Nothing produces to the stream yet, so this endpoint currently carries
    # no traffic. A deployment that is not yet running the proxy can disable
    # it and recover the idle cost:
    #
    #   vpc_endpoints = { kinesis_firehose = false }
    #
    # The name matches the AWS service name kinesis-firehose, which the
    # upstream module expands to com.amazonaws.<region>.kinesis-firehose.
    kinesis_firehose = {
      service         = "kinesis-firehose"
      type            = "Interface"
      private_dns     = true
      default_enabled = true
    }

    # --- Default-off Gateway endpoints ---
    # Gateway endpoints attach to private route tables rather than subnets,
    # so they need no security group and no private DNS.

    dynamodb = {
      service         = "dynamodb"
      type            = "Gateway"
      private_dns     = null
      default_enabled = false
    }

    # --- Default-off endpoints (pre-existing interface endpoints) ---

    ecs = {
      service         = "ecs"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    ecs_agent = {
      service         = "ecs-agent"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    ec2 = {
      service         = "ec2"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    ec2messages = {
      service         = "ec2messages"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    kms = {
      service         = "kms"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    # --- Default-off endpoints (newly selectable) ---

    sts = {
      service         = "sts"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    # CloudWatch metrics
    monitoring = {
      service         = "monitoring"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    lambda = {
      service         = "lambda"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    # --- SageMaker ---

    sagemaker_api = {
      service         = "sagemaker.api"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    sagemaker_runtime = {
      service         = "sagemaker.runtime"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    # NOT published in ap-southeast-4 as of the last describe-vpc-endpoint-services
    # check. Enabling this will fail at apply until AWS publishes the service.
    sagemaker_featurestore_runtime = {
      service         = "sagemaker.featurestore-runtime"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    # SageMaker Studio uses the non-standard prefix
    # aws.sagemaker.<region>.studio, not com.amazonaws.<region>.<service>,
    # so the fully-qualified name is supplied rather than a short name.
    sagemaker_studio = {
      service         = "aws.sagemaker.${data.aws_region.current.region}.studio"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    # --- Bedrock (remaining endpoints) ---

    bedrock = {
      service         = "bedrock"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    # NOT published in ap-southeast-4 as of the last describe-vpc-endpoint-services
    # check. Enabling this will fail at apply until AWS publishes the service.
    bedrock_agent = {
      service         = "bedrock-agent"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    bedrock_mantle = {
      service         = "bedrock-mantle"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }

    # NOT published in ap-southeast-4 as of the last describe-vpc-endpoint-services
    # check. Enabling this will fail at apply until AWS publishes the service.
    bedrock_agentcore = {
      service         = "bedrock-agentcore"
      type            = "Interface"
      private_dns     = true
      default_enabled = false
    }
  }

  ############################################
  # Resolve which endpoints to create
  ############################################
  # var.endpoints is an override map: unmentioned keys fall back to the
  # catalogue default, so a partial map does not silently disable defaults.
  endpoint_enabled = {
    for name, cfg in local.endpoint_catalogue :
    name => lookup(var.endpoints, name, cfg.default_enabled)
  }

  ############################################
  # Build final endpoints map
  ############################################
  # Both route_table_ids and private_dns_enabled are always present, with
  # null for whichever does not apply. A ternary whose branches carry
  # different attribute sets fails with "Inconsistent conditional result
  # types" — Terraform requires both branches to produce the same type.
  # Passing null to the upstream module is safe: route_table_ids is only
  # consumed by Gateway endpoints and private_dns_enabled only by Interface
  # endpoints.
  endpoints = {
    for name, cfg in local.endpoint_catalogue :
    name => {
      service             = cfg.service
      vpc_endpoint_type   = cfg.type
      route_table_ids     = cfg.type == "Gateway" ? var.private_route_table_ids : null
      private_dns_enabled = cfg.type == "Gateway" ? null : cfg.private_dns
      tags = merge(
        var.tags,
        {
          Name = "${var.project}-${var.environment}-${replace(name, "_", "-")}"
        }
      )
    }
    if local.endpoint_enabled[name]
  }

  ############################################
  # Validation logic
  ############################################
  gateway_endpoints = {
    for name, cfg in local.endpoint_catalogue :
    name => cfg
    if local.endpoint_enabled[name] && cfg.type == "Gateway"
  }

  interface_endpoints = {
    for name, cfg in local.endpoint_catalogue :
    name => cfg
    if local.endpoint_enabled[name] && cfg.type == "Interface"
  }

  gateway_missing_route_tables = [
    for name, ep in local.gateway_endpoints :
    name
    if length(var.private_route_table_ids) == 0
  ]

  interface_missing_subnets = [
    for name, ep in local.interface_endpoints :
    name
    if length(var.private_subnets) == 0
  ]

  invalid_service_types = [
    for name, cfg in local.endpoint_catalogue :
    name
    if !contains(["Gateway", "Interface"], cfg.type)
  ]

  dns_on_gateway = [
    for name, ep in local.gateway_endpoints :
    name
    if ep.private_dns == true
  ]

  # Catch typos in var.endpoints / var.vpc_endpoints rather than silently
  # ignoring them.
  unknown_endpoint_overrides = setsubtract(keys(var.endpoints), keys(local.endpoint_catalogue))
}

############################################
# Validation resource (Terraform >= 1.4)
############################################
resource "terraform_data" "validate_vpc_endpoints" {
  input = local.endpoints

  lifecycle {
    precondition {
      condition     = length(local.unknown_endpoint_overrides) == 0
      error_message = "Unknown VPC endpoint keys in var.endpoints: ${join(", ", local.unknown_endpoint_overrides)}. Valid keys are those in the endpoint catalogue in modules/vpc-endpoints/main.tf."
    }

    precondition {
      condition     = length(local.gateway_missing_route_tables) == 0
      error_message = "Gateway endpoints require at least one private route table ID: ${join(", ", local.gateway_missing_route_tables)}"
    }

    precondition {
      condition     = length(local.interface_missing_subnets) == 0
      error_message = "Interface endpoints require at least one private subnet ID: ${join(", ", local.interface_missing_subnets)}"
    }

    precondition {
      condition     = length(local.invalid_service_types) == 0
      error_message = "Invalid endpoint type (must be Gateway or Interface): ${join(", ", local.invalid_service_types)}"
    }

    precondition {
      condition     = length(local.dns_on_gateway) == 0
      error_message = "private_dns is not valid for Gateway endpoints: ${join(", ", local.dns_on_gateway)}"
    }
  }
}

############################################
# VPC Endpoints Module
############################################
module "vpc_endpoints" {
  source  = "terraform-aws-modules/vpc/aws//modules/vpc-endpoints"
  version = "6.6.1"

  vpc_id             = var.vpc_id
  security_group_ids = [var.sg_endpoint_id]
  subnet_ids         = var.private_subnets

  endpoints = local.endpoints

  tags = var.tags
}
