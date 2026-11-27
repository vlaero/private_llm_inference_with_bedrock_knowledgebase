variable "aws_region" {
  type        = string
  description = "The target AWS region for deployment"
  default     = "us-east-1"
}

variable "project" {
  type        = string
  description = "Project identifier used as the first component of every resource name. Combined with environment to keep names unique when several projects share an account and region."
}

variable "environment" {
  type        = string
  description = "Environment identifier used for naming resources (e.g., dev, prod, personal)"
  default     = "personal"
}

# --- Networking & Security Variables ---
variable "vpc_id" {
  type        = string
  description = "ID of your existing VPC where the Aurora cluster will be deployed"
}

variable "subnet_ids" {
  type        = list(string)
  description = "List of private subnet IDs from your existing VPC for the Aurora DB subnet group"
}

variable "allowed_security_group_ids" {
  type        = list(string)
  description = "List of application-tier security group IDs allowed to connect over port 5432"
  default     = []
}

variable "allowed_cidr_blocks" {
  type        = list(string)
  description = "List of CIDR blocks allowed to connect directly to Aurora (e.g., VPN or corporate ranges)"
  default     = []
}

# --- Database Customization Variables ---
variable "database_name" {
  type        = string
  description = "Name of the default database created inside the Aurora cluster"
  default     = "ragdb"
}

variable "master_username" {
  type        = string
  description = "Master username for the Aurora PostgreSQL cluster"
  default     = "dbadmin"
}

variable "min_capacity" {
  type        = number
  description = <<-EOT
    Minimum ACUs (Aurora Capacity Units) for Serverless v2 scaling.

    0 is a special value: it enables auto-pause, so the cluster scales to zero
    and stops billing for compute after seconds_until_auto_pause with no
    connections. Any other value keeps at least one ACU provisioned
    continuously, which is the dominant fixed cost of an idle deployment.

    Auto-pause is only supported with a Serverless v2 engine version AWS
    supports for scale-to-zero, and the resume is not instantaneous -- the
    first query after a pause waits for the cluster to come back, typically
    tens of seconds. Ingestion absorbs that inside its polling loop; a
    RetrieveAndGenerate issued immediately after a long idle period does not.

    The default is unchanged at 0.5 so this module keeps its previous
    behaviour unless a caller opts in.
  EOT
  default     = 0.5

  validation {
    condition     = var.min_capacity >= 0
    error_message = "min_capacity must be 0 (auto-pause) or at least 0.5. Values between 0 and 0.5 are not valid Aurora capacity units."
  }
}

variable "max_capacity" {
  type        = number
  description = "Maximum ACUs (Aurora Capacity Units) for Serverless v2 scaling"
  default     = 2.0

  validation {
    # Reachable only because min_capacity now accepts 0: without this, a
    # caller could set both to 0 and produce a cluster that scales to zero and
    # never comes back up, since nothing would allow it to acquire capacity.
    condition     = var.max_capacity >= 0.5
    error_message = "max_capacity must be at least 0.5. Setting it to 0 alongside min_capacity = 0 leaves the cluster with no capacity to scale into."
  }
}

variable "seconds_until_auto_pause" {
  type        = number
  description = <<-EOT
    Idle seconds before an auto-pausing cluster scales to zero.

    Only applied when min_capacity is 0 -- the argument is omitted entirely
    otherwise, because Aurora accepts SecondsUntilAutoPause only when
    MinCapacity is 0 (see the resource in main.tf).

    AWS accepts 300 to 86400. The floor of 300 s is why this cannot be tuned
    down to something like 60 for a tight cost profile: a shorter window would
    spend more time resuming than serving for a workload that runs a few times
    a day.

    The trade-off is resume latency. Every pause costs one cold start on the
    next query, so a value at the low end of the range suits a workload with
    occasional bursts, while a high value suits one that is idle for days and
    values predictability over the last few dollars of compute.
  EOT
  default     = 300

  validation {
    condition     = var.seconds_until_auto_pause >= 300 && var.seconds_until_auto_pause <= 86400
    error_message = "seconds_until_auto_pause must be between 300 (5 minutes, the AWS minimum) and 86400 (24 hours)."
  }
}

variable "engine_version" {
  type        = string
  description = "PostgreSQL engine version for the Aurora cluster. Must remain a string: as a number, a minor version such as 15.10 would be silently coerced to 15.1. Available versions are region-specific — this default is confirmed present in ap-southeast-4; verify for other regions with: aws rds describe-db-engine-versions --engine aurora-postgresql --region <region>"
  default     = "18.6"
}

