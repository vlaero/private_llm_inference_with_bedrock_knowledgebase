## Quick start

~~~bash
tofu init
tofu plan  -var-file=dev.tfvars
tofu apply -var-file=dev.tfvars
~~~

~~~hcl
project     = "llm"
environment = "dev"
aws_region  = "ap-southeast-4"   # keep azs in step with this

vpc_cidr = "10.60.0.0/16"
az_count = 2
azs      = ["ap-southeast-4a", "ap-southeast-4b"]

public_subnets      = ["10.60.0.0/24", "10.60.1.0/24"]
private_app_subnets = ["10.60.10.0/24", "10.60.11.0/24"]
private_db_subnets  = ["10.60.20.0/24", "10.60.21.0/24"]

llm_framework        = "vllm"
llm_model            = "meta-llama/Llama-3.1-8B-Instruct"
asg_desired_capacity = 1

aurora_postgres_min_acus = 0.5
aurora_postgres_max_acus = 2.0

dns_name  = "llm"
zone_name = "example.com"
~~~

Registry credentials go in separately, for example as
`TF_VAR_dockerhub_username` and the three matching variables.

## AZ selection

~~~hcl
local.azs       = var.use_az_count ? data.aws_availability_zones.available.names : var.azs
local.final_azs = slice(local.azs, 0, min(var.az_count, length(local.azs)))
~~~

Three consequences worth knowing:

- `az_count` caps the list even when `use_az_count = false`. Three entries in
  `azs` with `az_count = 2` silently deploys two AZs.
- `use_az_count = true` ignores `azs` entirely.
- The root `azs` validation only requires one entry. The real two-AZ floor for
  the database tier comes from `validate_db_subnets` in `modules/vpc`, not from
  the root variable.

Subnet minimums are checked twice: in root `variables.tf` for
`private_app_subnets` (always 2+) and `private_db_subnets` (2+ while
`enable_database_subnets` is true), and again in `modules/vpc`'s
`terraform_data.validate_db_subnets` for direct module consumers.

Flow logs are always on at 60-second aggregation into
`/aws/vpc/<project>-<environment>-flow-logs`. The format string uses Terraform's
`$${...}` escape to emit literal `${` field names; do not un-escape it.
