# workloads/litellm-gateway/alb.tf
#
# Security groups, internal ALB, target group and listeners for the LiteLLM
# proxy.
#
# WHY TWO SECURITY GROUPS, NOT ONE.
#
# The ALB's job is "accept from the operator, forward to the task". The task's
# job is "accept from the ALB, call the app tier and the AWS service
# endpoints". Merging them means the task inherits whatever inbound range the
# operator configured -- which in a development environment may be a wide
# CIDR. Keeping them apart means the ALB can be widened without widening the
# container that runs arbitrary model traffic.
#
# WHY THE TASK SG HAS EGRESS-ALL.
#
# The task reaches seven interface endpoints (ecr_api, ecr_dkr, logs, secretsmanager,
# bedrock-runtime, bedrock-agent-runtime, kinesis-firehose), S3 via the
# gateway endpoint, and the app tier on its inference port. Enumerating those
# as egress rules would duplicate what the endpoint SG already enforces on the
# destination side and would require editing this file every time an endpoint
# is added. Egress-all on the task is the pattern already used by the Aurora
# SG in modules/aurora-postgres-bedrock-knowledge-base/main.tf.
#
# The ALB's egress IS scoped, because an ALB that can reach the internet is
# an ALB that can be driven as an egress proxy if it is ever compromised. Its
# only legitimate destination is the task on the container port.

# ---------------------------------------------------------------------------
# Security groups
# ---------------------------------------------------------------------------

# Task security group. Ingress is empty here on purpose -- the only source it
# should ever accept from is the ALB, added as a separate rule below so the
# pairing is visible in one place.
resource "aws_security_group" "proxy" {
  # name_prefix rather than name, because this resource carries
  # create_before_destroy. A replacement with a fixed name fails with
  # InvalidGroup.Duplicate: the new group has to exist before the old one is
  # destroyed, and AWS rejects two groups with the same name. Dropping the
  # lifecycle rule instead is not an option -- the task references this group
  # by id, so destroy-then-create leaves running tasks with no group at all.
  # The provider's random suffix is the price of a replacement that does not
  # need a window with nothing attached.
  name_prefix = "${local.name_prefix}-proxy-sg-"
  description = "LiteLLM proxy tasks. Ingress from the internal ALB only; egress unrestricted."
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, { Component = "litellm-gateway" })

  lifecycle {
    create_before_destroy = true
  }
}

# ALB security group. No inline rules: every rule is a separate resource so
# that adding or removing an operator source produces a readable diff rather
# than a rewritten block.
resource "aws_security_group" "lb" {
  # Same reasoning as aws_security_group.proxy above: create_before_destroy
  # plus a fixed name cannot replace. The ALB references this group by id, so
  # it must never be the case that the group is gone while the ALB exists.
  name_prefix = "${local.name_prefix}-alb-sg-"
  description = "Internal ALB fronting the LiteLLM proxy"
  vpc_id      = var.vpc_id

  tags = merge(var.tags, { Component = "litellm-gateway" })

  lifecycle {
    create_before_destroy = true
  }
}

# Tasks accept traffic from the ALB on the container port, and from nothing
# else.
resource "aws_security_group_rule" "proxy_ingress_from_lb" {
  type                     = "ingress"
  from_port                = var.container_port
  to_port                  = var.container_port
  protocol                 = "tcp"
  security_group_id        = aws_security_group.proxy.id
  source_security_group_id = aws_security_group.lb.id
  description              = "ALB to LiteLLM proxy"
}

# --- ALB ingress -----------------------------------------------------------
# Two forms, merged: CIDRs for "anyone in the VPC / VPN range" and SG
# references for "this bastion / this service". Empty values produce no rules,
# so the default configuration leaves the ALB unreachable rather than
# accidentally public.

resource "aws_security_group_rule" "lb_ingress_http_cidr" {
  for_each = toset(var.alb_ingress_cidr_blocks)

  type              = "ingress"
  from_port         = 80
  to_port           = 80
  protocol          = "tcp"
  security_group_id = aws_security_group.lb.id
  cidr_blocks       = [each.value]
  description       = "HTTP from ${each.value}"
}

