# security-groups/main.tf

locals {
  # Map the framework selected at the root level to the port that the
  # inference server listens on inside the app-tier instances.
  # Ollama -> 11434, vLLM -> 8000. The Inferentia2/Neuron path is still
  # vLLM and therefore also serves on 8000.
  llm_framework_ports = {
    ollama = 11434
    vllm   = 8000
  }
  llm_port = lookup(local.llm_framework_ports, lower(var.llm_framework), 8000)
}

# 1. Public ALB Security Group
module "sg_alb" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.0"

  name        = "${var.project}-${var.environment}-alb-sg"
  description = "Security group for public ALB"
  vpc_id      = var.vpc_id

  # The ALB only listens on the inference port required by llm_framework.
  # The ALB listener and target group health check must bind to the same
  # port (health check port = "traffic-port").
  ingress_with_cidr_blocks = [
    {
      from_port   = local.llm_port
      to_port     = local.llm_port
      protocol    = "tcp"
      description = "Public ingress to ALB (${var.llm_framework})"
      cidr_blocks = "0.0.0.0/0"
    }
  ]

  egress_rules = ["all-all"]

  tags = var.tags
}

# 2. Application tier Security Group
module "sg_app" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.0"

  name        = "${var.project}-${var.environment}-app-sg"
  description = "Security group for application tier"
  vpc_id      = var.vpc_id

  ingress_with_source_security_group_id = [
    {
      from_port                = local.llm_port
      to_port                  = local.llm_port
      protocol                 = "tcp"
      description              = "ALB to app (${var.llm_framework})"
      source_security_group_id = module.sg_alb.security_group_id
    }
  ]

  egress_rules = ["all-all"]
  tags         = var.tags
}

# 3. Database Security Group
module "sg_db" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.0"

  name        = "${var.project}-${var.environment}-db-sg"
  description = "Security group for database tier"
  vpc_id      = var.vpc_id

  ingress_with_source_security_group_id = [
    {
      from_port                = 5432
      to_port                  = 5432
      protocol                 = "tcp"
      description              = "App to DB"
      source_security_group_id = module.sg_app.security_group_id
    }
  ]

  egress_rules = ["all-all"]
  tags         = var.tags
}

# 4. VPC endpoints Security Group
module "sg_vpc_endpoints" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.0"

  name        = "${var.project}-${var.environment}-vpce-sg"
  description = "Security group for VPC Endpoints"
  vpc_id      = var.vpc_id

  ingress_with_source_security_group_id = [
    {
      from_port                = 443
      to_port                  = 443
      protocol                 = "tcp"
      description              = "Allow HTTPS from App Tier"
      source_security_group_id = module.sg_app.security_group_id
    }
  ]

  # Endpoints typically don't need to initiate outbound connections,
  # but you can leave egress empty or add it if needed.
  egress_rules = ["all-all"]

  tags = var.tags
}
