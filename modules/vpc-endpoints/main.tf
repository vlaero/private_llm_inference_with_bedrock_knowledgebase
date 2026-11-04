# vpc-endpoints/main.tf

############################################
# Endpoint Definitions (Data-Driven)
############################################
locals {
  endpoint_definitions = {
    # Gateway endpoint
    s3 = {
      enabled = var.enable_s3_endpoint
      config = {
        service         = "s3"
        service_type    = "Gateway"
        route_table_ids = var.private_route_table_ids
      }
    }

    # ECR
    ecr_api = {
      enabled = var.enable_ecr_endpoint
      config = {
        service             = "ecr.api"
        private_dns_enabled = true
      }
    }

    ecr_dkr = {
      enabled = var.enable_ecr_endpoint
      config = {
        service             = "ecr.dkr"
        private_dns_enabled = true
      }
    }

    # SSM
    ssm = {
      enabled = var.enable_ssm_endpoint
      config = {
        service             = "ssm"
        private_dns_enabled = true
      }
    }

    ssmmessages = {
      enabled = var.enable_ssm_endpoint
      config = {
        service             = "ssmmessages"
        private_dns_enabled = true
      }
    }

    # Logs
    logs = {
      enabled = var.enable_logs_endpoint
      config = {
        service             = "logs"
        private_dns_enabled = true
      }
    }

    # ECS
    ecs = {
      enabled = var.enable_ecs_endpoint
      config = {
        service             = "ecs"
        private_dns_enabled = true
      }
    }

    ecs_agent = {
      enabled = var.enable_ecs_endpoint
      config = {
        service             = "ecs-agent"
        private_dns_enabled = true
      }
    }

    # EC2
    ec2 = {
      enabled = var.enable_ec2_endpoint
      config = {
        service             = "ec2"
        private_dns_enabled = true
      }
    }

    ec2messages = {
      enabled = var.enable_ec2_endpoint
      config = {
        service             = "ec2messages"
        private_dns_enabled = true
      }
    }

    # KMS
    kms = {
      enabled = var.enable_kms_endpoint
      config = {
        service             = "kms"
        private_dns_enabled = true
      }
    }

    # Secrets Manager
    secretsmanager = {
      enabled = var.enable_secretsmanager_endpoint
      config = {
        service             = "secretsmanager"
        private_dns_enabled = true
      }
    }
  }

  ############################################
  # Build final endpoints map
  ############################################
  endpoints = {
    for name, ep in local.endpoint_definitions :
    name => merge(
      ep.config,
      {
        tags = merge(
          var.tags,
          {
            Name = "${var.project}-${var.environment}-${replace(name, "_", "-")}"
          }
        )
      }
    )
    if ep.enabled
  }

  ############################################
  # Validation Logic
  ############################################

  gateway_endpoints = {
    for name, ep in local.endpoint_definitions :
    name => ep
    if ep.enabled && try(ep.config.service_type, "") == "Gateway"
  }

  interface_endpoints = {
    for name, ep in local.endpoint_definitions :
    name => ep
    if ep.enabled && try(ep.config.service_type, "Interface") == "Interface"
  }

  gateway_missing_route_tables = [
    for name, ep in local.gateway_endpoints :
    name
    if !can(ep.config.route_table_ids) || length(ep.config.route_table_ids) == 0
  ]

  interface_with_route_tables = [
    for name, ep in local.interface_endpoints :
    name
    if can(ep.config.route_table_ids)
  ]

  invalid_service_types = [
    for name, ep in local.endpoint_definitions :
    name
    if ep.enabled && !contains(
      ["Gateway", "Interface"],
      try(ep.config.service_type, "Interface")
    )
  ]

  dns_on_gateway = [
    for name, ep in local.gateway_endpoints :
    name
    if try(ep.config.private_dns_enabled, false)
  ]
}

############################################
# Validation Resource (Terraform ≥1.4+)
############################################
resource "terraform_data" "validate_vpc_endpoints" {
  input = local.endpoints

  lifecycle {
    precondition {
      condition     = length(local.gateway_missing_route_tables) == 0
      error_message = "Gateway endpoints missing route_table_ids: ${join(", ", local.gateway_missing_route_tables)}"
    }

    precondition {
      condition     = length(local.interface_with_route_tables) == 0
      error_message = "Interface endpoints must not define route_table_ids: ${join(", ", local.interface_with_route_tables)}"
    }

    precondition {
      condition     = length(local.invalid_service_types) == 0
      error_message = "Invalid service_type (must be Gateway or Interface): ${join(", ", local.invalid_service_types)}"
    }

    precondition {
      condition     = length(local.dns_on_gateway) == 0
      error_message = "private_dns_enabled is not valid for Gateway endpoints: ${join(", ", local.dns_on_gateway)}"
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
