# --- VECTOR DIMENSION RESOLUTION ---

locals {
  # Dimensions each embedding model can emit, keyed by Bedrock model ID.
  # Merged over any caller-supplied entries so a new model can be adopted
  # without editing this file. The first entry of each list is treated as
  # the model's default dimension.
  #
  # These are the dimensions the model emits when Bedrock Knowledge Bases
  # invokes it. Titan Text Embeddings V2 can emit 512 or 256 instead of 1024,
  # but only if the caller passes the `dimensions` parameter to InvokeModel —
  # Knowledge Bases does not, so 1024 is what a KB-backed ingest produces.
  embedding_model_dimensions = merge(
    {
      "amazon.titan-embed-text-v1"   = [1536]
      "amazon.titan-embed-text-v2:0" = [1024, 512, 256]
      "cohere.embed-english-v3"      = [1024]
      "cohere.embed-multilingual-v3" = [1024]
    },
    var.embedding_model_dimensions,
  )

  allowed_dimensions = lookup(local.embedding_model_dimensions, var.embedding_model_id, [])

  # An explicit var.vector_dimension wins; otherwise fall back to the model's
  # default. Null here means the model is not in the catalogue at all, which
  # the precondition below turns into a readable error.
  vector_dimension = (
    var.vector_dimension != null
    ? var.vector_dimension
    : try(local.allowed_dimensions[0], null)
  )

  # Auto-pause is only accepted by Aurora when the minimum capacity is
  # exactly 0, so the argument is omitted (null) in every other case rather
  # than sent and ignored or rejected. Computed once here so the resource below
  # stays declarative and the reasoning lives in one place.
  auto_pause_seconds = var.min_capacity == 0 ? var.seconds_until_auto_pause : null
}

# Fail at plan time rather than at ingest time. A dimension the model cannot
# emit produces a column that accepts inserts from the schema step and then
# rejects every vector the knowledge base sends it.
resource "terraform_data" "validate_vector_dimension" {
  input = local.vector_dimension

  lifecycle {
    precondition {
      condition     = length(local.allowed_dimensions) > 0
      error_message = "No dimension catalogue entry for embedding model '${var.embedding_model_id}'. Add one via var.embedding_model_dimensions, or set var.vector_dimension explicitly."
    }

    precondition {
      condition     = local.vector_dimension == null || contains(local.allowed_dimensions, local.vector_dimension)
      error_message = "vector_dimension ${coalesce(local.vector_dimension, 0)} is not supported by '${var.embedding_model_id}'. Supported: ${join(", ", [for d in local.allowed_dimensions : tostring(d)])}."
    }

    precondition {
      condition     = local.vector_dimension == null || (local.vector_dimension > 0 && local.vector_dimension <= 2000)
      error_message = "vector_dimension must be between 1 and 2000. The HNSW index created by this module cannot be built above 2000 dimensions, which is lower than the vector type's own 16000-dimension limit."
    }
  }
}

# create_data_source is a plan-time boolean precisely so the data source's
# `count` can be decided without knowing whether the bucket exists yet. The
# ARN is not usable for that decision because a bucket created by a sibling
# module in the same apply has an ARN that is unknown until apply.
#
# This resource enforces the pairing: create_data_source = true with a null
# ARN is a configuration error. Where the ARN is unknown at plan time the
# check is deferred to apply, which is fine — it will still fire before the
# data source resource is created.
resource "terraform_data" "validate_data_source_config" {
  input = {
    create = var.create_data_source
    arn    = var.data_source_bucket_arn
  }

  lifecycle {
    precondition {
      condition     = !var.create_data_source || var.data_source_bucket_arn != null
      error_message = "create_data_source = true requires data_source_bucket_arn to be set."
    }
  }
}


# --- IAM ---

# Execution role for the Bedrock Knowledge Base. This is the single role the
# service assumes: it needs to invoke the embedding model, read the source
# document bucket, read the RDS-managed master user secret, call the RDS Data
# API to write vectors, and describe the cluster and its instances. There is
# no separate connection role — the RDS storage backend has no
# `primary_role_arn` argument; it uses this role.
resource "aws_iam_role" "bedrock_execution" {
  name = "${var.project}-${var.environment}-bedrock-kb-execution-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "bedrock.amazonaws.com"
        }
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      }
    ]
  })

  tags = var.tags
}