resource "aws_security_group_rule" "lb_ingress_http_sg" {
  for_each = toset(var.alb_ingress_security_group_ids)

  type                     = "ingress"
  from_port                = 80
  to_port                  = 80
  protocol                 = "tcp"
  security_group_id        = aws_security_group.lb.id
  source_security_group_id = each.value
  description              = "HTTP from operator SG ${each.value}"
}

# HTTPS rules only when a certificate is configured. Without one there is no
# HTTPS listener on port 443 and an ingress rule for it would be dead config.
resource "aws_security_group_rule" "lb_ingress_https_cidr" {
  for_each = var.certificate_arn == null ? toset([]) : toset(var.alb_ingress_cidr_blocks)

  type              = "ingress"
  from_port         = 443
  to_port           = 443
  protocol          = "tcp"
  security_group_id = aws_security_group.lb.id
  cidr_blocks       = [each.value]
  description       = "HTTPS from ${each.value}"
}

resource "aws_security_group_rule" "lb_ingress_https_sg" {
  for_each = var.certificate_arn == null ? toset([]) : toset(var.alb_ingress_security_group_ids)

  type                     = "ingress"
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  security_group_id        = aws_security_group.lb.id
  source_security_group_id = each.value
  description              = "HTTPS from operator SG ${each.value}"
}

# --- ALB egress ------------------------------------------------------------
# Scoped to the task on the container port. No internet egress: an ALB with
# unrestricted egress can be driven as an egress proxy if it is compromised,
# and this one has exactly one legitimate destination.
resource "aws_security_group_rule" "lb_egress_to_proxy" {
  type                     = "egress"
  from_port                = var.container_port
  to_port                  = var.container_port
  protocol                 = "tcp"
  security_group_id        = aws_security_group.lb.id
  source_security_group_id = aws_security_group.proxy.id
  description              = "ALB to LiteLLM proxy"
}

# --- Proxy -> app tier -----------------------------------------------------
# The rule that makes the proxy a caller of the inference server. It is
# created HERE rather than in modules/workloads/ec2-spot-llm-stack/
# security-groups because that module has no knowledge of the proxy and
# adding a variable there for a workload it does not own would put the
# coupling in the wrong place.
#
# Emitted only when both inputs are set; the precondition on
# validate_gateway_iam rejects the half-configured case at plan time.
# for_each, not count. var.upstream_security_group_id comes from the
# app-tier security-group module, so on a first apply its id is "(known
# after apply)" and a count expression that tests it cannot be resolved at
# plan time -- OpenTofu rejects the whole plan with "Invalid count argument".
#
# Keying on var.upstream_port works because that value derives from
# var.llm_framework (see modules/workloads/ec2-spot-llm-stack/
# security-groups), which is a plan-time-known input. The precondition on
# validate_gateway_iam already rejects the half-configured case where the
# port is set and the group is null, so port alone is a safe discriminator.
resource "aws_security_group_rule" "proxy_to_upstream" {
  for_each = var.upstream_port == null ? toset([]) : toset(["upstream"])

  type                     = "ingress"
  from_port                = var.upstream_port
  to_port                  = var.upstream_port
  protocol                 = "tcp"
  security_group_id        = var.upstream_security_group_id
  source_security_group_id = aws_security_group.proxy.id
  description              = "LiteLLM proxy to app-tier inference port"
}

# ---------------------------------------------------------------------------
# Load balancer
# ---------------------------------------------------------------------------

