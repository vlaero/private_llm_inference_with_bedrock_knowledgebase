# Get current AWS Account ID and Region
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# =============================================
# Local value to choose correct userdata file
# =============================================
locals {
  # The first entry of asg_instance_types determines the runtime flavour:
  # AWS Inferentia2 (inf2.*) instances need the Neuron variant of the vLLM
  # userdata. Guarded with length() so an empty list fails cleanly instead
  # of raising "Invalid index".
  is_neuron = (
    var.llm_framework == "vllm" &&
    length(var.asg_instance_types) > 0 &&
    startswith(var.asg_instance_types[0], "inf2.")
  )

  # var.llm_framework is validated to be "ollama" or "vllm", so the final
  # branch covers every vLLM case that is not Inferentia2.
  userdata_file = (
    var.llm_framework == "ollama" ? "userdata.sh" :
    local.is_neuron ? "userdata-vllm-neuron.sh" :
    "userdata-vllm.sh"
  )

  userdata_vars = {
    s3_bucket            = var.backup_bucket_name
    model_cache_bucket   = aws_s3_bucket.model_cache.id
    llm_model            = var.llm_model
    llm_framework        = var.llm_framework
    name_prefix          = "${var.project}-${var.environment}-"
    openclaw_temperature = var.openclaw_temperature
    openclaw_max_tokens  = var.openclaw_max_tokens
    dockerhub_ecr_url    = var.dockerhub_ecr_repository_url
    github_ecr_url       = var.github_ecr_repository_url
    ecr_public_ecr_url   = var.ecr_public_ecr_repository_url
    # variables for volume identification
    model_volume_size       = var.model_volume_size
    model_volume_iops       = var.model_volume_iops
    model_volume_throughput = var.model_volume_throughput
    # # vllm specific vars
    vllm_quantization   = var.vllm_quantization
    vllm_dtype          = var.vllm_dtype
    vllm_kv_cache_dtype = var.vllm_kv_cache_dtype
    vllm_enforce_eager  = var.vllm_enforce_eager
    # # neuron tensor parallel (used by userdata-vllm-neuron.sh)
    tensor_parallel_override = var.tensor_parallel_override
    # # private DNS record creation (used by workload userdata)
    fqdn            = var.fqdn
    route53_zone_id = var.route53_zone_id
  }

  # Render each userdata script once, here rather than in the aws_s3_object
  # resources, so the etag below can hash the SAME string that is uploaded.
  # The previous etag hashed only userdata_vars, which meant editing a script
  # produced no diff on aws_s3_object and the new script never reached S3 —
  # instances then bootstrapped from the stale object.
  userdata_rendered = {
    sh          = templatefile("${path.module}/userdata.sh", local.userdata_vars)
    vllm        = templatefile("${path.module}/userdata-vllm.sh", local.userdata_vars)
    vllm_neuron = templatefile("${path.module}/userdata-vllm-neuron.sh", local.userdata_vars)
  }
}

# =============================================
# S3 Bucket for UserData Scripts
# =============================================
resource "aws_s3_bucket" "userdata" {
  bucket = "${var.project}-${var.environment}-userdata-${var.aws_region}-${data.aws_caller_identity.current.account_id}"
  tags   = var.tags
}

