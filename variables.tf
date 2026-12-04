variable "aws_region" {
  description = "AWS Region"
  type        = string
  default     = "ap-southeast-4"
}

variable "project" { default = "myapp" }
variable "environment" { default = "dev" }

variable "vpc_cidr" {
  description = "VPC CIDR"
  type        = string
  default     = "10.0.0.0/16"
}

variable "az_count" {
  description = "Number of Availability Zones"
  type        = number
  default     = 3
}

# NAT Gateway Options
variable "one_nat_gateway_per_az" {
  description = "Create one NAT Gateway per AZ. Mutually exclusive with single_nat_gateway."
  type        = bool
  default     = false
}

variable "single_nat_gateway" {
  description = "Use a single NAT Gateway for all private subnets (cheaper, but no AZ fault tolerance on egress). Mutually exclusive with one_nat_gateway_per_az."
  type        = bool
  default     = true

  validation {
    condition     = !(var.single_nat_gateway && var.one_nat_gateway_per_az)
    error_message = "single_nat_gateway and one_nat_gateway_per_az are mutually exclusive; set at most one to true."
  }
}

# === VPC Endpoints ===
# Override map for the endpoint catalogue in modules/vpc-endpoints/main.tf.
# Unlisted keys fall back to their catalogue default, so this map only needs
# the endpoints you want to differ from the defaults.
#
# Defaults: s3, ecr_api, ecr_dkr, ssm, ssmmessages, logs,
# bedrock_agent_runtime, bedrock_runtime, secretsmanager, kinesis_firehose
# = true; everything else = false.
#
# bedrock_agent_runtime is on by default because the RAG pipeline's evaluate
# Lambda runs inside a private subnet; without this endpoint every
# RetrieveAndGenerate call egresses through the NAT gateway. It is published in
# ap-northeast-2 and NOT in ap-southeast-4, so a deployment there must disable
# it explicitly:
#
#   vpc_endpoints = { bedrock_agent_runtime = false }
#
# Example — endpoints that are still default-off. Do not list an endpoint that
# is already default-on (secretsmanager, bedrock_runtime, kinesis_firehose and
# the six originals): it is created whether or not it appears here, so listing
# it reads as though this map controlled it.
#
#   vpc_endpoints = {
#     sts           = true
#     kms           = true
#     monitoring    = true
#     sagemaker_api = true
#   }
# Keys unavailable in ap-southeast-4 (will fail at apply if enabled):
# sagemaker_featurestore_runtime, bedrock_agent, bedrock_agent_runtime,
# bedrock_agentcore. Note that bedrock_agent_runtime is default-on, so a
# deployment in ap-southeast-4 must disable it rather than merely not enable it.
#
# --- Setting this from the environment ---
# This variable is a map(bool), so TF_VAR_vpc_endpoints must hold an HCL
# object expression, not a bare string. Quote it:
#
#   # add STS and KMS on top of the defaults
#   export TF_VAR_vpc_endpoints='{ sts = true, kms = true }'
#
#   # turn OFF a default-on endpoint (must be an explicit false)
#   export TF_VAR_vpc_endpoints='{ s3 = false }'
#
# There is no "enable only these" mode: the map above yields STS + KMS *plus*
# the ten defaults. Turning a default-on endpoint off means naming it with
# false.
#
# Precedence is the reverse of what most people expect: environment variables
# are the LOWEST precedence source. Any terraform.tfvars, *.auto.tfvars or
# -var-file that sets vpc_endpoints wins over TF_VAR_vpc_endpoints, and
# because the map is replaced wholesale rather than merged key-by-key, the
# file's entire map takes effect. Prefer a file (see
# envs/dev.endpoints.tfvars) when the value needs to be reviewed or shared.
#
# Note the old per-endpoint flags no longer exist: TF_VAR_enable_ecr_endpoint
# has no matching variable and is now ignored silently. ECR (ecr_api and
# ecr_dkr) is on by default, so the equivalent of that export is to set
# nothing at all. Keys not present in the catalogue are rejected at plan time.
variable "vpc_endpoints" {
  description = "Per-endpoint enable/disable overrides for VPC endpoints. Keys must match entries in the module endpoint catalogue."
  type        = map(bool)
  default     = {}
}

