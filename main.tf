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

  # Each workload that must use the VPC endpoints adds its SG id here.
  # When the database workload module exists, append:
  #   module.rds.security_group_id
  source_security_group_ids = [
    module.security_groups.sg_app.security_group_id,
  ]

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

  asg_instance_types      = var.asg_instance_types
  ami_name_filter         = var.ami_name_filter
  ami_architecture        = var.ami_architecture
  backup_bucket_name      = module.backup_bucket.bucket_name
  desired_capacity        = var.asg_desired_capacity
  fqdn                    = module.dns.fqdn
  route53_zone_arn        = module.dns.zone_arn
  route53_zone_id         = module.dns.zone_id
  # Gate the Route53 update policy on a plan-time-known input. Deriving it
  # inside the module from aws_route53_zone attributes would make `count`
  # unknown whenever the zone is created or replaced, which OpenTofu rejects
  # with "Invalid count argument".
  enable_route53_update_policy = var.zone_name != null
  llm_framework           = var.llm_framework
  llm_model               = var.llm_model
  os_volume_size          = var.os_volume_size
  model_volume_size       = var.model_volume_size
  model_volume_iops       = var.model_volume_iops
  model_volume_throughput = var.model_volume_throughput
  openclaw_temperature    = var.openclaw_temperature
  openclaw_max_tokens     = var.openclaw_max_tokens
  tensor_parallel_override = var.tensor_parallel_override
  use_spot                = var.use_spot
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
  dockerhub_username = var.dockerhub_username
  dockerhub_password = var.dockerhub_password # Marked sensitive
  github_ecr_repository_prefix = var.github_ecr_repository_prefix
  github_upstream_registry_url = var.github_upstream_registry_url
  github_username = var.github_username
  github_password = var.github_password # Marked sensitive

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

  project                 = var.project
  environment             = var.environment
  aws_region              = var.aws_region
  vpc_id                  = module.vpc.vpc_id
  subnet_ids              = module.vpc.database_subnets

  # Capacity. Setting min to 0 enables auto-pause, which is the only way to
  # take the database out of the idle bill without destroying it; the pause
  # window is only honoured in that case. Both have defaults, so a deployment
  # that does not care about idle cost needs to set neither.
  min_capacity             = var.aurora_postgres_min_acus
  max_capacity             = var.aurora_postgres_max_acus
  seconds_until_auto_pause = var.aurora_postgres_seconds_until_auto_pause

  engine_version          = var.aurora_postgres_engine_ver
  embedding_model_id      = var.embedding_model_id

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
  aws_region              = var.aws_region
  results_bucket_arn      = module.evaluation_results_bucket.bucket_arn
  results_prefix          = var.evaluation_results_bucket_folder
  evaluation_model_id     = var.knowledge_base_evaluation_model_id

  # Retrieval width for the evaluation path, and the alarm notification
  # target. Both have module defaults, so passing them from the root is only
  # about making them adjustable per environment without editing the module.
  evaluation_number_of_results = var.rag_pipeline_number_of_results
  alarm_sns_topic_arns         = var.rag_pipeline_alarm_sns_topic_arns

  vpc_security_group_ids = [module.security_groups.sg_app.security_group_id]
  vpc_id                 = module.vpc.vpc_id
  vpc_subnet_ids         = module.vpc.private_subnets

  tags = var.tags
}
