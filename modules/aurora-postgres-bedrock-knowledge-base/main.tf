# --- IAM ROLES & POLICIES FOR BEDROCK ---

# 1. Execution Role for Bedrock Knowledge Base (Model Access)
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

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "AllowModelInvocation"
        Effect   = "Allow"
        Action   = "bedrock:InvokeModel"
        Resource = "arn:aws:bedrock:${var.aws_region}::foundation-model/${var.embedding_model_id}"
      }
    ]
  })
}

# 2. RDS Connection Role for Bedrock (Data API & Secrets Access)
resource "aws_iam_role" "bedrock_rds_connection" {
  name = "${var.project}-${var.environment}-bedrock-rds-connection-role"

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

resource "aws_iam_role_policy" "bedrock_rds_connection_policy" {
  name = "${var.project}-${var.environment}-bedrock-rds-connection-policy"
  role = aws_iam_role.bedrock_rds_connection.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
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
      }
    ]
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
    cluster_arn   = aws_rds_cluster.rag_db.arn
    database_name = var.database_name
  }

  provisioner "local-exec" {
    # set -e is required: without it the shell returns the exit status of the
    # last statement only, so a failed CREATE EXTENSION or CREATE TABLE is
    # silently ignored as long as the final CREATE INDEX succeeds.
    #
    # Requires the AWS CLI on the machine running Terraform, with permission
    # to call rds-data:ExecuteStatement against this cluster.
    command = <<EOF
      set -e

      # Enable vector extension
      aws rds-data execute-statement \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE EXTENSION IF NOT EXISTS vector;"

      # Create dedicated schema & table
      aws rds-data execute-statement \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE SCHEMA IF NOT EXISTS bedrock_integration;"

      aws rds-data execute-statement \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE TABLE IF NOT EXISTS bedrock_integration.bedrock_kb (id UUID PRIMARY KEY, chunk TEXT NOT NULL, vector VECTOR(1024) NOT NULL, metadata JSONB);"

      # Create HNSW Vector Index & GIN Index for fast filtering
      aws rds-data execute-statement \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE INDEX IF NOT EXISTS bedrock_kb_vector_hnsw_idx ON bedrock_integration.bedrock_kb USING hnsw (vector vector_cosine_ops) WITH (m = 16, ef_construction = 64);"

      aws rds-data execute-statement \
        --resource-arn "${aws_rds_cluster.rag_db.arn}" \
        --secret-arn "${aws_rds_cluster.rag_db.master_user_secret[0].secret_arn}" \
        --database "${var.database_name}" \
        --sql "CREATE INDEX IF NOT EXISTS bedrock_kb_metadata_idx ON bedrock_integration.bedrock_kb USING gin (metadata);"
    EOF
  }

  depends_on = [
    aws_rds_cluster_instance.rag_instance
  ]

  triggers_replace = []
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
      primary_role_arn       = aws_iam_role.bedrock_rds_connection.arn
      database_name          = var.database_name
      table_name             = "bedrock_integration.bedrock_kb"
      vector_field           = "vector"
      text_field             = "chunk"
      metadata_field         = "metadata"
    }
  }

  # The IAM policies must exist before creation, or Bedrock assumes the roles
  # and fails with an authorisation error. They are on an independent branch
  # of the graph — both reference the cluster for the secret ARN but nothing
  # orders them ahead of this resource — so they are listed explicitly.
  depends_on = [
    null_resource.init_db_schema,
    aws_iam_role_policy.bedrock_execution_policy,
    aws_iam_role_policy.bedrock_rds_connection_policy,
  ]

  tags = var.tags
}
