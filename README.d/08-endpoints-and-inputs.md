## Endpoint catalogue

`var.vpc_endpoints` is an override map over a catalogue in
`modules/vpc-endpoints`. Unmentioned keys keep their default. Unknown keys fail
the plan.

| Default on | Default off |
|---|---|
| `s3` (gateway), `ecr_api`, `ecr_dkr`, `ssm`, `ssmmessages`, `logs` | `dynamodb`, `ecs`, `ecs_agent`, `ec2`, `ec2messages`, `kms`, `secretsmanager`, `sts`, `monitoring`, `lambda`, `sagemaker_api`, `sagemaker_runtime`, `sagemaker_featurestore_runtime`, `sagemaker_studio`, `bedrock`, `bedrock_runtime`, `bedrock_agent`, `bedrock_agent_runtime`, `bedrock_mantle`, `bedrock_agentcore` |

Four of the default-off entries are not published in `ap-southeast-4`, so
enabling them fails at apply: `sagemaker_featurestore_runtime`,
`bedrock_agent`, `bedrock_agent_runtime`, `bedrock_agentcore`.

`secretsmanager` is not needed for the pull-through cache: the ECR service
resolves the credential, not the instance. Enable it only if instance-side code
reads a secret directly.

`bedrock_agent_runtime` is the endpoint the evaluation Lambda wants. It is not
in `ap-southeast-4`, which is why the evaluate Lambda reaches
`RetrieveAndGenerate` over the NAT gateway rather than an interface endpoint;
once AWS publishes the service in your region, set
`bedrock_agent_runtime = true` in `var.vpc_endpoints` and tighten the
`sg_app` / endpoint-SG path — no code change is otherwise needed.

The variable is a `map(bool)`, so an environment override must be an HCL object
expression in quotes:

~~~bash
export TF_VAR_vpc_endpoints='{ sts = true, kms = true, secretsmanager = true }'
~~~

There is no "enable only these" mode — the map above yields those three *plus*
the six defaults. Turning a default-on endpoint off means naming it explicitly
with `false`. Any tfvars file wins over `TF_VAR`, and the map is replaced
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
| `enable_documents_bucket_s3_trigger` | true | Fire the ingest pipeline on new PDFs |
| `rag_pipeline_batching_window_seconds` | 180 | SQS batching window before invoking the start Lambda |
| `rag_pipeline_lambda_batch_size` | 100 | Maximum SQS batch size |
| `rag_pipeline_name_prefix` | rag-pipeline | Name prefix for SQS, DLQ, Lambdas, state machine, log group |
| `evaluation_results_bucket_folder` | evaluation-results | Key prefix inside the results bucket |
| `knowledge_base_evaluation_model_id` | (**no default**) | Foundation model or inference-profile ARN for RetrieveAndGenerate |
| `golden_dataset_s3_uri` | (**no default**) | S3 URI of the JSONL golden dataset |

Registry variables: `dockerhub_ecr_repository_prefix` (docker-hub),
`dockerhub_upstream_registry_url` (registry-1.docker.io),
`github_ecr_repository_prefix` (ghcr), `github_upstream_registry_url` (ghcr.io),
`ecr_public_ecr_repository_prefix` (ecr-public),
`ecr_public_upstream_registry_url` (public.ecr.aws), plus the four required
credentials. Both passwords are marked sensitive.

In total there are **six variables with no default**:
`dockerhub_username`, `dockerhub_password`, `github_username`,
`github_password`, `knowledge_base_evaluation_model_id`,
`golden_dataset_s3_uri`. Every other variable has a default and can be
omitted. `terraform.tfvars.example` enumerates the six.
