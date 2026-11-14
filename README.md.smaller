# Private LLM inference with a RAG knowledge base on AWS

OpenTofu/Terraform stack for a private LLM environment: a Spot-backed GPU or
Inferentia2 Auto Scaling group serving **vLLM** or **Ollama**, plus an
**Aurora PostgreSQL + pgvector** cluster fronted by an **Amazon Bedrock
Knowledge Base**. No public ingress to the application tier; images come in via
an **ECR pull-through cache**, AWS traffic goes over **VPC endpoints**, and the
model endpoint is published in a **private Route 53 zone**.

## What this deploys

| Layer | Module | Notes |
|---|---|---|
| Network | `modules/vpc` | VPC, public + app + database subnets, IGW, NAT on a persistent EIP, flow logs |
| Egress | `modules/vpc-endpoints`, `modules/platform/vpc-endpoints-sg` | Gateway + interface endpoints from a catalogue; shared endpoint SG |
| Image supply | `modules/ecr_pull_through` | Docker Hub, GHCR, ECR Public caches; credentials in Secrets Manager |
| Compute | `modules/workloads/ec2-spot-llm-stack/asg-spot` | Launch template, ASG, IAM, userdata + model cache buckets |
| Security groups | `modules/workloads/ec2-spot-llm-stack/security-groups` | ALB SG (unattached) and app SG; derives the listening port |
| State | `modules/s3-backup` | Instance state backup bucket |
| RAG store | `modules/aurora-postgres-bedrock-knowledge-base` | Aurora Serverless v2, pgvector, schema bootstrap via RDS Data API |
| Retrieval | `modules/aurora-postgres-bedrock-knowledge-base` | Knowledge Base (RDS backend) + S3 data source |
| Documents | `modules/platform/documents-bucket` | Source documents, deliberately outside the cluster |
| Naming | `modules/platform/private-dns-zone` | Private zone only; the A record is written by instance userdata |

There is **no ALB** here. `alb_security_group_id` is exported for a caller that
wants to add one.

## Architecture

~~~mermaid
flowchart TB
  Op["Operator"]
  R53["Route 53 private zone"]

  subgraph VPC["VPC"]
    NAT["NAT Gateway"]
    ASG["Spot ASG - vLLM or Ollama"]
    VPCE["Interface VPC endpoints"]
    Aurora["Aurora PostgreSQL - pgvector"]
  end

  ECR["ECR pull-through cache"]
  SM["Secrets Manager"]
  KB["Bedrock Knowledge Base"]
  Docs["S3 documents"]
  UD["S3 userdata"]
  MC["S3 model cache"]
  BK["S3 state backup"]

  Op -->|"resolve"| R53
  R53 -->|"A record"| ASG
  ASG -->|"image pull"| VPCE
  VPCE --> ECR
  ECR --> SM
  ASG -->|"5432"| Aurora
  KB -->|"vectors via Data API"| Aurora
  KB -->|"read docs"| Docs
  ASG -->|"boot script"| UD
  ASG -->|"weights"| MC
  ASG -->|"state"| BK
  ASG -->|"egress"| NAT
~~~

Interface endpoints attach to the private **app** subnets. The S3 gateway
endpoint — and DynamoDB, if you enable it — attaches to the private route tables
instead, so on a default apply there is exactly one gateway endpoint. Aurora
sits in the database subnets and is reached by the app tier over the local VPC
route on 5432.

## Boot sequence

The launch template ships only `bootstrap-userdata.sh`, templated with three
values: userdata bucket, object key, region. Everything else is baked into the
fetched script at upload time. The bootstrap copies the selected script from S3
into `/tmp` and `exec`s it.

Two independent guards make a first apply safe:

- `aws_launch_template.spot` declares `depends_on` on all three
  `aws_s3_object` resources, because `templatefile()` only reads
  `aws_s3_bucket.userdata.id`, which resolves before any object is written.
- The fetch retries up to 10 times, sleeping `attempt x 5` seconds — about 225
  seconds total. This covers transient S3 errors and any ordering the graph
  cannot express, which `depends_on` alone does not.

The script chosen is decided at plan time:

| llm_framework | asg_instance_types[0] | Script |
|---|---|---|
| ollama | any | userdata.sh |
| vllm | starts with inf2. | userdata-vllm-neuron.sh |
| vllm | anything else | userdata-vllm.sh |

All three are uploaded regardless of which is selected.

