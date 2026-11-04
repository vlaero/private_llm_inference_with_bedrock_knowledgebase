# main.tf
terraform {
  required_version = ">= 1.10"
}

module "vpc" {
  source = "./modules/vpc"

  project                = var.project
  environment            = var.environment
  aws_region             = var.aws_region
  vpc_cidr               = var.vpc_cidr
  azs                    = var.azs
  public_subnets         = var.public_subnets
  private_app_subnets    = var.private_app_subnets
  private_db_subnets     = var.private_db_subnets
  enable_nat_gateway     = var.enable_nat_gateway
  single_nat_gateway     = var.single_nat_gateway
  one_nat_gateway_per_az = var.one_nat_gateway_per_az
  # === Key settings for EIP reuse ===
  reuse_nat_ips       = true                           # ← Important
  external_nat_ip_ids = [aws_eip.nat[0].allocation_id] # from eip.tf
  # ===
  vpc_flow_logs_retention_in_days = var.vpc_flow_logs_retention_in_days
  tags                            = var.tags
}

module "security_groups" {
  source = "./modules/security-groups"

  llm_framework  = var.llm_framework  
  project        = var.project
  environment    = var.environment
  vpc_id         = module.vpc.vpc_id
  tags           = var.tags
}

module "vpc_endpoints" {
  source = "./modules/vpc-endpoints"

  project                 = var.project
  environment             = var.environment
  vpc_id                  = module.vpc.vpc_id
  private_subnets         = module.vpc.private_subnets
  private_route_table_ids = module.vpc.private_route_table_ids
  #  sg_app_id               = module.security_groups.sg_app.security_group_id # ← Important
  sg_endpoint_id          = module.security_groups.sg_vpc_endpoints.security_group_id

  enable_s3_endpoint             = var.enable_s3_endpoint
  enable_ecr_endpoint            = var.enable_ecr_endpoint
  enable_ssm_endpoint            = var.enable_ssm_endpoint
  enable_logs_endpoint           = var.enable_logs_endpoint
  enable_ecs_endpoint            = var.enable_ecs_endpoint
  enable_ec2_endpoint            = var.enable_ec2_endpoint
  enable_kms_endpoint            = var.enable_kms_endpoint
  enable_secretsmanager_endpoint = var.enable_secretsmanager_endpoint
  tags                           = var.tags
}

module "backup_bucket" {
  source = "./modules/s3-backup"

  project     = var.project
  environment = var.environment
  aws_region  = var.aws_region
  tags        = var.tags
}

module "asg_spot" {
  source = "./modules/asg-spot"

  project           = var.project
  environment       = var.environment
  aws_region        = var.aws_region
  vpc_id            = module.vpc.vpc_id
  subnet_ids        = module.vpc.private_subnets
  security_group_id = module.security_groups.sg_app.security_group_id

  dockerhub_ecr_repository_url  = module.ecr_cache.dockerhub_repository_url
  github_ecr_repository_url     = module.ecr_cache.github_repository_url
  ecr_public_ecr_repository_url = module.ecr_cache.ecr_public_repository_url

  asg_instance_types      = var.asg_instance_types
  ami_name_filter         = var.ami_name_filter
  ami_architecture        = var.ami_architecture
  backup_bucket_name      = module.backup_bucket.bucket_name
  desired_capacity        = var.asg_desired_capacity
  fqdn                    = module.dns.fqdn
  route53_zone_arn        = module.dns.zone_arn 
  route53_zone_id         = module.dns.zone_id
  llm_framework           = var.llm_framework
  llm_model               = var.llm_model
  os_volume_size          = var.os_volume_size
  model_volume_size       = var.model_volume_size
  model_volume_iops       = var.model_volume_iops
  model_volume_throughput = var.model_volume_throughput
  openclaw_temperature    = var.openclaw_temperature
  openclaw_max_tokens     = var.openclaw_max_tokens
  tensor_parallel_override = var.tensor_parallel_override
  use_spot                = var.use_spot
  # vLLM-specific variables (safe to pass even for Ollama)
  vllm_quantization   = var.vllm_quantization
  vllm_dtype          = var.vllm_dtype
  vllm_kv_cache_dtype = var.vllm_kv_cache_dtype
  vllm_enforce_eager  = var.vllm_enforce_eager

  tags = var.tags
}

module "ecr_cache" {
  source = "./modules/ecr_pull_through"

  dockerhub_ecr_repository_prefix = var.dockerhub_ecr_repository_prefix
  dockerhub_upstream_registry_url = var.dockerhub_upstream_registry_url
  dockerhub_username = var.dockerhub_username
  dockerhub_password = var.dockerhub_password # Marked sensitive
  github_ecr_repository_prefix = var.github_ecr_repository_prefix
  github_upstream_registry_url = var.github_upstream_registry_url
  github_username = var.github_username
  github_password = var.github_password # Marked sensitive

  tags = var.tags
}

module "dns" {
  source = "./modules/private-dns"

  zone_name   = var.zone_name
  record_name = var.dns_name
  vpc_id      = module.vpc.vpc_id

  tags = var.tags
}
