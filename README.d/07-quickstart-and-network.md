## Quick start

Six variables have no default and must be supplied:
`dockerhub_username`, `dockerhub_password`, `github_username`,
`github_password`, `knowledge_base_evaluation_model_id`,
`golden_dataset_s3_uri`. `terraform.tfvars.example` documents each of them
with placeholder values. Copy and fill in:

~~~bash
cp terraform.tfvars.example terraform.tfvars
# ... edit terraform.tfvars to remove the REPLACE_WITH_* placeholders
tofu init
tofu plan
tofu apply
~~~

If you keep environment-specific variable files instead, use the example as
a template for each:

~~~bash
cp terraform.tfvars.example dev.tfvars
# ... edit dev.tfvars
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

# ap-southeast-4 does NOT publish bedrock-agent-runtime, and it is default-on.
# Disabling it returns RetrieveAndGenerate to the NAT gateway.
vpc_endpoints = { bedrock_agent_runtime = false }

# Required by the RAG pipeline module; the .example file has fuller comments.
knowledge_base_evaluation_model_id = "apac.amazon.nova-lite-v1:0"
golden_dataset_s3_uri              = "s3://<documents-bucket>/golden/eval.jsonl"
~~~

Registry credentials (`dockerhub_username`, `dockerhub_password`,
`github_username`, `github_password`) are best supplied as
`TF_VAR_<name>` env vars so they can be kept out of any file that is ever
accidentally committed; the `.gitignore` excludes the committed-tfvars path
either way.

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
