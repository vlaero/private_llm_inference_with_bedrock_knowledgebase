# ===================== VPC =====================

locals {
  # Intelligent AZ selection
  azs       = var.use_az_count ? data.aws_availability_zones.available.names : var.azs
  final_azs = slice(local.azs, 0, min(var.az_count, length(local.azs)))

  # Validation for whether the DB subnet group can be created. AWS requires a
  # DB subnet group to span at least two AZs, so a single-AZ database tier is
  # rejected here rather than at apply.
  #
  # This guard previously never fired because database subnets were not used
  # by any consumer. The Aurora knowledge base module is now deployed into
  # module.vpc.database_subnets, so enable_database_subnets is true by default
  # and both conditions below are part of the normal path.
  invalid_db_config = (
    var.enable_database_subnets &&
    length(local.final_azs) < 2
  )

  # A database subnet group also needs at least two subnets. This is checked
  # against the CIDR list in the variables rather than against
  # module.vpc.database_subnets, because the latter only resolves after the
  # subnets are created and is unknown during planning.
  invalid_db_subnet_list = (
    var.enable_database_subnets &&
    length(var.private_db_subnets) < 2
  )
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "terraform_data" "validate_db_subnets" {
  lifecycle {
    precondition {
      condition     = !local.invalid_db_config
      error_message = "Database subnets require at least 2 AZs."
    }

    precondition {
      condition     = !local.invalid_db_subnet_list
      error_message = "enable_database_subnets = true requires at least 2 entries in private_db_subnets, because the RAG Aurora cluster is deployed into these subnets and aws_db_subnet_group requires two subnets in two AZs. Got ${length(var.private_db_subnets)}."
    }
  }
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.6.1"

  name = "${var.project}-${var.environment}-vpc"
  cidr = var.vpc_cidr

  azs = local.final_azs

  # Public subnets (for ALB / internet-facing resources)
  public_subnets = var.public_subnets

  # Private subnets for Application tier
  private_subnets = var.private_app_subnets

  # Conditionally include DB subnets
  database_subnets = var.enable_database_subnets ? var.private_db_subnets : []

  # Explicitly control DB subnet group creation
  create_database_subnet_group = var.enable_database_subnets

  # Internet Gateway
  create_igw = true

  # NAT Gateway configuration
  enable_nat_gateway     = var.enable_nat_gateway
  single_nat_gateway     = var.single_nat_gateway
  one_nat_gateway_per_az = var.one_nat_gateway_per_az

  # === EIP Reuse ===
  reuse_nat_ips       = var.reuse_nat_ips
  external_nat_ip_ids = var.external_nat_ip_ids

  # DNS
  enable_dns_hostnames = true
  enable_dns_support   = true

  # VPC Flow Logs
  enable_flow_log                   = true
  flow_log_destination_type         = "cloud-watch-logs"
  flow_log_log_format               = "$${version} $${vpc-id} $${subnet-id} $${instance-id} $${srcaddr} $${dstaddr} $${srcport} $${dstport} $${protocol} $${tcp-flags} $${type} $${pkt-srcaddr} $${pkt-dstaddr} $${action} $${log-status}"
  flow_log_destination_arn          = aws_cloudwatch_log_group.vpc_flow_logs.arn
  flow_log_cloudwatch_iam_role_arn  = aws_iam_role.vpc_flow_logs.arn
  flow_log_max_aggregation_interval = 60

  tags = var.tags
}

# Flow Logs resources
resource "aws_cloudwatch_log_group" "vpc_flow_logs" {
  name              = "/aws/vpc/${var.project}-${var.environment}-flow-logs"
  retention_in_days = var.vpc_flow_logs_retention_in_days

  tags = var.tags
}

resource "aws_iam_role" "vpc_flow_logs" {
  name = "${var.project}-${var.environment}-${var.aws_region}-vpc-flow-logs-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = {
        Service = "vpc-flow-logs.amazonaws.com"
      }
    }]
  })
}

resource "aws_iam_role_policy" "vpc_flow_logs" {
  role = aws_iam_role.vpc_flow_logs.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = [
        "logs:CreateLogStream",
        "logs:PutLogEvents"
      ]
      Effect   = "Allow"
      Resource = "${aws_cloudwatch_log_group.vpc_flow_logs.arn}:*"
    }]
  })
}
