# main.tf
terraform {
  required_version = ">= 1.10"
}

module "vpc" {
  source = "./modules/vpc"

  project                 = var.project
  environment             = var.environment
  aws_region              = var.aws_region
  vpc_cidr                = var.vpc_cidr
  azs                     = var.azs
  az_count                = var.az_count
  use_az_count            = var.use_az_count
  public_subnets          = var.public_subnets
  private_app_subnets     = var.private_app_subnets
  private_db_subnets      = var.private_db_subnets
  enable_database_subnets = var.enable_database_subnets
  enable_nat_gateway      = var.enable_nat_gateway
  single_nat_gateway      = var.single_nat_gateway
  one_nat_gateway_per_az  = var.one_nat_gateway_per_az
  # === Key settings for EIP reuse ===
  # var.external_nat_ip_ids takes precedence when populated; otherwise fall
  # back to the persistent EIP managed in eip.tf.
  reuse_nat_ips       = true # ← Important
  external_nat_ip_ids = length(var.external_nat_ip_ids) > 0 ? var.external_nat_ip_ids : [aws_eip.nat[0].allocation_id]
  # ===
  vpc_flow_logs_retention_in_days = var.vpc_flow_logs_retention_in_days
  tags                            = var.tags
}

module "security_groups" {
  source = "./modules/workloads/ec2-spot-llm-stack/security-groups"

  llm_framework = var.llm_framework
  project       = var.project
  environment   = var.environment
  vpc_id        = module.vpc.vpc_id
  tags          = var.tags
}

# Platform-owned endpoint SG. Any workload that needs to reach S3 / ECR /
# Secrets Manager through the interface endpoints registers its security
# group in source_security_group_ids below.
module "vpc_endpoints_sg" {
  source = "./modules/platform/vpc-endpoints-sg"

  project     = var.project
  environment = var.environment
  vpc_id      = module.vpc.vpc_id

  # Each workload that must use the VPC endpoints adds its SG id here. A
  # workload omitted from this list has its endpoint traffic silently
  # dropped, which reads like an IAM problem at the application layer.
  #
  #   sg_app        the LLM instances and the evaluate Lambda
  #   sg_proxy      the LitellM-Gateway Fargate service. Referenced directly
  #                 because this stack owns it and omitting it produces no
  #                 error -- ApplyGuardrail and the audit write would simply
  #                 egress through NAT.
  #   (via var.extra_endpoint_source_security_group_ids) any further workload
  source_security_group_ids = concat(
    [
      module.security_groups.sg_app.security_group_id,
      module.litellm_gateway.security_group_id,
    ],
    var.extra_endpoint_source_security_group_ids,
  )

  tags = var.tags
}

module "vpc_endpoints" {
  source = "./modules/vpc-endpoints"

  project                 = var.project
  environment             = var.environment
  vpc_id                  = module.vpc.vpc_id
  private_subnets         = module.vpc.private_subnets
  private_route_table_ids = module.vpc.private_route_table_ids
  sg_endpoint_id          = module.vpc_endpoints_sg.security_group_id

  # Single override map; unlisted endpoints fall back to their catalogue
  # defaults. See modules/vpc-endpoints/main.tf for the full key list.
  endpoints = var.vpc_endpoints

  tags = var.tags
}

module "backup_bucket" {
  source = "./modules/s3-backup"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region
  tags        = var.tags
}

module "asg_spot" {
  source = "./modules/workloads/ec2-spot-llm-stack/asg-spot"

  project           = var.project
  environment       = var.environment
  aws_region        = var.aws_region
  subnet_ids        = module.vpc.private_subnets
  security_group_id = module.security_groups.sg_app.security_group_id

  dockerhub_ecr_repository_url  = module.ecr_cache.dockerhub_repository_url
  github_ecr_repository_url     = module.ecr_cache.github_repository_url
  ecr_public_ecr_repository_url = module.ecr_cache.ecr_public_repository_url