resource "aws_s3_bucket_public_access_block" "userdata" {
  bucket                  = aws_s3_bucket.userdata.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "userdata" {
  bucket = aws_s3_bucket.userdata.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "userdata" {
  bucket = aws_s3_bucket.userdata.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

  # Suppress permanent diff caused by AWS provider
  lifecycle {
    ignore_changes = [rule]
  }
}

# =============================================
# S3 Bucket for Model Download Cache
# =============================================
resource "aws_s3_bucket" "model_cache" {
  bucket = "${var.project}-${var.environment}-model-cache-${var.aws_region}-${data.aws_caller_identity.current.account_id}"

  tags = merge(var.tags, {
    Purpose = "HuggingFace / vLLM Model Cache"
  })
}

resource "aws_s3_bucket_public_access_block" "model_cache" {
  bucket                  = aws_s3_bucket.model_cache.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "model_cache" {
  bucket = aws_s3_bucket.model_cache.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "model_cache" {
  bucket = aws_s3_bucket.model_cache.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

  # Suppress permanent diff caused by AWS provider
  lifecycle {
    ignore_changes = [rule]
  }
}

# =============================================
# Upload Templated UserData Scripts to S3
# =============================================
# etag is the MD5 of the uploaded body (single-part upload), so hashing the
# rendered string makes an edit to any script produce an in-place update.
resource "aws_s3_object" "userdata_sh" {
  bucket  = aws_s3_bucket.userdata.id
  key     = "userdata.sh"
  content = local.userdata_rendered.sh
  etag    = md5(local.userdata_rendered.sh)
}

resource "aws_s3_object" "userdata_vllm" {
  bucket  = aws_s3_bucket.userdata.id
  key     = "userdata-vllm.sh"
  content = local.userdata_rendered.vllm
  etag    = md5(local.userdata_rendered.vllm)
}

resource "aws_s3_object" "userdata_vllm_neuron" {
  bucket  = aws_s3_bucket.userdata.id
  key     = "userdata-vllm-neuron.sh"
  content = local.userdata_rendered.vllm_neuron
  etag    = md5(local.userdata_rendered.vllm_neuron)
}

# =============================================
# IAM Role for EC2 Spot Instances
# =============================================
resource "aws_iam_role" "spot" {
  name = "${var.project}-${var.environment}-${var.aws_region}-spot-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })

  tags = var.tags
}

# S3 Backup Policy
resource "aws_iam_role_policy" "s3_backup" {
  name = "${var.project}-${var.environment}-s3-backup"
  role = aws_iam_role.spot.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
      Resource = [
        "arn:aws:s3:::${var.backup_bucket_name}",
        "arn:aws:s3:::${var.backup_bucket_name}/*"
      ]
    }]
  })
}

# Model Cache Bucket Access Policy
resource "aws_iam_role_policy" "model_cache_access" {
  name = "${var.project}-${var.environment}-model-cache-access"
  role = aws_iam_role.spot.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "s3:ListBucket",
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject"
      ]
      Resource = [
        aws_s3_bucket.model_cache.arn,
        "${aws_s3_bucket.model_cache.arn}/*"
      ]
    }]
  })
}

resource "aws_iam_role_policy" "ebs_modify" {
  name = "${var.project}-${var.environment}-ebs-modify"
  role = aws_iam_role.spot.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DescribeForVolumeDiscovery"
        Effect = "Allow"
        Action = [
          "ec2:DescribeInstances",
          "ec2:DescribeVolumes"
        ]
        # The Describe actions do not support resource-level permissions, so
        # "*" is required here rather than over-broad.
        Resource = "*"
      },
      {
        # Separated from the Describe actions above because ModifyVolume DOES
        # support resource-level permissions. Previously all three actions
        # shared Resource = "*", which meant a compromised inference instance
        # could reduce the IOPS of any volume attached to any instance in the
        # account -- the one write action in this policy, scoped to nothing.
        #
        # Still account-wide for volumes, because the model volume's id is
        # assigned by the launch template at boot and is not known at plan
        # time. That is the narrowest scope expressible without tagging the
        # volume and adding an ec2:ResourceTag condition.
        Sid      = "ModifyVolumesOnly"
        Effect   = "Allow"
        Action   = ["ec2:ModifyVolume"]
        Resource = "arn:aws:ec2:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:volume/*"
      }
    ]
  })
}

# UserData S3 Read Policy
resource "aws_iam_role_policy" "userdata_s3_read" {
  name = "${var.project}-${var.environment}-userdata-s3-read"
  role = aws_iam_role.spot.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:GetObject"]
      Resource = ["${aws_s3_bucket.userdata.arn}/*"]
    }]
  })
}

# ECR Pull Through Policy
resource "aws_iam_role_policy" "asg_ecr_pull_through" {
  name = "asg-ecr-pull-through-policy"
  role = aws_iam_role.spot.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ECRAuthToken"
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Sid    = "ECRPullAndCachePermissions"
        Effect = "Allow"
        Action = [
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchImportUpstreamImage",
          "ecr:CreateRepository"
        ]
        Resource = "arn:aws:ecr:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:repository/*"
      }
    ]
  })
}