resource "aws_iam_role_policy" "bedrock_execution_policy" {
  name = "${var.project}-${var.environment}-bedrock-kb-execution-policy"
  role = aws_iam_role.bedrock_execution.id

  # The S3 statement is appended only when a data source is being created, so
  # a deployment with no data source does not carry unused S3 permissions.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid      = "AllowModelInvocation"
          Effect   = "Allow"
          Action   = "bedrock:InvokeModel"
          Resource = "arn:aws:bedrock:${var.aws_region}::foundation-model/${var.embedding_model_id}"
        },
        {
          Sid    = "AllowSecretsManagerAccess"
          Effect = "Allow"
          Action = [
            "secretsmanager:GetSecretValue",
            "secretsmanager:DescribeSecret"
          ]
          Resource = [aws_rds_cluster.rag_db.master_user_secret[0].secret_arn]
        },
        {
          # Control-plane read access. Bedrock validates the rds_configuration
          # block during CreateKnowledgeBase by assuming this role and calling
          # the RDS describe APIs; without these the create fails with
          # "no identity-based policy allows the action rds:DescribeDBClusters"
          # even though the Data API write path is already permitted below.
          #
          # Both actions are read-only. DescribeDBClusters is authorised
          # against the cluster ARN; DescribeDBInstances against the instance
          # ARN. The instance is included because Bedrock resolves the writer
          # instance in the same validation pass, so granting only the
          # cluster action tends to surface the instance one on the next
          # attempt.
          Sid    = "AllowRDSClusterDescribe"
          Effect = "Allow"
          Action = [
            "rds:DescribeDBClusters",
            "rds:DescribeDBInstances"
          ]
          Resource = [
            aws_rds_cluster.rag_db.arn,
            aws_rds_cluster_instance.rag_instance.arn
          ]
        },
        {
          Sid    = "AllowRDSServerlessDataAPI"
          Effect = "Allow"
          Action = [
            "rds-data:ExecuteStatement",
            "rds-data:BatchExecuteStatement",
            "rds-data:BeginTransaction",
            "rds-data:CommitTransaction",
            "rds-data:RollbackTransaction"
          ]
          Resource = [aws_rds_cluster.rag_db.arn]
        },
      ],
      var.create_data_source ? [
        {
          Sid    = "AllowDataSourceBucketRead"
          Effect = "Allow"
          Action = [
            "s3:GetObject",
            "s3:ListBucket"
          ]
          Resource = [
            var.data_source_bucket_arn,
            "${var.data_source_bucket_arn}/*"
          ]
        },
      ] : [],
    )
  })
}

data "aws_caller_identity" "current" {}


# --- NETWORKING & SECURITY ---

resource "aws_db_subnet_group" "rag_subnet_group" {
  name       = "${var.project}-${var.environment}-rag-subnet-group"
  subnet_ids = var.subnet_ids

  tags = merge(var.tags, { Name = "${var.project}-${var.environment}-rag-db-subnet-group" })
}

resource "aws_security_group" "rag_db_sg" {
  name        = "${var.project}-${var.environment}-rag-db-sg"
  description = "Security group for RAG Aurora PostgreSQL cluster"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, { Name = "${var.project}-${var.environment}-rag-db-sg" })
}

resource "aws_security_group_rule" "allow_app_sgs" {
  count                    = length(var.allowed_security_group_ids)
  type                     = "ingress"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  source_security_group_id = var.allowed_security_group_ids[count.index]
  security_group_id        = aws_security_group.rag_db_sg.id
}

resource "aws_security_group_rule" "allow_cidrs" {
  count             = length(var.allowed_cidr_blocks) > 0 ? 1 : 0
  type              = "ingress"
  from_port         = 5432
  to_port           = 5432
  protocol          = "tcp"
  cidr_blocks       = var.allowed_cidr_blocks
  security_group_id = aws_security_group.rag_db_sg.id
}

# --- DATABASE CLUSTER ---

resource "aws_rds_cluster" "rag_db" {
  cluster_identifier          = "${var.project}-${var.environment}-rag-cluster"
  engine                      = "aurora-postgresql"
  engine_version              = var.engine_version
  database_name               = var.database_name
  master_username             = var.master_username
  manage_master_user_password = true
  skip_final_snapshot         = true
  enable_http_endpoint        = true # Enables RDS Data API for Bedrock & local-exec

  db_subnet_group_name   = aws_db_subnet_group.rag_subnet_group.name
  vpc_security_group_ids = [aws_security_group.rag_db_sg.id]

  serverlessv2_scaling_configuration {
    min_capacity = var.min_capacity
    max_capacity = var.max_capacity

    # Omitted (null) unless min_capacity is 0. Aurora accepts
    # SecondsUntilAutoPause only when MinCapacity is 0; sending it alongside a
    # provisioned minimum is at best ignored, so the ternary keeps the argument
    # out of the request entirely in that case. See local.auto_pause_seconds.
    seconds_until_auto_pause = local.auto_pause_seconds
  }

  tags = merge(var.tags, { Name = "${var.project}-${var.environment}-rag-cluster" })
}