## Repository layout

~~~text
.
├── main.tf  variables.tf  outputs.tf  versions.tf
├── providers.tf            # AWS provider + default_tags
├── eip.tf                  # persistent NAT EIP
└── modules/
    ├── vpc/  vpc-endpoints/  ecr_pull_through/  s3-backup/
    ├── aurora-postgres-bedrock-knowledge-base/
    ├── platform/           # documents-bucket, private-dns-zone, vpc-endpoints-sg
    └── workloads/ec2-spot-llm-stack/
                            # asg-spot, security-groups
~~~

## Prerequisites

- OpenTofu or Terraform 1.10 or newer; AWS provider ~> 6.28.0.
- AWS CLI on the machine running apply: `init_db_schema` shells out to `aws rds-data execute-statement`. CloudShell satisfies this.
- A Route 53 zone named by `zone_name`; the model record is created in the private zone of that name.
- Bedrock model access in `aws_region` for `embedding_model_id`.
- Four registry variables with no defaults: `dockerhub_username`, `dockerhub_password`, `github_username`, `github_password`.
- A remote state backend is strongly recommended. The `s3-backup` module backs up instance state, not Terraform state.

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

Registry credentials go in separately, for example as TF_VAR_dockerhub_username
and the three matching variables.

## AZ selection

~~~hcl
local.azs       = var.use_az_count ? data.aws_availability_zones.available.names : var.azs
local.final_azs = slice(local.azs, 0, min(var.az_count, length(local.azs)))
~~~

Three consequences worth knowing:

- `az_count` caps the list even when `use_az_count = false`. Three entries in `azs` with `az_count = 2` silently deploys two AZs.
- `use_az_count = true` ignores `azs` entirely.
- The root `azs` validation only requires one entry. The real two-AZ floor for the database tier comes from `validate_db_subnets` in `modules/vpc`, not from the root variable.

Subnet minimums are checked twice: in root `variables.tf` for `private_app_subnets`
(always 2+) and `private_db_subnets` (2+ while `enable_database_subnets` is true),
and again in `modules/vpc`'s `terraform_data.validate_db_subnets` for direct module
consumers. Flow logs are always on at 60-second aggregation into
`/aws/vpc/<project>-<environment>-flow-logs`. The format string uses Terraform's
`$${...}` escape to emit literal `${` field names; do not un-escape it.

## Endpoint catalogue

`var.vpc_endpoints` is an override map over a catalogue in `modules/vpc-endpoints`.
Unmentioned keys keep their default. Unknown keys fail the plan.

| Default on | Default off |
|---|---|
| `s3` (gateway), `ecr_api`, `ecr_dkr`, `ssm`, `ssmmessages`, `logs` | `dynamodb`, `ecs`, `ecs_agent`, `ec2`, `ec2messages`, `kms`, `secretsmanager`, `sts`, `monitoring`, `lambda`, `sagemaker_api`, `sagemaker_runtime`, `sagemaker_studio`, `bedrock`, `bedrock_runtime`, `bedrock_mantle` |

Not published in ap-southeast-4, so enabling them fails at apply:
`sagemaker_featurestore_runtime`, `bedrock_agent`, `bedrock_agent_runtime`,
`bedrock_agentcore`.

`secretsmanager` is not needed for the pull-through cache: the ECR service resolves
the credential, not the instance. Enable it only if instance-side code reads a
secret directly.

The variable is a `map(bool)`, so an environment override must be an HCL object
expression in quotes. Any tfvars file wins over TF_VAR, and the map is replaced
wholesale rather than merged key by key. Old per-endpoint flags such as
`TF_VAR_enable_ecr_endpoint` no longer exist and are ignored silently.

## Inputs