resource "aws_lb" "this" {
  name               = "${local.name_prefix}-alb"
  internal           = true
  load_balancer_type = "application"
  security_groups    = [aws_security_group.lb.id]
  subnets            = var.private_subnet_ids

  # Rejects a request whose header contains a character the HTTP spec
  # forbids, before it reaches the task. Standard for an ALB in front of an
  # HTTP application and cheap: the request is malformed regardless of what
  # the backend would have done with it.
  drop_invalid_header_fields = true

  # The module default is 60 s, which is NOT long enough here, and the root
  # raises it to 300.
  #
  # This is an INACTIVITY timer, not a request timeout. A non-streamed
  # completion sends nothing back while vLLM is generating, so the clock runs
  # from request arrival to the single response byte. A 14B model writing a
  # long chain of thought exceeds 60 s regularly, and the ALB then severs the
  # connection and reports it as a 504, with the proxy logs showing a request
  # that never finished.
  #
  # 300 s covers a slow reasoning response while still resetting a genuinely
  # stalled connection well inside the ALB maximum -- which is 4000 seconds,
  # about 66 minutes, not four minutes. An earlier revision of this comment
  # said four, and opened by calling 60 s "long enough for a slow model
  # response"; both were wrong in the same direction, making the default look
  # generous and the override look dangerous when the reverse is true.
  #
  # Setting this very high has a cost: a connection to a wedged vLLM holds an
  # ALB slot for the whole window rather than being reclaimed. Clients that
  # can stream should prefer "stream": true, which keeps bytes flowing and
  # makes this setting nearly irrelevant.
  idle_timeout = var.alb_idle_timeout

  # Off by default. Turning it on makes `tofu destroy` fail with an API error
  # instead of removing the ALB, which is the correct guard in production and
  # a nuisance during development.
  enable_deletion_protection = var.alb_deletion_protection

  tags = merge(var.tags, { Component = "litellm-gateway" })
}

resource "aws_lb_target_group" "this" {
  name        = "${local.name_prefix}-tg"
  port        = var.container_port
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  # 30 s rather than the default 300: a rolling deployment holds the old task
  # for this long after it stops receiving new connections, and five minutes
  # per task makes every image change feel like an outage. An in-flight
  # request at drain time is one the client can retry.
  deregistration_delay = 30

  health_check {
    enabled = true
    # traffic-port rather than a literal: the target group is the only thing
    # that knows the container port, and hard-coding it here would silently
    # drift from var.container_port.
    port                = "traffic-port"
    protocol            = "HTTP"
    path                = var.health_check_path
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = merge(var.tags, { Component = "litellm-gateway" })

  # No create_before_destroy here, unlike the security groups above.
  #
  # aws_lb_target_group requires a name that is unique within the account and
  # region, and its name_prefix alternative is capped at 6 characters, too
  # short to carry <project>-<environment>. With a fixed name,
  # create_before_destroy would try to create the replacement while the
  # original still holds the name and fail with DuplicateTargetGroupName.
  #
  # The replacement therefore destroys first, which is safe: the listener
  # depends on this target group by ARN, so Terraform removes the listener
  # before the target group and re-creates it afterwards, and the target
  # group is only replaced when container_port, protocol or vpc_id changes --
  # all of which take the service down regardless.
  lifecycle {
    create_before_destroy = false
  }
}

# HTTP listener. Forwards when no certificate is configured; redirects to
# HTTPS when one is, so plaintext never reaches the task in a TLS deployment.
# `target_group_arn` is null in the redirect case, which is what the provider
# expects for a non-forward action.
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = var.certificate_arn == null ? "forward" : "redirect"

    target_group_arn = var.certificate_arn == null ? aws_lb_target_group.this.arn : null

    dynamic "redirect" {
      for_each = var.certificate_arn == null ? [] : [1]
      content {
        port        = "443"
        protocol    = "HTTPS"
        status_code = "HTTP_301"
      }
    }
  }

  tags = merge(var.tags, { Component = "litellm-gateway" })
}

# HTTPS listener. Only created when a certificate is supplied: the ALB cannot
# terminate TLS without one, and a self-signed fallback would be worse than
# plaintext because it trains operators to ignore certificate warnings.
resource "aws_lb_listener" "https" {
  count = var.certificate_arn == null ? 0 : 1

  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }

  tags = merge(var.tags, { Component = "litellm-gateway" })
}