# --- Bedrock Configuration Variable ---
variable "embedding_model_id" {
  type        = string
  description = "Bedrock foundation model ID for embeddings (dynamically bound to aws_region). The model determines how many dimensions each stored vector has; see embedding_model_dimensions and vector_dimension."
  default     = "amazon.titan-embed-text-v2:0"
}

variable "embedding_model_dimensions" {
  type        = map(list(number))
  description = <<-EOT
    Extra or overriding entries for the built-in embedding model dimension
    catalogue in main.tf. Supply only the models you want to add or replace;
    entries are merged over the built-in list, so the defaults for
    amazon.titan-embed-text-v1, amazon.titan-embed-text-v2:0 and the Cohere
    v3 models are unaffected. The first entry of each list is treated as the
    model's default dimension.
  EOT
  default     = {}
}

variable "vector_dimension" {
  type        = number
  description = <<-EOT
    Number of dimensions of the bedrock_integration.bedrock_kb.vector column.
    Null means "use the default dimension for embedding_model_id".

    This must equal the number of dimensions the embedding model actually
    emits at ingest time. Bedrock Knowledge Bases derives that from the model,
    not from this value, so setting it lower than the model emits makes every
    ingestion job fail with a dimension mismatch. Reducing it is only safe if
    the model itself can be told to emit fewer dimensions.

    Changing this value on a table that already holds rows requires a manual
    migration: pgvector has no cast between different vector dimensions. The
    schema-initialisation step re-asserts the column type, so an un-migrated
    change fails loudly rather than silently leaving the old dimension in
    place.
  EOT
  default     = null
}

variable "data_source_bucket_arn" {
  type        = string
  default     = null
  description = <<-EOT
    ARN of the S3 bucket holding the source documents. Only used when
    create_data_source is true. Null means no bucket: no data source will be
    created, and this variable is ignored.

    Deliberately NOT the trigger for whether the data source exists. When the
    bucket is created by a sibling module in the same apply, this value is an
    AWS-computed attribute that is unknown at plan time, so using it as a
    `count` condition fails with "Invalid count argument". Set
    create_data_source instead.
  EOT

  validation {
    condition     = var.data_source_bucket_arn == null || can(regex("^arn:aws[a-z-]*:s3:::", var.data_source_bucket_arn))
    error_message = "data_source_bucket_arn, when set, must be an S3 bucket ARN of the form arn:aws:s3:::bucket-name."
  }
}

variable "create_data_source" {
  type        = bool
  description = <<-EOT
    Whether to create an aws_bedrockagent_data_source against
    data_source_bucket_arn.

    Must be a plan-time-known boolean. data_source_bucket_arn cannot be used
    as the trigger because when the bucket is created by a sibling module in
    the same apply its ARN is only resolved at apply, and OpenTofu rejects
    unknown count values.

    Defaults to false so callers that have no bucket do not need to supply it.
    A caller wiring up a documents bucket must set this to true.
  EOT
  default     = false
}

variable "data_source_inclusion_prefixes" {
  type        = list(string)
  default     = []
  description = <<-EOT
    S3 key prefixes the data source syncs. Empty means the whole bucket, which
    is the previous behaviour.

    Set this to the corpus prefix (e.g. ["documents/"]) when the bucket holds
    anything that must not be embedded. inclusion_prefixes is an ALLOW-list
    with no deny form, so exclusion is expressed by narrowing the scope rather
    than by naming what to skip.

    The case this exists for: an evaluation dataset stored in the same bucket
    as the corpus. If it falls inside the synced scope, its reference answers
    are embedded, become retrievable, and the evaluation starts scoring the
    pipeline against its own corpus -- plausible-looking numbers measuring
    nothing. modules/rag-pipeline fails the plan for that combination when it
    can detect it; this variable is what makes the safe layout possible.

    Keep this in step with the EventBridge trigger prefix (both derive from
    the root's ingestion_prefix) so uploads and embedded scope agree.
  EOT

  validation {
    # Empty is valid (whole bucket). Non-empty entries must end with "/" --
    # a bare "documents" also matches "documents-archive/", which is the class
    # of silent over-inclusion this variable exists to prevent.
    condition     = alltrue([for p in var.data_source_inclusion_prefixes : endswith(p, "/")])
    error_message = "Each entry in data_source_inclusion_prefixes must end with \"/\" (e.g. \"documents/\"). A bare \"documents\" would also match \"documents-archive/\"."
  }
}

variable "tags" {
  type        = map(string)
  description = "Common tags applied to every resource in this module"
  default     = {}
}