variable "extra_endpoint_source_security_group_ids" {
  description = <<-EOT
    Additional security groups permitted to reach the interface VPC endpoints.

    Merged into the endpoint SG's source list alongside sg_app. This exists so
    that registering a new workload's security group is a one-line tfvars edit
    rather than an edit to main.tf, which is the kind of change that gets
    forgotten.

    Use this for any workload beyond the two that main.tf registers directly
    (sg_app and the LiteLLM proxy's security group). The LiteLLM gateway is
    NOT to be listed here: main.tf adds it, and supplying it twice produces
    "source_security_group_ids contains duplicates" from
    validate_vpc_endpoints_sg at plan time.

    Consistent with the module's own validation, entries must be unique: a
    duplicate is rejected at plan time by validate_vpc_endpoints_sg.

    Empty (the default) registers nothing beyond what main.tf already lists:
    sg_app and the LiteLLM proxy's own security group.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.extra_endpoint_source_security_group_ids) == length(distinct(var.extra_endpoint_source_security_group_ids))
    error_message = "extra_endpoint_source_security_group_ids contains duplicates. The endpoint SG creates one ingress rule per entry, and AWS rejects identical rules."
  }
}

variable "azs" {
  description = "List of Availability Zones to use"
  type        = list(string)
  default     = ["ap-southeast-4a", "ap-southeast-4b", "ap-southeast-4c"]

  validation {
    condition     = length(var.azs) >= 1
    error_message = "azs must contain at least one Availability Zone."
  }
}

variable "public_subnets" {
  description = "CIDR blocks for public subnets"
  type        = list(string)
  default     = ["10.0.1.0/24", "10.0.2.0/24", "10.0.3.0/24"]
}

variable "private_app_subnets" {
  description = "CIDR blocks for application tier private subnets. The ASG launches into these subnets and the interface VPC endpoints attach to them, so at least two entries are required."
  type        = list(string)
  default     = ["10.0.11.0/24", "10.0.12.0/24", "10.0.13.0/24"]

  validation {
    # Two AZs with a single app subnet CIDR is silently single-AZ for the app
    # tier: the VPC spans two AZs, but the ASG instances and every interface
    # endpoint land in the first one only. The azs / az_count minimums cannot
    # catch this, because they govern how many AZs the VPC declares rather
    # than how many subnets each tier actually gets.
    #
    # This is a floor of 2, not a ceiling. Keep the list length at or below
    # the number of AZs actually selected (min(az_count, length(azs))): the
    # upstream VPC module maps CIDR index to AZ index, so more subnets than
    # AZs is the combination to avoid.
    condition     = length(var.private_app_subnets) >= 2
    error_message = "private_app_subnets must contain at least 2 CIDRs. The ASG launches into these subnets and the interface VPC endpoints attach to them, so a single entry puts the whole app tier in one AZ even though the VPC spans two. Got ${length(var.private_app_subnets)}."
  }
}

variable "private_db_subnets" {
  description = "CIDR blocks for database tier private subnets. The RAG Aurora cluster is deployed here, so this must contain at least two entries in two different AZs."
  type        = list(string)
  default     = ["10.0.21.0/24", "10.0.22.0/24", "10.0.23.0/24"]

  validation {
    # Gated on enable_database_subnets because the CIDR list is ignored
    # entirely when no database subnets are created — modules/vpc passes [] as
    # database_subnets — so failing on it there would report an error about
    # configuration nothing reads.
    #
    # The ungated form of the same rule lives in modules/vpc/main.tf as the
    # validate_db_subnets precondition, which is still required because that
    # module is usable on its own. Duplication here is layering, not drift:
    # this one reports against the variable you edited, that one protects
    # direct module consumers.
    condition     = !var.enable_database_subnets || length(var.private_db_subnets) >= 2
    error_message = "private_db_subnets must contain at least 2 CIDRs, because the RAG Aurora cluster is deployed into these subnets and aws_db_subnet_group requires two subnets in two different AZs. Got ${length(var.private_db_subnets)}."
  }
}

variable "enable_nat_gateway" {
  description = "Whether to create NAT Gateway(s)"
  type        = bool
  default     = true
}

variable "enable_database_subnets" {
  description = "Whether to create database subnets and DB subnet group. This must remain true: module.aurora_postgres_bedrock_knowledge_base is deployed into these subnets, so disabling them leaves the Aurora cluster and its DB subnet group with no subnet to live in."
  type        = bool
  default     = true
}

