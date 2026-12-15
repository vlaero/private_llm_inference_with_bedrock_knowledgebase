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
# REPLACING THIS GROUP TAKES THREE APPLIES, AND SKIPPING THE FIRST ONE FAILS.
#
# The resource below carries create_before_destroy and a name_prefix, so
# anything that forces replacement -- a description edit, a VPC move -- makes
# Terraform create the new group, rewire what it can, then delete the old one.
# What it cannot rewire is the ALB ingress rule: source_security_group_id comes
# from litellm_alb_ingress_security_group_ids, a tfvars literal, so Terraform
# holds the old id as an opaque string with no graph edge back to this
# resource. The old group is therefore deleted while the ingress rule
# (aws_security_group_rule.lb_ingress_http_sg) still names it, and AWS refuses:
#
#   DependencyViolation: resource sg-... has a dependent object
#
# That is deterministic, not a race, and the order has to be forced:
#
#   1. Comment out litellm_alb_ingress_security_group_ids and apply. This
#      deletes the ingress rule and nothing else -- this resource is unchanged
#      in that plan.
#   2. Apply again, reference still commented out. Now the group is replaced
#      and the old one deletes cleanly.
#   3. Put the NEW id from operator_security_group_id into the tfvars line and
#      apply, then re-attach it to a rebuilt CloudShell VPC environment.
#
# Step 3 is not optional. Leaving the stale id produces a plan that tries to
# create a rule naming a deleted group, which fails on the NEXT apply rather
# than this one -- the same failure, deferred.
#
# See terraform.tfvars.example for the command sequence.

resource "aws_security_group" "operator" {
  # name_prefix rather than name, because this resource carries
  # create_before_destroy below.
  #
  # That combination is the whole point of the lifecycle rule: a replacement
  # creates the new group before destroying the old one, and AWS rejects two
  # groups with the same name. A fixed `name` therefore made every replacement
  # fail with InvalidGroup.Duplicate -- the rule only ever took effect on the
  # destroy half.
  #
  # The same trap is documented on the proxy's security group in
  # modules/workloads/litellm-gateway/alb.tf, which uses name_prefix for
  # exactly this reason. This file had the lifecycle rule without the prefix.
  #
  # Consequence for an operator: the group id changes when the resource is
  # replaced, so a CloudShell VPC environment already attached to the old group
  # needs re-attaching to the new one. The two-step attach in the file header
  # is manual anyway, so nothing is lost -- but it is worth knowing before the
  # apply rather than after.
  #
  # The Name tag below keeps the readable, stable value; only the resource name
  # gets the provider's random suffix.
  name_prefix = "${var.project}-${var.environment}-operator-sg-"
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