resource "aws_rds_cluster_instance" "rag_instance" {
  identifier         = "${var.project}-${var.environment}-rag-instance"
  cluster_identifier = aws_rds_cluster.rag_db.id
  instance_class     = "db.serverless"
  engine             = aws_rds_cluster.rag_db.engine
  # Taken from the input variable rather than the cluster attribute: reading
  # aws_rds_cluster.rag_db.engine_version is a computed value and is the
  # documented cause of "Provider produced inconsistent final plan" during
  # engine version upgrades.
  engine_version = var.engine_version

  tags = merge(var.tags, { Name = "${var.project}-${var.environment}-rag-instance" })
}

# --- AUTOMATED DATABASE SCHEMA INITIALIZATION ---

resource "null_resource" "init_db_schema" {
  triggers = {
    cluster_arn      = aws_rds_cluster.rag_db.arn
    database_name    = var.database_name
    vector_dimension = local.vector_dimension

    # Bump this whenever the SQL in the provisioner below changes.
    #
    # The SQL body is not part of the trigger set, so editing it alone does
    # NOT cause the provisioner to re-run: Terraform sees an unchanged
    # null_resource and skips it. That silently leaves the old schema in
    # place and the same error on the next apply. Changing this value forces
    # a replace, which re-executes every statement.
    #
    # All statements are idempotent (IF NOT EXISTS / no-op when already
    # correct), so re-running is safe.
    #
    #   1 = initial schema: vector extension, schema, table, HNSW + metadata
    #       GIN index.
    #   2 = added the tsvector GIN index on the text field, required by
    #       Bedrock's RDS storage backend ("chunk column must be indexed").
    #   3 = added the document_name column. Bedrock writes it even though the
    #       knowledge base's field_mapping names only id/vector/chunk/metadata,
    #       and pgvector rejected every insert with SQLState 42703
    #       (undefined_column) until it existed. See the note above the
    #       ALTER TABLE below.
    #   4 = added the filename column, so a sidecar may declare "filename"
    #       alongside "document_name". Same error, same cause: every key in a
    #       sidecar's metadataAttributes is inserted into a column of that
    #       name, so a key without a column fails every document in the sync.
    #       See the note above the ALTER TABLE below.
    schema_version = "4"
  }

  provisioner "local-exec" {
    # set -e is required: without it the shell returns the exit status of the
    # last statement only, so a failed CREATE EXTENSION or CREATE TABLE is
    # silently ignored as long as the final CREATE INDEX succeeds.
    #
    # Requires the AWS CLI on the machine running Terraform, with permission
    # to call rds-data:ExecuteStatement against this cluster. Satisfied by
    # CloudShell, which has the CLI preinstalled and inherits the calling
    # principal's permissions.
    #
    # --region is passed explicitly on every call. Without it the CLI falls
    # back to AWS_REGION / AWS_DEFAULT_REGION, which is the region the shell
    # session was opened in and need not match var.aws_region. A mismatch
    # fails with ResourceNotFoundException against the cluster ARN after the
    # cluster has already been created. Pinning it to var.aws_region keeps
    # the local-exec aligned with the region the provider is configured for.
    command = <<EOF
      set -e

      # Enable vector extension
      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE EXTENSION IF NOT EXISTS vector;"

      # Create dedicated schema & table
      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE SCHEMA IF NOT EXISTS bedrock_integration;"

      # document_name is nullable on purpose: it is not part of the field
      # mapping, so Bedrock decides what to put in it (it is the column it
      # derives from the source document's name / metadata sidecar). Declaring
      # it NOT NULL or giving it a default would impose a constraint the
      # service does not know about.
      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE TABLE IF NOT EXISTS bedrock_integration.bedrock_kb (id UUID PRIMARY KEY, chunk TEXT NOT NULL, vector VECTOR(${local.vector_dimension}) NOT NULL, metadata JSONB, document_name TEXT);"

      # CREATE TABLE IF NOT EXISTS is a no-op against a table that already
      # exists, so these columns have to be added separately for any cluster
      # created before their schema_version. ADD COLUMN IF NOT EXISTS makes
      # them idempotent, which is what the always-re-run provisioner needs.
      #
      # THE RULE BOTH COLUMNS COME FROM, stated once because it took three
      # investigations to read it off the error:
      #
      #   every key in a sidecar's metadataAttributes is inserted into a
      #   COLUMN of that name, not into the metadata JSONB column.
      #
      # So declaring an attribute is a schema change, and a key with no
      # column fails the insert for every document in the sync. The error
      # names the column:
      #
      #   ERROR: column "document_name" of relation "bedrock_kb" does not
      #   exist; Position: 89; SQLState: 42703
      #
      # which is what all 20 documents failed with before document_name
      # existed, and what all 21 failed with when a sidecar declared
      # "filename" afterwards. Both were misread at the time -- the first as
      # a problem with the document type, the second as "a second attribute
      # fails the whole data source". Neither was right; the missing column
      # was named in the message throughout.
      #
      # Nothing in the retrieval path reads either column. field_mapping has
      # exactly four slots and names neither, which is why a column the
      # service writes from a sidecar cannot be declared there.
      #
      # These are not in the CREATE TABLE above on purpose: a fresh cluster
      # reaches the same shape by running the CREATE and then these ALTERs,
      # and keeping the ALTERs unconditional means one code path for new and
      # existing clusters rather than two that can drift.
      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "ALTER TABLE bedrock_integration.bedrock_kb ADD COLUMN IF NOT EXISTS document_name TEXT;"

      # filename, from schema_version 4. Reopens the search_results[].filename
      # question properly: with the column present the ingest succeeds, so
      # verify_ingestion.sh section 2c can say whether the value also reaches
      # the metadata JSONB column -- which is the column LiteLLM reads. If it
      # does not, no sidecar can fix the placeholder and
      # location.s3Location.uri from a direct Retrieve is the citation
      # identity.
      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "ALTER TABLE bedrock_integration.bedrock_kb ADD COLUMN IF NOT EXISTS filename TEXT;"

      # Re-assert the column type. pgvector has no cast between different
      # vector dimensions, so when the existing column already matches this
      # is a no-op, and when it does not the statement raises instead of
      # silently leaving the old dimension in place. An un-migrated
      # vector_dimension change therefore fails here rather than surfacing
      # later as a dimension-mismatch on every ingest.
      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "ALTER TABLE bedrock_integration.bedrock_kb ALTER COLUMN vector TYPE vector(${local.vector_dimension});"

      # Create HNSW Vector Index & GIN Index for fast filtering
      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE INDEX IF NOT EXISTS bedrock_kb_vector_hnsw_idx ON bedrock_integration.bedrock_kb USING hnsw (vector vector_cosine_ops) WITH (m = 16, ef_construction = 64);"

      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE INDEX IF NOT EXISTS bedrock_kb_metadata_idx ON bedrock_integration.bedrock_kb USING gin (metadata);"

      # Full-text index on the text field. Required by Bedrock's RDS storage
      # backend: CreateKnowledgeBase validates the table shape and rejects it
      # with "chunk column must be indexed" without this. It is what the
      # knowledge base uses for keyword (lexical) search alongside the HNSW
      # vector index.
      #
      # to_tsvector(regconfig, text) is IMMUTABLE when the first argument is a
      # constant, which is what makes it indexable — the one-argument
      # to_tsvector(text) is STABLE and cannot be indexed.
      #
      # 'simple' deliberately: it performs no stemming and no stop-word
      # removal, so identifiers, model names and code fragments survive
      # intact. The config is part of the index expression, so switching to
      # 'english' later requires dropping and recreating this index (and
      # bumping schema_version) — IF NOT EXISTS keys on the index name, so a
      # changed expression under the same name would be silently ignored.
      aws rds-data execute-statement \
        --region "${var.aws_region}" \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE INDEX IF NOT EXISTS bedrock_kb_chunk_tsv_idx ON bedrock_integration.bedrock_kb USING gin (to_tsvector('simple', chunk));"
    EOF
  }

  depends_on = [
    aws_rds_cluster_instance.rag_instance,
    terraform_data.validate_vector_dimension,
  ]
}