| Variable | Default | Purpose |
|---|---|---|
| `vpc_cidr` | 10.0.0.0/16 | VPC range |
| `az_count` | 3 | AZ count when deriving, otherwise an upper bound on `azs` |
| `azs` | three ap-southeast-4 AZs | Explicit list; does not follow `aws_region` |
| `use_az_count` | false | Derive AZs from the region |
| `public_subnets`, `private_app_subnets`, `private_db_subnets` | three CIDRs each | Per-tier subnets |
| `enable_database_subnets` | true | Must stay true: Aurora and its subnet group live here |
| `enable_nat_gateway` | true | Create NAT |
| `single_nat_gateway` | true | One NAT for all private subnets |
| `one_nat_gateway_per_az` | false | One NAT per AZ; mutually exclusive with the above |
| `external_nat_ip_ids` | [] | Reuse EIPs instead of the managed one |
| `vpc_flow_logs_retention_in_days` | 30 | Flow log retention |
| `vpc_endpoints` | {} | Endpoint overrides |
| `llm_framework` | ollama | ollama or vllm; drives port and userdata |
| `llm_model` | qwen2.5-coder:7b | Model pulled at startup |
| `asg_desired_capacity` | 1 | Baseline capacity, read once |
| `asg_instance_types` | c8g, c6g, m6g xlarge | Ordered ASG list; first entry decides the Neuron path |
| `use_spot` | true | false moves the ASG to 100 percent on-demand |
| `os_volume_size`, `model_volume_size` | 40, 40 | gp3 sizes in GiB |
| `model_volume_iops`, `model_volume_throughput` | 12000, 500 | gp3 tuning for /dev/sdf |
| `vllm_quantization`, `vllm_dtype`, `vllm_kv_cache_dtype`, `vllm_enforce_eager` | "", float16, auto, false | Ignored for Ollama |
| `tensor_parallel_override` | none | Overrides autodetected tensor parallelism on the Neuron path |
| `openclaw_temperature`, `openclaw_max_tokens` | 0.2, 2048 | OpenClaw generation settings |
| `ami_name_filter`, `ami_architecture` | AL2023 6.18 arm64, arm64 | Base image |
| `aurora_postgres_min_acus`, `aurora_postgres_max_acus` | 0.5, 2 | Serverless v2 bounds; validated |
| `aurora_postgres_engine_ver` | 18.6 | Region-specific; verify with describe-db-engine-versions |
| `embedding_model_id` | amazon.titan-embed-text-v2:0 | Vector producer |
| `aurora_postgres_vector_dimension` | null | Explicit width; null uses the model default |
| `aurora_postgres_embedding_model_dimensions` | {} | Extra catalogue entries, merged |
| `dns_name`, `zone_name` | null | Private zone record and zone |

Registry variables: `dockerhub_ecr_repository_prefix` (docker-hub),
`dockerhub_upstream_registry_url` (registry-1.docker.io),
`github_ecr_repository_prefix` (ghcr), `github_upstream_registry_url` (ghcr.io),
`ecr_public_ecr_repository_prefix` (ecr-public),
`ecr_public_upstream_registry_url` (public.ecr.aws), plus the four required
credentials. Both passwords are marked sensitive.

## Outputs

| Output | Description |
|---|---|
| `vpc_id`, `public_subnets`, `private_app_subnets`, `private_db_subnets` | Network identity |
| `private_route_table_ids` | Gateway endpoint attach targets |
| `alb_security_group_id`, `app_security_group_id`, `vpc_endpoint_security_group_id` | Security groups |
| `rag_db_security_group_id`, `rag_cluster_endpoint`, `rag_master_secret_arn`, `rag_vector_dimension` | Aurora |
| `knowledge_base_id`, `knowledge_base_data_source_id` | Bedrock |
| `private_zone_id`, `private_zone_name`, `llm_fqdn` | DNS; `llm_fqdn` is computed, no record is created by the module |
| `nat_eip`, `nat_eip_allocation_id` | Declared in `eip.tf`, not `outputs.tf` |

## Security groups

~~~text
0.0.0.0/0 --llm_port--> sg_alb --llm_port--> sg_app --> ASG
                                                |
                                                +-> Aurora 5432 (RAG SG source rule)
                                                +-> endpoints (endpoint SG source rule)
~~~

- `sg_alb` allows `0.0.0.0/0` on `llm_port` and is attached to nothing. It exists so a caller adding an ALB inherits a working rule set; until something is attached, no public ingress exists.
- `sg_app` has exactly one ingress rule, sourced from `sg_alb`. No CIDR ingress.
- `sg_app` must be listed in `source_security_group_ids` on the endpoint SG. A new workload added without that entry has its endpoint traffic silently dropped.
- The Aurora SG is not registered on the endpoint SG; Bedrock reaches the cluster AWS-side via the Data API.
- No port 22 ingress exists anywhere. Use Session Manager.

## Plan-time validators

Five `terraform_data` resources turn configuration mistakes into preconditions
rather than apply-time failures. Their messages are the fastest way to identify
what you got wrong:

| Resource | Enforces |
|---|---|
| `validate_db_subnets` (`modules/vpc`) | At least 2 AZs and 2 `private_db_subnets` when database subnets are enabled |
| `validate_vpc_endpoints` (`modules/vpc-endpoints`) | Known override keys, gateway endpoints have route tables, interface endpoints have subnets, no `private_dns` on gateway, valid type |
| `validate_vpc_endpoints_sg` (`modules/platform/vpc-endpoints-sg`) | No duplicate source SG ids; port in 1-65535 |
| `validate_vector_dimension` (Aurora) | Model present in the dimension catalogue; chosen width is one the model can emit; width within 1-2000 |
| `validate_data_source_config` (Aurora) | `create_data_source = true` implies `data_source_bucket_arn` is set |

## Critical constraints

1. **The NAT EIP is always created.** `count = 1` unconditionally so `aws_eip.nat[0]` is always valid, even with the NAT disabled. Making it conditional requires guarding `main.tf` with `try()`.
2. **`main.tf` always sets `reuse_nat_ips = true`** and feeds either `external_nat_ip_ids` or the managed EIP, so toggling that variable shows a NAT change on plan.
3. **`single_nat_gateway` and `one_nat_gateway_per_az` are mutually exclusive**, enforced in `variables.tf`.
4. **`external_nat_ip_ids` is validated against `length(var.azs)`**, not the truncated AZ list, so it is stricter than the real NAT count when `az_count` truncates.
5. **`asg_desired_capacity` is ignored after creation** via `ignore_changes`. Scale through the ASG API, not by editing the variable.
6. **`asg_instance_types[0]` selects the userdata script.** Reordering can silently switch a vLLM deployment between CUDA and Neuron.
7. **AMI architecture and instance types must agree.** Defaults are Graviton with arm64. inf2 instances are x86_64, so that path needs `asg_instance_types`, `ami_architecture` and `ami_name_filter` changed together.
8. **`min_size`, `max_size` and `key_name` are not exposed.** The ASG runs 0 to 2 with no key pair.
9. **IMDS is required with hop limit 2.** Narrowing the hop limit breaks the in-container ECR credential path.
10. **Userdata ETags are not content hashes.** They derive from `jsonencode(local.userdata_vars)`, so `tofu plan` is the authority after editing a script.
11. **Running instances never re-run userdata.** The ASG tracks `latest_version`, so changes affect only later launches.
12. **`create_data_source` gates the data source, not the bucket ARN**, because a sibling-module bucket ARN is unknown at plan time and count rejects unknowns. The root passes a literal `true`.
13. **`vector_dimension` must match what the model emits.** Knowledge Bases does not pass the `dimensions` parameter, so Titan v2 always ingests at 1024. The HNSW index caps the column at 2000.
14. **`engine_version` must stay a string.** The instance reads it from the variable, not the computed cluster attribute, to avoid inconsistent final plan.
15. **Editing the `init_db_schema` SQL does not re-run it.** Bump `schema_version` (currently 2) on every SQL change.
16. **The Bedrock role needs `rds:DescribeDBClusters` and `rds:DescribeDBInstances`**, not just Data API writes, or CreateKnowledgeBase fails validation.
17. **The documents bucket stays outside the Aurora module.** Documents survive cluster rebuilds; vectors are recomputable.
18. **The Route 53 IAM policy is conditional.** It is created only when `route53_zone_arn` is non-null, because an IAM resource policy with a null `Resource` fails validation. With no private zone configured the instance has no permission to write a record, which is the correct behaviour.

## ECR pull-through cache

| Rule | Prefix | Upstream | Credential |
|---|---|---|---|
| Docker Hub | docker-hub | registry-1.docker.io | Secrets Manager |
| GHCR | ghcr | ghcr.io | Secrets Manager |
| ECR Public | ecr-public | public.ecr.aws | none |

Secrets are named `ecr-pullthroughcache/<prefix>` with a policy granting
`ecr.amazonaws.com` GetSecretValue, and each rule depends on its policy and
secret version. That ordering is load-bearing: without it the rule can validate
the credential before the policy exists and fail intermittently on a first apply.

Operational notes:

- Secret names are not environment-scoped. Two deployments in the same account and region collide.
- Destroy schedules a 30-day recovery window, so an immediate re-apply fails with "scheduled for deletion". Force-delete or wait.
- Rotating a password writes a new secret version; no rule recreation needed.