  asg_instance_types = var.asg_instance_types
  ami_name_filter    = var.ami_name_filter
  ami_architecture   = var.ami_architecture
  backup_bucket_name = module.backup_bucket.bucket_name
  desired_capacity   = var.asg_desired_capacity
  fqdn               = module.dns.fqdn
  route53_zone_arn   = module.dns.zone_arn
  route53_zone_id    = module.dns.zone_id
  # Gate the Route53 update policy on a plan-time-known input. Deriving it
  # inside the module from aws_route53_zone attributes would make `count`
  # unknown whenever the zone is created or replaced, which OpenTofu rejects
  # with "Invalid count argument".
  enable_route53_update_policy = var.zone_name != null
  llm_framework                = var.llm_framework
  llm_model                    = var.llm_model
  os_volume_size               = var.os_volume_size
  model_volume_size            = var.model_volume_size
  model_volume_iops            = var.model_volume_iops
  model_volume_throughput      = var.model_volume_throughput
  openclaw_temperature         = var.openclaw_temperature
  openclaw_max_tokens          = var.openclaw_max_tokens
  tensor_parallel_override     = var.tensor_parallel_override
  use_spot                     = var.use_spot
  # vLLM-specific variables (safe to pass even for Ollama)
  vllm_quantization   = var.vllm_quantization
  vllm_dtype          = var.vllm_dtype
  vllm_kv_cache_dtype = var.vllm_kv_cache_dtype
  vllm_enforce_eager  = var.vllm_enforce_eager

  tags = var.tags
}

module "ecr_cache" {
  source = "./modules/ecr_pull_through"

  dockerhub_ecr_repository_prefix = var.dockerhub_ecr_repository_prefix
  dockerhub_upstream_registry_url = var.dockerhub_upstream_registry_url
  dockerhub_username              = var.dockerhub_username
  dockerhub_password              = var.dockerhub_password # Marked sensitive
  github_ecr_repository_prefix    = var.github_ecr_repository_prefix
  github_upstream_registry_url    = var.github_upstream_registry_url
  github_username                 = var.github_username
  github_password                 = var.github_password # Marked sensitive

  tags = var.tags
}

# Private hosted zone only. The A record itself is created by the instance
# userdata in ec2-spot-llm-stack, using the fqdn output below.
module "dns" {
  source = "./modules/platform/private-dns-zone"

  zone_name   = var.zone_name
  record_name = var.dns_name
  vpc_id      = module.vpc.vpc_id

  tags = var.tags
}

# Source documents for the Bedrock Knowledge Base.
#
# Kept out of the Aurora module deliberately: the corpus must survive cluster
# rebuilds (engine upgrades, vector dimension migrations, AZ changes), and
# co-locating it would make a cluster replacement also propose destroying the
# documents. Vectors are recomputable from documents; documents usually are
# not.
module "documents_bucket" {
  source = "./modules/platform/documents-bucket"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region

  tags = var.tags
}

module "evaluation_results_bucket" {
  source = "./modules/platform/evaluation-results-bucket"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region

  tags = var.tags
}

# Sanitised prompt/response audit log.
#
# The bucket and the Firehose delivery stream are provisioned here. The
# producer is module.litellm_gateway: one PutRecord per request, and the
# request passes module.guardrail on the way in and on the way out. The stream
# receives no records until the proxy is deployed, which is gated on
# populating its configuration secret.
#
# The producing role's firehose:PutRecord grant belongs to whomever owns the
# proxy, not to this module -- same pattern as bedrock:ApplyGuardrail.
# modules/platform/audit-log exports delivery_stream_arn for that purpose.
module "audit_log" {
  source = "./modules/platform/audit-log"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region