# --- BEDROCK KNOWLEDGE BASE ---

resource "aws_bedrockagent_knowledge_base" "rag_kb" {
  name     = "${var.project}-${var.environment}-rag-kb"
  role_arn = aws_iam_role.bedrock_execution.arn

  knowledge_base_configuration {
    type = "VECTOR"
    vector_knowledge_base_configuration {
      embedding_model_arn = "arn:aws:bedrock:${var.aws_region}::foundation-model/${var.embedding_model_id}"
    }
  }

  storage_configuration {
    type = "RDS"
    rds_configuration {
      resource_arn           = aws_rds_cluster.rag_db.arn
      credentials_secret_arn = aws_rds_cluster.rag_db.master_user_secret[0].secret_arn
      database_name          = var.database_name
      table_name             = "bedrock_integration.bedrock_kb"

      # Bedrock's RDS storage backend expects the column mapping in a
      # dedicated field_mapping block. primary_key_field is required and
      # must match the table's primary key (id UUID in the schema step).
      #
      # This block is not the complete set of columns Bedrock touches: it
      # writes document_name as well, which is why that column exists in the
      # schema step even though it cannot be named here. field_mapping has
      # exactly four slots in the provider schema, so a column the service
      # writes of its own accord has to be declared in the table instead.
      field_mapping {
        primary_key_field = "id"
        vector_field      = "vector"
        text_field        = "chunk"
        metadata_field    = "metadata"
      }
    }
  }

  # The execution role and its policy must exist before creation, or Bedrock
  # assumes the role and fails with an authorisation error. This dependency is
  # what makes the rds:DescribeDBClusters / DescribeDBInstances grants take
  # effect before CreateKnowledgeBase validates the storage configuration.
  #
  # init_db_schema is also a dependency because Bedrock validates the table
  # shape itself: the vector column, the primary key, the metadata column and
  # the tsvector index over the text field must all exist first.
  depends_on = [
    null_resource.init_db_schema,
    aws_iam_role_policy.bedrock_execution_policy,
  ]

  tags = var.tags
}