## Database schema

~~~text
bedrock_integration.bedrock_kb
  id uuid primary key, chunk text not null, vector vector(n) not null, metadata jsonb

  bedrock_kb_vector_hnsw_idx   HNSW, vector_cosine_ops, m=16, ef_construction=64
  bedrock_kb_metadata_idx      GIN on metadata
  bedrock_kb_chunk_tsv_idx     GIN on to_tsvector('simple', chunk)
~~~

The tsvector index is mandatory: the RDS backend rejects a table with an
unindexed text column. The simple configuration is deliberate, since it applies
no stemming and no stop-word removal, so identifiers survive. It is part of the
index expression, so switching to english later needs a drop and recreate plus a
`schema_version` bump, because IF NOT EXISTS keys on the index name only.

The `ALTER COLUMN ... TYPE vector(n)` statement is a deliberate re-assertion: a
no-op when the width matches, an error when it does not, since pgvector has no
cast between dimensions. That makes an unmigrated change fail here rather than on
every ingest.

## Operations

Ingestion is not managed by Terraform, so cadence follows document arrival rather
than apply time. Drive it from an S3 event or a scheduler:

~~~bash
REGION=ap-southeast-4

aws bedrock-agent start-ingestion-job \
  --knowledge-base-id "$(tofu output -raw knowledge_base_id)" \
  --data-source-id    "$(tofu output -raw knowledge_base_data_source_id)" \
  --region            "$REGION"
~~~

Query the endpoint from inside the VPC or over VPN:

~~~bash
curl -s "http://llm.example.com:8000/v1/models"    # vLLM
curl -s "http://llm.example.com:11434/api/tags"    # Ollama
~~~

The port is derived, never configured: ollama is 11434, vllm is 8000, and the
Neuron path is still vLLM so it is also 8000.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `create_data_source = true requires data_source_bucket_arn to be set` | The precondition fired; pass the documents bucket ARN |
| `No dimension catalogue entry for embedding model` | `embedding_model_id` is not in the built-in list and `aurora_postgres_embedding_model_dimensions` does not add it |
| `vector_dimension N is not supported by` | The width is not one the model can emit. Omit it to use the model default |
| `Unknown VPC endpoint keys` | Typo in `vpc_endpoints`; check the catalogue |
| `Could not find private service` | An endpoint is enabled that is not published in the region |
| `source_security_group_ids contains duplicates` | The same SG id is listed twice on the endpoint SG |
| Instance cannot reach S3 or ECR | Its SG is missing from the endpoint SG sources, or the endpoint is off |
| `Failed to download s3://... after 10 attempts` | Userdata bucket empty or unreachable; confirm the three `aws_s3_object` resources applied |
| Second environment fails creating an ECR secret | Fixed secret names; use a separate account or region |
| Secret already scheduled for deletion | Destroy within the 30-day window; force-delete or wait |
| Pull-through rule fails first, succeeds on retry | `depends_on` no longer lists the policy and secret version |
| Vector-dimension mismatch on ingest | `vector_dimension` is below what the model emits; reset to null |
| `chunk column must be indexed` | `init_db_schema` did not run, or `schema_version` was not bumped |
| `no identity-based policy allows rds:DescribeDBClusters` | Bedrock validated the storage config before the policy landed; re-apply |
| Changing desired capacity does nothing | Expected; the ASG ignores it after creation |
| Launch template change has no effect on running instances | Expected; userdata runs once per boot |
| Cannot SSH | No port 22 ingress; use Session Manager |
| Fewer AZs than expected | `az_count` truncates `azs` |
| Plan replaces the NAT EIP | `external_nat_ip_ids` toggled between empty and non-empty |
| `private_db_subnets must contain at least 2 CIDRs` | Add a CIDR; disabling database subnets is not a valid workaround |

## Teardown

~~~bash
tofu destroy -var-file=dev.tfvars
~~~

**There is no final snapshot.** `aws_rds_cluster.rag_db` sets
`skip_final_snapshot = true` unconditionally and no variable overrides it, so
destroying the stack permanently discards the vectors and any documents the
knowledge base has ingested. Export the documents bucket and re-ingest if you
need the corpus afterwards.

The persistent NAT EIP is released on destroy despite being stable across
applies. The pull-through secrets enter a 30-day recovery window, which blocks
an immediate re-apply.