variable "external_nat_ip_ids" {
  description = "List of existing Elastic IP allocation IDs to reuse for NAT Gateway"
  type        = list(string)
  default     = []

  validation {
    condition = (
      !var.enable_nat_gateway
      || length(var.external_nat_ip_ids) == 0
      || length(var.external_nat_ip_ids) >= (var.single_nat_gateway ? 1 : length(var.azs))
    )
    error_message = "external_nat_ip_ids, if populated, must contain at least one allocation ID per NAT gateway (1 if single_nat_gateway is true, otherwise one per AZ)."
  }
}

variable "vpc_flow_logs_retention_in_days" {
  description = "Retention period for VPC Flow Logs in CloudWatch (in days)"
  type        = number
  default     = 30
}

variable "dockerhub_ecr_repository_prefix" {
  type        = string
  description = "The prefix for the pull-through cache rule (e.g., 'docker-hub')"
  default     = "docker-hub"
}

variable "dockerhub_upstream_registry_url" {
  type        = string
  description = "The registry URL to cache (e.g., 'registry-1.docker.io' for Docker Hub)"
  default     = "registry-1.docker.io"
}

variable "github_ecr_repository_prefix" {
  type        = string
  description = "The prefix for the pull-through cache rule (e.g., 'ghcr')"
  default     = "ghcr"
}

variable "github_upstream_registry_url" {
  type        = string
  description = "The registry URL to cache (e.g., 'ghcr.io' for github)"
  default     = "ghcr.io"
}

variable "ecr_public_ecr_repository_prefix" {
  type        = string
  description = "The prefix for the pull-through cache rule for ECR Public (e.g., 'ecr-public')"
  default     = "ecr-public"
}

variable "ecr_public_upstream_registry_url" {
  type        = string
  description = "The upstream registry to cache for the ECR Public rule (e.g., 'public.ecr.aws'). Anonymous — no credential is required for this rule."
  default     = "public.ecr.aws"
}

variable "dockerhub_username" {
  type        = string
  description = "Docker Hub username for the ECR cache"
}

variable "dockerhub_password" {
  type        = string
  description = "Docker Hub Personal Access Token (PAT) or password"
  sensitive   = true
}

variable "github_username" {
  type        = string
  description = "Github username for the ECR cache"
}

variable "github_password" {
  type        = string
  description = "Github Personal Access Token (PAT) or password"
  sensitive   = true
}

# Optional: Helper to compute AZs from az_count (if you prefer to keep using az_count)
variable "use_az_count" {
  description = "If true, generate AZs based on az_count instead of using var.azs"
  type        = bool
  default     = false
}

variable "asg_desired_capacity" {
  description = <<-EOT
    Baseline ASG capacity, applied only when the ASG is first created.

    The ASG sets lifecycle.ignore_changes = [desired_capacity], because ASG
    scaling events (Spot rebalance, manual set-desired-capacity) would
    otherwise show up as perpetual plan diffs. The consequence is that
    changing this variable has NO effect on an existing ASG: the plan will
    be silent and the running capacity unchanged.

    To scale an existing deployment, use the API:

      aws autoscaling set-desired-capacity \\
        --auto-scaling-group-name <project>-<environment>-spot-asg \\
        --desired-capacity N \\
        --region <aws_region>

    Scaling to 0, and restoring afterwards, is the first tier of the idle
    profile in README.d/15-idle-and-restore.md.
  EOT
  type        = number
  default     = 1
}

variable "asg_instance_types" {
  type        = list(string)
  description = "Ordered list of instance types for the ASG to use. First entry is prioritized."
  default     = ["c8g.xlarge", "c6g.xlarge", "m6g.xlarge"]
}

variable "use_spot" {
  type    = bool
  default = true
}

variable "llm_model" {
  description = "The llm model to pull during instance startup"
  type        = string
  default     = "qwen2.5-coder:7b"
}
variable "llm_framework" {
  description = "LLM backend to use: 'ollama' or 'vllm'"
  type        = string
  default     = "ollama"

  validation {
    condition     = contains(["ollama", "vllm"], lower(var.llm_framework))
    error_message = "llm_framework must be either 'ollama' or 'vllm'."
  }
}
variable "openclaw_temperature" {
  description = "Temperature setting for OpenClaw responses"
  type        = number
  default     = 0.2
}

variable "openclaw_max_tokens" {
  description = "Maximum tokens for OpenClaw responses"
  type        = number
  default     = 2048
}

