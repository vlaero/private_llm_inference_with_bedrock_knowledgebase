# sg_operator.tf - Operator egress security group for a CloudShell VPC session
#
# A CloudShell VPC environment needs a security group for its ENI. That group
# needs outbound reach to the CloudShell service (via NAT from the private app
# subnets) and, when used to check the LiteLLM proxy, it needs to be a source
# for the proxy's internal ALB.
#
# This group carries NO ingress. It is a source, not a destination: the only
# thing that ever attaches it is the operator's CloudShell session, and the
# proxy's ALB SG accepts it via litellm_alb_ingress_security_group_ids.
# Anything that can attach this group therefore has outbound access and can
# reach the ALB; nothing can reach back in.
#
# The two-step attach is unavoidable and is why this file exists separately
# from the ALB module:
#
#   1. Apply once. This file creates the group; its id is the
#      operator_security_group_id output.
#
#   2. Attach that id to a CloudShell VPC environment in a private app
#      subnet, then add it to litellm_alb_ingress_security_group_ids in
#      terraform.tfvars and apply again to create the ALB ingress rule.
#      tfvars values are literals -- they cannot reference a resource -- so
#      the second apply cannot be avoided by inlining here.
#
# See terraform.tfvars.example for the command sequence.

resource "aws_security_group" "operator" {
  name        = "${var.project}-${var.environment}-operator-sg"
  description = "Operator CloudShell VPC sessions. Egress only; no ingress."
  vpc_id      = module.vpc.vpc_id

  # all-all: the CloudShell service is reached via NAT from the private app
  # subnets, so the ENI needs unrestricted egress. Enumerating the specific
  # destinations is not worth it -- this group only attaches to operator
  # sessions and grants nothing inbound.
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, {
    Name    = "${var.project}-${var.environment}-operator-sg"
    Purpose = "Operator CloudShell VPC session egress"
  })

  lifecycle {
    create_before_destroy = true
  }
}

output "operator_security_group_id" {
  description = "Security group for operator CloudShell VPC sessions. Attach it to a CloudShell environment, then grant it ALB ingress by adding its id to litellm_alb_ingress_security_group_ids and re-applying."
  value       = aws_security_group.operator.id
}