  # Delivery-side detection: Firehose accepted a record and could not put it
  # to S3. The producer-side half lives in module.litellm_gateway, which is
  # the only place that can see a record Firehose never received.
  #
  # local.alarm_topic_arns merges audit_alarm_sns_topic_arns with any topic
  # created by create_alarm_topic, so one decision at the root reaches every
  # alarm in the stack.
  alarm_sns_topic_arns = local.alarm_topic_arns

  tags = var.tags
}

# Content safety guardrail for the LLM proxy layer.
#
# Wired at the root rather than inside a workload module because the guardrail
# is a single account-wide resource that more than one caller can reference:
# module.litellm_gateway applies it to the prompt and to the response, and a
# future application could pass the same ARN to RetrieveAndGenerate's
# guardrailConfiguration. guardrail_arn is exported for that purpose.
#
# The policy below is a starting baseline, kept inline so the whole control
# sits in one readable block rather than spread over nine root variables. Lift
# any field to a variable when it needs to differ per environment; the
# module's variable descriptions cover the constraints on each (PROMPT_ATTACK
# is input-side only, regex patterns are RE2 and capped at 100 characters, and
# so on).
#
# No KMS key is supplied, so the guardrail uses the AWS-managed Bedrock key.
# A customer-managed key makes the stored configuration independently
# auditable and revocable, and requires that key's policy to allow
# bedrock.amazonaws.com.
module "guardrail" {
  source = "./modules/aws_bedrock_guardrail"

  # Guardrail names cap at 50 characters.
  name        = substr("${var.project}-${var.environment}-llm-guardrail", 0, 50)
  description = "Content safety for the LLM inference path: prompt injection, harm categories and PII."

  # Both are surfaced to the caller, so neither names the policy that matched:
  # doing so tells an attacker which control to work around. Only characters
  # AWS accepts appear here -- no commas, no apostrophes.
  blocked_input_messaging   = "Sorry. This request could not be processed due to content safety policies."
  blocked_outputs_messaging = "Sorry. I cannot generate content that violates our safety guidelines."

  content_filters = [
    {
      # Prompt injection is detected on the prompt only. AWS rejects any
      # output_strength other than NONE for this type, and the module turns
      # that into a plan-time error rather than an apply-time one.
      type            = "PROMPT_ATTACK"
      input_strength  = "HIGH"
      output_strength = "NONE"
    },
    {
      type            = "HATE"
      input_strength  = "HIGH"
      output_strength = "HIGH"
    },
    {
      type            = "VIOLENCE"
      input_strength  = "MEDIUM"
      output_strength = "HIGH"
    },
    {
      type            = "MISCONDUCT"
      input_strength  = "MEDIUM"
      output_strength = "MEDIUM"
    },
  ]

  # Contact details are anonymised rather than blocked, so a legitimate
  # request containing an email address still completes. A card number is
  # blocked outright: there is no use case for one reaching the model.
  pii_entities = [
    { type = "EMAIL", action = "ANONYMIZE" },
    { type = "PHONE", action = "ANONYMIZE" },
    { type = "CREDIT_DEBIT_CARD_NUMBER", action = "BLOCK" },
  ]

  publish_version     = true
  version_description = "v1 - initial baseline: prompt attack, harm categories, PII"

  tags = var.tags
}

# LiteLLM configuration secret.
#
# Creates the container only. The value -- upstream base URLs, the model list,
# the proxy master key -- is environment-specific and contains a credential,
# so it is populated out of band rather than through Terraform:
#
#   aws secretsmanager put-secret-value \
#     --secret-id "$(tofu output -raw litellm_config_secret_arn)" \
#     --secret-string file://litellm-config.json
#
# module.litellm_gateway takes this ARN as config_secret_arn and scopes the
# task execution role's secretsmanager:GetSecretValue to it alone.
module "litellm_config_secret" {
  source = "./modules/platform/litellm-config-secret"

  project     = var.project
  environment = var.environment

  tags = var.tags
}