# Route53 A-record update policy.
#
# Gated on enable_route53_update_policy, which the caller must derive from a
# plan-time-known input (root passes `var.zone_name != null`). It deliberately
# does NOT test route53_zone_arn: that value comes from aws_route53_zone, so
# while the zone is being created or replaced it is "(known after apply)" and
# OpenTofu rejects the resource with "Invalid count argument".
#
# Not creating the policy when no zone is configured is the right behaviour —
# there is no zone to update.
#
# ChangeResourceRecordSets and GetHostedZone are scoped to the zone ARN.
# GetChange is granted on * because change IDs (/change/C...) are not
# hosted-zone ARNs; it's needed for any script that waits for INSYNC after
# writing a record.
resource "aws_iam_role_policy" "route53_update" {
  count = var.enable_route53_update_policy ? 1 : 0

  name = "${var.project}-${var.environment}-route53-update"
  role = aws_iam_role.spot.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ChangeRecordsInZone"
        Effect = "Allow"
        Action = [
          "route53:ChangeResourceRecordSets"
        ]
        Resource = var.route53_zone_arn
      },
      {
        Sid    = "ReadZone"
        Effect = "Allow"
        Action = [
          "route53:GetHostedZone"
        ]
        Resource = var.route53_zone_arn
      },
      {
        Sid    = "ReadChangeStatus"
        Effect = "Allow"
        Action = [
          "route53:GetChange"
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.spot.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "spot" {
  name = "${var.project}-${var.environment}-${var.aws_region}-spot-profile"
  role = aws_iam_role.spot.name
}

# =============================================
# Launch Template
# =============================================
resource "aws_launch_template" "spot" {
  name_prefix = "${var.project}-${var.environment}-"
  image_id    = data.aws_ami.amazon_linux_2023.id
  # Thi sis an optional parameter.  Removing it in order to increase security and recuce attack surface.  TCP port 22 ingress to the instance is not open in any case.
  #  key_name    = var.key_name

  iam_instance_profile { name = aws_iam_instance_profile.spot.name }

  network_interfaces {
    associate_public_ip_address = false
    security_groups             = [var.security_group_id]
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = var.os_volume_size
      volume_type           = "gp3"
      delete_on_termination = true
    }
  }

  block_device_mappings {
    device_name = "/dev/sdf"
    ebs {
      volume_size           = var.model_volume_size
      volume_type           = "gp3"
      iops                  = var.model_volume_iops
      throughput            = var.model_volume_throughput
      delete_on_termination = true
      encrypted             = true
    }
  }

  user_data = base64encode(templatefile(
    "${path.module}/bootstrap-userdata.sh",
    {
      userdata_bucket     = aws_s3_bucket.userdata.id
      userdata_script_key = local.userdata_file
      region              = data.aws_region.current.region
    }
  ))

  metadata_options {
    http_tokens                 = "required"
    http_endpoint               = "enabled"
    http_put_response_hop_limit = 2
    instance_metadata_tags      = "enabled"
  }

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-spot"
  })

  # The userdata objects are written by this same apply, and an instance only
  # needs them at boot. Nothing in the implicit graph orders the uploads
  # before the launch template: the templatefile() call above reads only
  # aws_s3_bucket.userdata.id, which is known as soon as the bucket exists,
  # before any object has been written. On a first apply with a live
  # desired_capacity the ASG could therefore launch an instance whose
  # bootstrap-userdata.sh finds an empty bucket.
  #
  # All three objects are listed rather than just local.userdata_file,
  # because which one is used is per-deployment configuration: an ASG scaling
  # event following an llm_framework change must not outrun the newly
  # selected object either. This is an ordering constraint only — it changes
  # no attribute, so it forces no replacement and adds no plan diff.
  depends_on = [
    aws_s3_object.userdata_sh,
    aws_s3_object.userdata_vllm,
    aws_s3_object.userdata_vllm_neuron,
  ]

  lifecycle { create_before_destroy = true }
}

# =============================================
# Auto Scaling Group
# =============================================
resource "aws_autoscaling_group" "spot" {
  name                = "${var.project}-${var.environment}-spot-asg"
  vpc_zone_identifier = var.subnet_ids
  min_size            = var.min_size
  max_size            = var.max_size
  desired_capacity    = var.desired_capacity

  mixed_instances_policy {
    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.spot.id
        version            = aws_launch_template.spot.latest_version
      }
      dynamic "override" {
        for_each = var.asg_instance_types
        content {
          instance_type = override.value
        }
      }
    }
    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = var.use_spot ? 0 : 100
      spot_allocation_strategy                 = var.use_spot ? "price-capacity-optimized" : null
    }
  }

  # capacity_rebalance only has any effect when Spot capacity is in use. Left
  # as a constant true to avoid a plan diff; it is a no-op at 100% on-demand.
  capacity_rebalance = true

  tag {
    key                 = "Name"
    value               = "${var.project}-${var.environment}-spot"
    propagate_at_launch = true
  }

  lifecycle {
    ignore_changes = [desired_capacity]
  }
}
