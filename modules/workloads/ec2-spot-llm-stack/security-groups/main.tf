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

# 1. Inference-caller Security Group
#
# This group serves two independent roles, and only one of them has ever had
# anything to do with an ALB:
#
#   - It is a SOURCE trusted by sg_app on llm_port. Anything carrying this
#     group may reach the inference port on the app tier. That role is
#     unrelated to being public or to being an ALB: a public ALB, a Fargate
#     proxy, a bastion, a Lambda with an ENI, or a temporary test container
#     placed in the group all qualify.
#   - It accepts inbound traffic on llm_port from 0.0.0.0/0, which is the
#     rule a public ALB attached directly would rely on.
#
# The two roles are independent. The ingress rule below does NOT create the
# trust relationship — sg_app grants that by naming this group as a source
# in its own ingress rule, and it applies whatever the ingress rule here
# says. Conversely, attaching this group to a private workload (a Fargate
# proxy, for example) does NOT make that workload internet-facing, because
# its container listens on a different port than llm_port.
#
# Named sg_inference_caller rather than sg_alb so the name reflects the role
# that matters. A future split — one group for the ALB's own ingress, one
# for callers of the inference port — would let each be scoped on its own
# terms without every new workload widening a shared group.
module "sg_inference_caller" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.0"

  name        = "${var.project}-${var.environment}-inference-caller-sg"
  description = "Callers of the app-tier inference port"
  vpc_id      = var.vpc_id

  ingress_with_cidr_blocks = [
    {
      from_port   = local.llm_port
      to_port     = local.llm_port
      protocol    = "tcp"
      description = "Inference port ingress (${var.llm_framework})"
      cidr_blocks = "0.0.0.0/0"
    }
  ]

  egress_rules = ["all-all"]

  tags = var.tags
}

# 2. Application tier Security Group
#
# The VPC endpoint security group is no longer created here. It is
# platform-owned and lives in modules/platform/vpc-endpoints-sg, so that
# other workloads (for example a database) can register their own security
# groups as sources without depending on this stack.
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
      description              = "Inference-caller to app (${var.llm_framework})"
      source_security_group_id = module.sg_inference_caller.security_group_id
    }
  ]

  egress_rules = ["all-all"]
  tags         = var.tags
}