# RAG database + Bedrock Knowledge Base.
#
# Deployed into the dedicated database subnets so the vector store is network
# isolated from the application tier.
#
# Two prerequisites, both satisfied by the defaults and both enforced at plan
# time rather than left to fail at apply:
#
#   1. enable_database_subnets must be true (the root default). When it is
#      false, module.vpc.database_subnets is an empty list and this module's
#      aws_db_subnet_group fails with "expected length of subnet_ids to be at
#      least 2".
#   2. The VPC must span at least two AZs AND private_db_subnets must contain
#      at least two CIDRs, because aws_db_subnet_group requires a subnet in
#      two different AZs. The AZ minimum is enforced by the azs / az_count
#      validations in modules/vpc/variables.tf; the subnet-count minimum by
#      the validate_db_subnets precondition in modules/vpc/main.tf. Note both
#      are needed: two AZs with one subnet CIDR still yields a single-subnet
#      subnet group.
#
# Neither the app tier nor Bedrock loses access as a result:
#   - The app tier reaches Postgres because ingress is granted by security
#     group reference (allowed_security_group_ids below), not by subnet, and
#     both tiers live in the same VPC.
#   - Bedrock Knowledge Base writes embeddings through the RDS Data API
#     (enable_http_endpoint), which is AWS-side and independent of the
#     cluster's subnet placement.
module "aurora_postgres_bedrock_knowledge_base" {
  source = "./modules/aurora-postgres-bedrock-knowledge-base"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region
  vpc_id      = module.vpc.vpc_id
  subnet_ids  = module.vpc.database_subnets

  # Capacity. Setting min to 0 enables auto-pause, which is the only way to
  # take the database out of the idle bill without destroying it; the pause
  # window is only honoured in that case. Both have defaults, so a deployment
  # that does not care about idle cost needs to set neither.
  min_capacity             = var.aurora_postgres_min_acus
  max_capacity             = var.aurora_postgres_max_acus
  seconds_until_auto_pause = var.aurora_postgres_seconds_until_auto_pause

  engine_version     = var.aurora_postgres_engine_ver
  embedding_model_id = var.embedding_model_id

  # Vector width. Null means "the model's default", which is the safe path.
  # An explicit value is validated against the model's supported dimensions
  # at plan time; see modules/aurora-postgres-bedrock-knowledge-base/main.tf.
  vector_dimension           = var.aurora_postgres_vector_dimension
  embedding_model_dimensions = var.aurora_postgres_embedding_model_dimensions

  # Source documents.
  #
  # create_data_source is a plan-time boolean because count on the data source
  # resource cannot depend on bucket_arn — when the bucket is created by a
  # sibling module in the same apply, its ARN is unknown until apply and
  # OpenTofu rejects an unknown count. Setting create_data_source = true here
  # is the trigger; data_source_bucket_arn just supplies the value.
  #
  # Creating the data source does not ingest anything — a StartIngestionJob
  # call is still required, deliberately left out of Terraform so the
  # ingestion schedule is decoupled from apply. The data source ID is exported
  # as module.aurora_postgres_bedrock_knowledge_base.data_source_id.
  create_data_source     = true
  data_source_bucket_arn = module.documents_bucket.bucket_arn

  # Bounds what the knowledge base syncs, and therefore what can be embedded.
  #
  # Derived from the SAME variable that scopes the EventBridge trigger in
  # module.rag_pipeline below. Keeping the two in step by construction is the
  # point: a mismatch is silent in both directions — an object inside the
  # synced scope but outside the trigger prefix is ingested only when
  # something else triggers a run, and an object inside the trigger prefix but
  # outside the synced scope starts a job that finds nothing.
  #
  # inclusion_prefixes is an allow-list with no deny form, which is why the
  # corpus lives under a dedicated prefix. That is also what keeps an
  # evaluation dataset in this bucket out of the vector store: embedded
  # reference answers would make the evaluation score the pipeline against its
  # own corpus. modules/rag-pipeline fails the plan for that combination.
  #
  # Empty list = whole bucket, which is the previous behaviour and is only
  # safe while the evaluation dataset lives in a different bucket.
  data_source_inclusion_prefixes = (
    var.ingestion_prefix == "" ? [] : [var.ingestion_prefix]
  )

