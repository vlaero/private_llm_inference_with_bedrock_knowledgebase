# vpc-endpoints/variables.tf

variable "project" {
  description = "Project name"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID"
  type        = string
}

variable "private_subnets" {
  description = "Private subnet IDs used for Interface endpoint ENIs"
  type        = list(string)
}

variable "private_route_table_ids" {
  description = "Private route table IDs used by Gateway endpoints"
  type        = list(string)
}

variable "endpoints" {
  description = <<-EOT
    Per-endpoint enable/disable overrides. Keys must match entries in the
    endpoint catalogue in modules/vpc-endpoints/main.tf.

    This is an override map, not a replacement: keys you do not mention fall
    back to the catalogue's default_enabled value. So
    { sts = true } enables STS and leaves every other endpoint at its
    default. Set a key to false to explicitly skip an endpoint that is
    enabled by default.

    Defaults: s3, ecr_api, ecr_dkr, ssm, ssmmessages, logs,
    bedrock_agent_runtime, bedrock_runtime, secretsmanager,
    kinesis_firehose = true; everything else = false.

    secretsmanager and kinesis_firehose are on by default for the LLM proxy
    layer planned in front of the inference port: the proxy reads its
    configuration from Secrets Manager at start and writes sanitised records
    to Firehose with a blocking audit write. Sending either through NAT works,
    which is why the omission is easy to miss -- there is no error, only a
    silent dependency on the NAT gateway. Neither carries traffic until the
    proxy is deployed, so a deployment without it can disable both:

      endpoints = { secretsmanager = false, kinesis_firehose = false }

    bedrock_runtime is on by default for the LLM proxy layer that is planned
    in front of the inference port: bedrock-runtime:ApplyGuardrail is a
    data-plane call on the bedrock-runtime service, not on
    bedrock-agent-runtime, and disabling it sends every guardrail check
    through the NAT gateway. That still works, which is why the omission is
    easy to miss.

    bedrock_agent_runtime is on by default so the RAG pipeline's evaluate
    Lambda, which runs in a private subnet, can call
    bedrock-agent-runtime:RetrieveAndGenerate without egress through the NAT
    gateway. Availability is per-region: the endpoint is published in
    ap-northeast-2 and NOT in ap-southeast-4, so a deployment in a region
    where it is absent must disable it explicitly or fail at apply on an
    endpoint AWS does not offer:

      endpoints = { bedrock_agent_runtime = false }

    Disabling it is a supported configuration, not a degradation to work
    around silently: every RetrieveAndGenerate call then leaves through NAT,
    which is the behaviour before the endpoint was defaulted on.
  EOT
  type        = map(bool)
  default     = {}
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}

variable "sg_endpoint_id" {
  description = "The dedicated Security Group ID to attach to the VPC Endpoints"
  type        = string
}