# --- BEDROCK DATA SOURCE ---
#
# Created only when create_data_source is true. count cannot be driven by
# data_source_bucket_arn: when the bucket is created by a sibling module in
# the same apply, that ARN is unknown until apply and OpenTofu rejects an
# unknown count value. create_data_source is a plan-time boolean, so the
# count is decidable. The ARN itself remains a computed resource attribute
# used only inside the resource body, which is fine.
#
# Creating a data source does not ingest anything: a StartIngestionJob call
# against this data source is required afterwards. That call is deliberately
# not made here — it would make the ingestion schedule a Terraform concern,
# and documents arrive on their own timetable. Trigger it from the upload side
# (for example an S3 event notification) or manually via the CLI.
#
# Note: this resource does not accept `tags` in the pinned AWS provider
# version. Tagging it would require a provider upgrade, and the
# default_tags block in the root provider config (if present) already
# applies to it.
resource "aws_bedrockagent_data_source" "documents" {
  count = var.create_data_source ? 1 : 0

  knowledge_base_id = aws_bedrockagent_knowledge_base.rag_kb.id
  name              = "${var.project}-${var.environment}-documents"

  data_source_configuration {
    type = "S3"
    s3_configuration {
      bucket_arn = var.data_source_bucket_arn

      # Bounds what gets embedded. inclusion_prefixes is an ALLOW-list with no
      # deny form, so the only way to exclude anything in this bucket from the
      # vector store is to narrow the synced scope to the corpus prefix.
      #
      # The case this exists for is an evaluation dataset stored alongside the
      # corpus: if it falls inside this scope its reference answers are
      # embedded, become retrievable, and the evaluation starts scoring the
      # pipeline against its own corpus -- plausible-looking numbers measuring
      # nothing. modules/rag-pipeline fails the plan for that combination when
      # the dataset is in this bucket; this setting is what makes the safe
      # layout (corpus under documents/, dataset elsewhere) possible.
      #
      # Keep this in step with the EventBridge trigger prefix: both derive
      # from the root's ingestion_prefix so they cannot drift. A mismatch is
      # silent in either direction.
      #
      # Null omits the argument: whole-bucket scope, the previous behaviour.
      inclusion_prefixes = (
        length(var.data_source_inclusion_prefixes) > 0
        ? var.data_source_inclusion_prefixes
        : null
      )
    }
  }

  # Same race as the knowledge base itself: Bedrock assumes the execution role
  # during creation, so the S3 grant must already be in place. The config
  # validator runs first so a mismatched create_data_source / ARN pairing
  # fails with a clear message rather than a confusing ARM error.
  depends_on = [
    null_resource.init_db_schema,
    aws_iam_role_policy.bedrock_execution_policy,
    terraform_data.validate_data_source_config,
  ]
}