  # Without at least one source the RAG security group ends up with no
  # ingress rules at all. The LLM app tier is the only in-VPC consumer, so
  # allow it on 5432. Bedrock itself reaches the cluster through the RDS Data
  # API (enable_http_endpoint) and does not depend on this rule.
  allowed_security_group_ids = [
    module.security_groups.sg_app.security_group_id,
  ]

  #  allowed_cidr_blocks = var.allowed_cidr_blocks
  #  database_name       = var.database_name
  #  master_username     = var.master_username

  tags = var.tags
}

# Ingest + evaluate pipeline.
#
# The evaluate Lambda runs inside the private subnets under sg_app, so all of
# its egress goes through this VPC's route tables. S3 (the golden dataset and
# the results bucket) is reached through the s3 gateway endpoint;
# bedrock-agent-runtime:RetrieveAndGenerate is reached through the
# bedrock_agent_runtime interface endpoint, which is default-on in
# modules/vpc-endpoints/main.tf. Neither path traverses NAT.
#
# No additional security-group wiring is required for the new endpoint: all
# interface endpoints share module.vpc_endpoints_sg, and sg_app is already a
# registered source on it for the ECR endpoints, whose traffic already proves
# the sg_app -> endpoint-SG path on 443.
#
# Availability of bedrock-agent-runtime is per-region. It is published in
# ap-northeast-2 and NOT in ap-southeast-4. A deployment in a region where it
# is absent will fail at apply on the endpoint, in which case disable it and
# accept NAT egress for those calls:
#
#   vpc_endpoints = { bedrock_agent_runtime = false }
module "rag_pipeline" {
  source = "./modules/rag-pipeline"

  ingestion_bucket_name = module.documents_bucket.bucket_id

  # Same variable that scopes the data source above. An empty value means the
  # whole bucket for both, preserving the previous behaviour.
  ingestion_prefix = var.ingestion_prefix

  enable_s3_trigger       = var.enable_documents_bucket_s3_trigger
  batching_window_seconds = var.rag_pipeline_batching_window_seconds
  lambda_batch_size       = var.rag_pipeline_lambda_batch_size
  name_prefix             = var.rag_pipeline_name_prefix
  knowledge_base_id       = module.aurora_postgres_bedrock_knowledge_base.knowledge_base_id
  data_source_id          = module.aurora_postgres_bedrock_knowledge_base.data_source_id
  golden_dataset_s3_uri   = var.golden_dataset_s3_uri
  # Null (the default) omits the second evaluation entirely. See the variable
  # description for what the dataset is, and why it is not a safety set.
  out_of_corpus_dataset_s3_uri = var.out_of_corpus_dataset_s3_uri
  aws_region              = var.aws_region
  results_bucket_arn      = module.evaluation_results_bucket.bucket_arn
  results_prefix          = var.evaluation_results_bucket_folder
  evaluation_model_id     = var.knowledge_base_evaluation_model_id

  # Retrieval width for the evaluation path, and the alarm notification
  # target. Both have module defaults, so passing them from the root is only
  # about making them adjustable per environment without editing the module.
  evaluation_number_of_results = var.rag_pipeline_number_of_results

  # concat rather than a bare pass-through: rag_pipeline_alarm_sns_topic_arns
  # stays the pipeline-specific override, and local.alarm_topic_arns adds
  # whatever the stack-wide choice produced. An operator who sets neither gets
  # an empty list, which is the documented do-nothing default.
  alarm_sns_topic_arns = distinct(concat(
    var.rag_pipeline_alarm_sns_topic_arns,
    local.alarm_topic_arns,
  ))