variable "ami_name_filter" {
  type        = string
  description = "The name filter regex used to find the base AMI image."
  default     = "al2023-ami-2023.*-kernel-6.18-arm64"
}

variable "ami_architecture" {
  type        = string
  description = "The target CPU architecture filter for the AMI image (arm64 or x86_64)."
  default     = "arm64"
}

variable "os_volume_size" {
  type        = number
  description = "The size of the os volume in GB."
  default     = 40
}

variable "model_volume_size" {
  type        = number
  description = "The size of the dedicated models volume in GB."
  default     = 40
}

variable "model_volume_iops" {
  type        = number
  description = "Baseline IOPS for the gp3 volume. AWS includes 3000 free."
  default     = 12000
}

variable "model_volume_throughput" {
  type        = number
  description = "Throughput in MiB/s for the gp3 volume. AWS includes 125 free."
  default     = 500
}
variable "vllm_quantization" {
  type        = string
  description = "quantization setting for the model. Note the awq is 4-bit, and is the most poplar setting"
  default     = ""
}

variable "vllm_dtype" {
  type        = string
  description = "numerical precision used for model weights and computations."
  default     = "float16"
}

variable "vllm_kv_cache_dtype" {
  type        = string
  description = "the precision of the KV cache (the memory that stores attention keys and values during generation). This can significantly impact VRAM usage and generation speed."
  default     = "auto"
}

variable "vllm_enforce_eager" {
  type        = bool
  description = "Disables CUDA Graphs (which vLLM uses by default for higher throughput)."
  default     = false
}

variable "tensor_parallel_override" {
  type        = string
  description = "Override value for neuron tensor process.  This is used to override the autodetected setting on a larger instance when the model is to be compliled for running on a smaller instance"
  default     = "none"
}

variable "dns_name" {
  description = "host name for the DNS record"
  type        = string
  default     = null
}

variable "zone_name" {
  description = "zone name for the llm endpoint"
  type        = string
  default     = null
}

# === used by Aurora Postgres Bedrock Knowledge Base module ==
# The cluster is wired to module.vpc.database_subnets, so
# enable_database_subnets (above) must remain true and private_db_subnets must
# span at least two AZs. Neither the app tier nor Bedrock loses access:
# app-tier connectivity is granted by security-group reference, and Bedrock
# writes vectors through the RDS Data API.

variable "aurora_postgres_min_acus" {
  description = <<-EOT
    Minimum ACUs for the Aurora Serverless v2 cluster.

    0 is a special value and the only way to take the database out of the
    idle bill without destroying it: it enables auto-pause, so the cluster
    scales to zero and stops billing for compute once it has been idle for
    var.aurora_postgres_seconds_until_auto_pause. Any other value keeps at
    least that much capacity provisioned continuously, which is the largest
    fixed cost in an otherwise idle deployment.

    Two consequences worth weighing before choosing 0:

      - Resume is not instant. The first query after a pause waits for the
        cluster to acquire capacity, typically tens of seconds. The ingest
        path absorbs that inside its own polling loop; a RetrieveAndGenerate
        issued after a long idle period waits for it directly.
      - Auto-pause depends on the engine version supporting scale-to-zero.
        An engine that does not will accept the setting and never pause, so
        verify with `aws rds describe-db-clusters` that the cluster actually
        reaches the paused state rather than assuming it from the apply.

    Values between 0 and 0.5 are not valid capacity units and are rejected at
    plan time.
  EOT
  type        = number
  default     = 0.5

  validation {
    condition     = var.aurora_postgres_min_acus >= 0
    error_message = "aurora_postgres_min_acus must be 0 (auto-pause) or at least 0.5. Values between 0 and 0.5 are not valid Aurora capacity units."
  }
}

variable "aurora_postgres_max_acus" {
  description = "Maximum ACUs for the Aurora Serverless v2 cluster"
  type        = number
  default     = 2

  validation {
    condition     = var.aurora_postgres_max_acus >= var.aurora_postgres_min_acus
    error_message = "aurora_postgres_max_acus must be greater than or equal to aurora_postgres_min_acus."
  }
}

