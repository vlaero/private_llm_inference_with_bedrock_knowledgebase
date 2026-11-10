# platform/vpc-endpoints-sg/main.tf
#
# Platform-owned security group for the VPC interface endpoints.
#
# It lives outside any workload stack so that every private workload in the
# VPC can register its own security group as an allowed source. Adding a new
# workload is one entry in source_security_group_ids at the call site, not a
# change here and not a change to the workload's own security groups.

module "sg_vpc_endpoints" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.0"

  name        = "${var.project}-${var.environment}-vpce-sg"
  description = "Security group for VPC Endpoints"
  vpc_id      = var.vpc_id

  # One HTTPS ingress rule per registered workload security group.
  ingress_with_source_security_group_id = [
    for idx, sg_id in var.source_security_group_ids : {
      from_port                = var.endpoint_port
      to_port                  = var.endpoint_port
      protocol                 = "tcp"
      description              = "HTTPS from workload SG ${idx}"
      source_security_group_id = sg_id
    }
  ]

  # Endpoints do not initiate outbound connections, but the upstream module
  # requires a valid egress rule set.
  egress_rules = ["all-all"]

  tags = var.tags
}

locals {
  # Duplicate source SG ids would create identical ingress rules, which AWS
  # rejects at apply time. Fail early with a readable message instead.
  duplicate_source_sgs = [
    for sg_id, instances in { for id in var.source_security_group_ids : id => id... } :
    sg_id
    if length(instances) > 1
  ]
}

resource "terraform_data" "validate_vpc_endpoints_sg" {
  input = var.source_security_group_ids

  lifecycle {
    precondition {
      condition     = length(local.duplicate_source_sgs) == 0
      error_message = "source_security_group_ids contains duplicates: ${join(", ", local.duplicate_source_sgs)}. Each workload security group should be listed once."
    }

    precondition {
      condition     = var.endpoint_port > 0 && var.endpoint_port <= 65535
      error_message = "endpoint_port must be a valid TCP port (1-65535)."
    }
  }
}