  vpc_security_group_ids = [module.security_groups.sg_app.security_group_id]
  vpc_id                 = module.vpc.vpc_id
  vpc_subnet_ids         = module.vpc.private_subnets

  tags = var.tags
}

# LiteLLM proxy gateway.
#
# Two IAM roles, an internal ALB, a Fargate task definition and the service
# that runs it. The ALB has no ingress by default (alb_ingress_cidr_blocks and
# alb_ingress_security_group_ids both empty), so the proxy is unreachable until
# the deployment supplies one. That is deliberate: a default of 0.0.0.0/0 would
# turn a stack whose design goal is "no public application ingress" into one
# with a public ALB.
#
# FIRST APPLY IS TWO-PHASE, and an earlier revision of this comment described
# it wrongly as "put-secret-value is a prerequisite of the first apply". It
# cannot be: the secret does not exist until an apply creates it.
#
# On a naive full apply, this module's data.aws_secretsmanager_secret_version
# is deferred to apply because the secret ARN is unknown at plan. The secret is
# then created without a version, and the read fails with Secrets Manager's
#
#   can't find the specified secret value for staging label: AWSCURRENT
#
# which names neither the secret nor the ordering. The recovery is a
# put-secret-value and a re-apply, but the first run is wasted:
#
#   tofu apply -target=module.litellm_config_secret
#   aws secretsmanager put-secret-value \
#     --secret-id "$(tofu output -raw litellm_config_secret_name)" \
#     --secret-string file://litellm-config.yaml
#   tofu apply
module "litellm_gateway" {
  source = "./modules/workloads/litellm-gateway"

  project     = var.project
  environment = var.environment

  # Required. Scopes ECR pull, its own log group and the config-secret read on
  # the execution role.
  config_secret_arn = module.litellm_config_secret.secret_arn

  # Runtime grants. All three come from modules that are already wired.
  guardrail_arn             = module.guardrail.guardrail_arn
  audit_delivery_stream_arn = module.audit_log.delivery_stream_arn

  # PutRecord takes the stream name, not the ARN. Both are passed so the
  # callback and the IAM grant cannot disagree; the precondition on
  # validate_gateway_iam rejects the half-configured case at plan time.
  audit_delivery_stream_name = module.audit_log.delivery_stream_name

  # Producer-side detection. A record the callback failed to send never reaches
  # Firehose, so nothing in the audit-log module can notice it; the alarm is
  # built on a metric filter over this module's own task log.
  audit_drop_alarm_topic_arns = local.alarm_topic_arns

  # Used by the proxy's `local-grounded` model entry, which retrieves from this
  # knowledge base before dispatching to the self-hosted model. The action
  # exercised is bedrock:Retrieve, not RetrieveAndGenerate: LiteLLM's vector
  # store registry retrieves chunks and prepends them, leaving generation to the
  # named model -- which is why the GPU instance still produces the answer. See
  # "Knowledge-base retrieval" in README.d/03-architecture.md.
  knowledge_base_id       = module.aurora_postgres_bedrock_knowledge_base.knowledge_base_id
  enable_model_invocation = true
  model_arns = [
    module.rag_pipeline.evaluation_model_arn,
    # The underlying model in whichever peer region serves a cross-region
    # inference profile. Cannot be derived from the profile ARN, which is why
    # the evaluate Lambda's own policy carries the same wildcard for the same
    # reason. Named explicitly rather than as a default in the module, because
    # the module cannot know whether the caller is using a cross-region
    # profile at all.
    "arn:aws:bedrock:*::foundation-model/*",
  ]

  # Network placement.
  vpc_id             = module.vpc.vpc_id
  private_subnet_ids = module.vpc.private_subnets

  # Upstream. module.security_groups.llm_port derives from llm_framework, so
  # the proxy and the security-group module cannot disagree about which port
  # the inference server listens on.
  upstream_security_group_id = module.security_groups.sg_app.security_group_id
  upstream_port              = module.security_groups.llm_port