variable "aurora_postgres_seconds_until_auto_pause" {
  description = <<-EOT
    Idle seconds before the cluster scales to zero. Only applied when
    aurora_postgres_min_acus is 0; Aurora accepts SecondsUntilAutoPause only
    with a minimum capacity of 0, so the argument is omitted otherwise.

    AWS accepts 300 to 86400. The floor of 300 s is why this cannot be tuned
    to something like 60: a shorter window would spend more time resuming
    than serving for a workload that runs a few times a day.

    Longer values trade a few dollars of compute for fewer cold starts. The
    default of 300 is the most aggressive setting AWS allows, appropriate when
    the goal is minimum idle cost and occasional latency is acceptable.
  EOT
  type        = number
  default     = 300

  validation {
    condition     = var.aurora_postgres_seconds_until_auto_pause >= 300 && var.aurora_postgres_seconds_until_auto_pause <= 86400
    error_message = "aurora_postgres_seconds_until_auto_pause must be between 300 (5 minutes, the AWS minimum) and 86400 (24 hours)."
  }
}

variable "aurora_postgres_engine_ver" {
  description = "Aurora PostgreSQL engine version, e.g. \"18.6\". Available versions are region-specific. Verify with: aws rds describe-db-engine-versions --engine aurora-postgresql --region <region>"
  type        = string
  default     = "18.6"
}

variable "embedding_model_id" {
  description = "Embedding model id to use for generating embeddings for the RAG database"
  type        = string
  default     = "amazon.titan-embed-text-v2:0"
}

variable "aurora_postgres_vector_dimension" {
  description = "Number of dimensions in the knowledge base vector column. Null means the default for embedding_model_id. Must match what the embedding model actually emits; setting it lower than the model emits makes every ingest fail. Changing it on a populated table requires a manual migration — the schema step fails loudly rather than silently keeping the old dimension."
  type        = number
  default     = null
}

variable "aurora_postgres_embedding_model_dimensions" {
  description = "Extra or overriding entries for the embedding model dimension catalogue in the Aurora knowledge base module. Entries are merged over the built-in list, so only supply models you want to add or replace. The first entry of each list is the model's default dimension."
  type        = map(list(number))
  default     = {}
}

# === used by rag-pipeline module ===
variable "enable_documents_bucket_s3_trigger" {
  type    = bool
  default = true
}

variable "ingestion_prefix" {
  description = <<-EOT
    S3 key prefix holding the corpus.

    One value governs two things, deliberately. The root passes it to:

      1. module.rag_pipeline, where it becomes the EventBridge key filter --
         WHICH uploads trigger an ingest.
      2. module.aurora_postgres_bedrock_knowledge_base, where it becomes the
         data source's inclusion_prefixes -- WHAT gets embedded.

    Deriving both from this single variable is what prevents the two from
    drifting apart. A mismatch is silent in both directions: an object inside
    the synced scope but outside the trigger prefix is ingested only when
    something else triggers a run; an object inside the trigger prefix but
    outside the synced scope starts a job that finds nothing.

    Empty (the default) means the whole bucket for both, preserving the
    previous behaviour. That is safe only while the evaluation dataset lives in
    a different bucket: inclusion_prefixes is an allow-list with no deny form,
    so an evaluation dataset under the corpus prefix would be embedded and
    become retrievable, making the evaluation score the pipeline against its
    own corpus. modules/rag-pipeline fails the plan for that combination.

    Adopting a prefix such as "documents/" is a one-time migration: relocate
    the existing objects, then re-ingest. The next job reports the old URIs as
    deleted and the new ones as new -- Bedrock tracks documents by URI, so this
    is a clean re-embed rather than a duplicate.
  EOT
  type        = string
  default     = ""

  validation {
    # A bare "documents" also matches "documents-archive/", which is a
    # different dataset. The trailing separator is what makes the prefix mean
    # exactly what it says, and it is cheap to enforce here rather than
    # discover as a stray document in retrieval results.
    condition     = var.ingestion_prefix == "" || endswith(var.ingestion_prefix, "/")
    error_message = "ingestion_prefix must be empty or end with \"/\" (e.g. \"documents/\"). A bare \"documents\" would also match \"documents-archive/\"."
  }
}

variable "rag_pipeline_batching_window_seconds" {
  type    = number
  default = 180 # 3 minutes
}

variable "rag_pipeline_lambda_batch_size" {
  type    = number
  default = 100
}

variable "rag_pipeline_name_prefix" {
  type    = string
  default = "rag-pipeline"
}

variable "rag_pipeline_number_of_results" {
  description = "Chunks RetrieveAndGenerate may ground each answer in during evaluation. Recorded in every report's metadata, because changing it moves the avg_token_overlap and citation_count baselines."
  type        = number
  default     = 5

  validation {
    condition     = var.rag_pipeline_number_of_results >= 1 && var.rag_pipeline_number_of_results <= 25
    error_message = "rag_pipeline_number_of_results must be between 1 and 25. More chunks cost more tokens per question and lengthen the run against the evaluate Lambda's 900 s timeout."
  }
}

variable "rag_pipeline_alarm_sns_topic_arns" {
  description = <<-EOT
    SNS topics notified when a pipeline execution fails or the ingestion
    dead-letter queue is non-empty.

    Empty (the default) still creates both alarms: they enter ALARM state and
    are visible in describe-alarms and the console, which is how a silently
    failing ingestion would have been noticed without a manual investigation.
    Nothing is notified until a topic is supplied.

    Any topic supplied must permit cloudwatch.amazonaws.com to sns:Publish, or
    the alarm fires and the notification is dropped. This configuration does
    not create the topic: creating it plus a confirmed subscription is not
    something a root module should do on the operator's behalf.
  EOT
  type        = list(string)
  default     = []
}

variable "evaluation_results_bucket_folder" {
  type    = string
  default = "evaluation-results"
}

variable "knowledge_base_evaluation_model_id" {
  type        = string
  description = <<-EOT
    Model used by RetrieveAndGenerate.

    Three accepted forms, all resolved by the rag-pipeline module's
    local.evaluation_model_arn:

      1. A bare foundation-model ID, e.g. "amazon.titan-text-express-v1".
         Expanded to arn:aws:bedrock:<region>::foundation-model/<id>.

      2. A cross-region inference-profile ID, prefixed us./eu./apac./us-gov.,
         e.g. "apac.amazon.nova-lite-v1:0". Expanded to
         arn:aws:bedrock:<region>:<account>:inference-profile/<id>.

      3. A full ARN, passed through unchanged. Use this for an application
         inference profile, whose ID does not carry the geographic prefix.

    Form 2 is required whenever the model cannot be invoked on demand with
    on-demand throughput. Nova models in ap-northeast-2 are an example: form 1
    produces

      ValidationException: Invocation of model ID amazon.nova-lite-v1:0 with
      on-demand throughput isn't supported. Retry your request with the ID or
      ARN of an inference profile that contains this model.

    The module's IAM policy already allows the underlying model in every
    region and the inference-profile resource in this account, so switching
    between the three forms requires only this variable; nothing else changes.
  EOT
}

variable "golden_dataset_s3_uri" {
  description = "S3 URI of the JSONL golden dataset used to evaluate the Knowledge Base (e.g. s3://my-bucket/golden/eval.jsonl). The evaluation Lambda reads this object via s3:GetObject; the IAM policy is scoped to this exact object, so changing the URI changes the granted permissions. Must not fall inside var.ingestion_prefix when both live in the documents bucket: the plan rejects that, because embedded reference answers would make the evaluation score the pipeline against its own corpus."
  type        = string
}

# ======

variable "litellm_image_tag" {
  description = <<-EOT
    Tag of the LiteLLM image to run, resolved through the GHCR pull-through
    cache as <account>.dkr.ecr.<region>.amazonaws.com/ghcr/berriai/litellm:<tag>.

    Defaults to main-stable. Prefer pinning: this tag moves, so a rebuild can
    pick up different code with no Terraform diff to review. A digest is
    better still, if the cache supports it for this repository.
  EOT
  type        = string
  default     = "main-stable"

  validation {
    condition     = length(trimspace(var.litellm_image_tag)) > 0
    error_message = "litellm_image_tag must not be empty."
  }
}

variable "litellm_alb_ingress_cidr_blocks" {
  description = "CIDR blocks allowed to reach the proxy's internal ALB. Empty (the default) creates no CIDR ingress, so the ALB is unreachable until something supplies this or litellm_alb_ingress_security_group_ids. A default of 0.0.0.0/0 would make this a public ALB, which is the opposite of the stack's design goal."
  type        = list(string)
  default     = []
}

variable "litellm_alb_ingress_security_group_ids" {
  description = "Security group ids allowed to reach the proxy's internal ALB. Merged with litellm_alb_ingress_cidr_blocks rather than replacing it."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Common tags to apply to all resources"
  type        = map(string)
  default     = {}
}