  # Compute. The image is resolved through the pull-through cache rather than
  # ghcr.io directly: that is what the execution role's ECR grants are scoped
  # to, and pulling from the cache keeps the layer inside the VPC.
  container_image = "${module.ecr_cache.github_repository_url}/berriai/litellm:${var.litellm_image_tag}"

  # Gates the task definition on the secret actually holding a value. The
  # secret is created empty by module.litellm_config_secret and populated out
  # of band, so without this the service deploys and the circuit breaker rolls
  # it back several minutes later.
  config_secret_version_written = module.litellm_config_secret.version_written

  # The ALB has no ingress unless one of these is supplied, and the service
  # still stabilises and goes healthy without it -- health checks originate
  # from the ALB, not from outside it. A missing value here therefore produces
  # a working proxy that nothing can reach.
  alb_ingress_cidr_blocks        = var.litellm_alb_ingress_cidr_blocks
  alb_ingress_security_group_ids = var.litellm_alb_ingress_security_group_ids

  # Must match the architecture the image was actually built for. The module
  # default is ARM64, which main-stable supports; this exists so a tag without
  # an arm64 variant does not require editing the module.
  cpu_architecture = var.litellm_cpu_architecture

  # Both are passed so the root's sizing reaches the task definition. This is
  # no longer an OOM correction at the module boundary: the module's memory
  # default is now 2048, the value that failure was fixed with, so the two
  # levels agree on memory.
  #
  # They can differ, and CPU still does:
  #
  #   task_memory   2048 at both levels.
  #   task_cpu      root 1024, module 512. That gap is the 120 s startPeriod
  #                 covering LiteLLM's import graph on a shared half-vCPU, NOT
  #                 the OOM.
  #
  # Raising CPU does not stop a hard memory limit from SIGKILLing the process,
  # and the previous wording implied these two were passed to correct the OOM.
  # Both variables carry that distinction in their own descriptions; this is
  # the point where a reader would otherwise re-derive it wrongly.
  task_cpu    = var.litellm_task_cpu
  task_memory = var.litellm_task_memory

  # An inactivity timer, not a request timer: a non-streamed generation sends
  # no bytes while vLLM works, so the module's 60 s default severs a slow
  # reasoning response at the load balancer and reports it as a 504.
  alb_idle_timeout = var.litellm_alb_idle_timeout

  # The module default is /health/readiness, which fails while no inference
  # instance is running and turns every ALB response into a 503. Exposed so a
  # deployment without Spot capacity can probe liveness instead and get the
  # proxy's own error rather than the load balancer's.
  health_check_path = var.litellm_health_check_path

  # Default INFO. DEBUG shows the request LiteLLM SENT -- URL, headers and JSON
  # body -- and does NOT show the botocore exception behind a guardrail 403.
  # That is measured rather than assumed, and this comment used to claim the
  # opposite, which sent at least one investigation looking for a log line
  # that is never emitted.
  #
  # What DEBUG is good for is confirming the body is well formed, and seeing
  # the Authorization header masked as "Be****ed" once the bearer-token defect
  # is understood. See the variable description and "Guardrail application" in
  # README.d/03-architecture.md.
  log_level = var.litellm_log_level

  # Diagnostic only; see the variable description. Grants a shell in the task
  # as the task role, which answers "does the AWS call work at all under this
  # role" -- and NOT "why did LiteLLM's own request fail".
  #
  # Measured: when the guardrail 403 was finally explained, a boto3 call from
  # that shell SUCCEEDED (it returned action=NONE) while LiteLLM's own call
  # failed, because the defect was in the request LiteLLM built rather than in
  # the permission. A successful shell call means "IAM is fine, look at what
  # the hook sends", not "there is nothing to diagnose".
  enable_execute_command = var.litellm_enable_execute_command

  tags = var.tags
}
