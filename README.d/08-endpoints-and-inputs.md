## Endpoint catalogue

`var.vpc_endpoints` is an override map over a catalogue in
`modules/vpc-endpoints`. Unmentioned keys keep their default. Unknown keys fail
the plan.

| Default on | Default off |
|---|---|
| `s3` (gateway), `ecr_api`, `ecr_dkr`, `ssm`, `ssmmessages`, `logs`, `bedrock_agent_runtime`, `bedrock_runtime`, `secretsmanager`, `kinesis_firehose` | `dynamodb`, `ecs`, `ecs_agent`, `ec2`, `ec2messages`, `kms`, `sts`, `monitoring`, `lambda`, `sagemaker_api`, `sagemaker_runtime`, `sagemaker_featurestore_runtime`, `sagemaker_studio`, `bedrock`, `bedrock_agent`, `bedrock_mantle`, `bedrock_agentcore` |

Three of the default-off entries are not published in `ap-southeast-4`, so
enabling them fails at apply: `sagemaker_featurestore_runtime`,
`bedrock_agent`, `bedrock_agentcore`. `bedrock_agent_runtime` is also not
published in `ap-southeast-4`, but it is default-on — so a deployment in that
region must set `bedrock_agent_runtime = false` explicitly, not merely omit
it. That returns `RetrieveAndGenerate` to the NAT gateway.

`secretsmanager` is default-on for the LLM proxy layer: a Fargate task
resolves its configuration and proxy master key from Secrets Manager at start,
so without this endpoint every task launch egresses through NAT. That is a
latency cost on each scale-out and an availability dependency on the NAT
gateway that has nothing to do with the secret.

It is still **not** needed for the pull-through cache — the ECR service
resolves those credentials itself, AWS-side — so an EC2-only deployment gains
nothing from it. Disable it there with:

~~~bash
vpc_endpoints = { secretsmanager = false }
~~~

`bedrock_agent_runtime` is the endpoint the evaluation Lambda uses to reach
`RetrieveAndGenerate`. It is on by default because that call would otherwise
be the one line of regular operation egressing through NAT, and it costs the
same as the other interface endpoints — 3 AZs × $0.01/AZ-hour. Disabling it
also disables that saving, which is a deliberate, supported configuration: the
traffic falls back to NAT and no code change is needed.

`bedrock_runtime` is the endpoint the LLM proxy layer in front of the
inference port uses for `ApplyGuardrail`, and for any direct foundation-model
call it makes. It is a **different service** from `bedrock_agent_runtime`: the
latter serves `RetrieveAndGenerate` and the ingestion APIs, the former serves
`ApplyGuardrail`, `InvokeModel` and `InvokeModelWithResponseStream`. Neither
endpoint carries the other's operations, and enabling one does not enable the
other.

This distinction is easy to miss because getting it wrong does not produce an
error. A guardrail check made with only `bedrock_agent_runtime` enabled still
succeeds — it simply egresses through NAT — so the mistake shows up only on the
NAT gateway's byte count and in the fact that the "no NAT on the audit path"
property is quietly false. Like `bedrock_agent_runtime` it is default-on, and
a region that does not publish it should disable it explicitly.

`kinesis_firehose` is default-on for the audit-log path.
`modules/platform/audit-log` provisions the delivery stream and its S3
destination, and the LLM proxy layer in front of the inference port is its
producer.

The default `audit_write_mode` is `"blocking"`, whose name implies that a
failed audit write fails the request. **It does not** — that was measured with
`scripts/verify-audit-blocking.sh`, which denied `firehose:PutRecord` and saw
the request succeed anyway. So the original argument for this endpoint, that
sending the write through NAT would couple request success to the NAT
gateway, no longer applies.

The endpoint is still default-on for a weaker reason: it keeps audit writes on
the private endpoint path, so there is one fewer hop at which a record can be
lost. A lost record is now silent, which makes that reduction in risk more
valuable than it was, not less.

The proxy produces to the stream once it is serving: a Python callback writes
one record per request. A deployment that is not running the proxy — or one
whose audit bucket is deliberately idle — can recover the cost with
`vpc_endpoints = { kinesis_firehose = false }`. Writes then fall back to NAT,
and a write that fails is logged in either mode — `_on_failure()` prints
`firehose_audit: record dropped` before the `blocking` branch re-raises — and
in neither case does the request fail. As with every interface endpoint it
shares the endpoint SG, so a caller whose security group is not registered
there will see its traffic silently dropped until it is.

Nine of the ten default-on endpoints are **Interface** endpoints, so at three
AZs each that is 27 endpoint-AZ-hours per hour — about $197/month at $0.01 per
AZ-hour. The tenth, `s3`, is a **Gateway** endpoint: it attaches to route
tables rather than subnets and bills nothing.

`secretsmanager` and `kinesis_firehose` account for about $44/month of that
and are both inert until the proxy exists, which is why disabling them is
documented above rather than discouraged.

The variable is a `map(bool)`, so an environment override must be an HCL object
expression in quotes:

~~~bash
export TF_VAR_vpc_endpoints='{ sts = true, kms = true }'
~~~

There is no "enable only these" mode — the map above yields those two *plus*
the ten defaults. Turning a default-on endpoint off means naming it explicitly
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
| `vpc_endpoints` | {} | Endpoint overrides; see the catalogue above |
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
| `aurora_postgres_min_acus`, `aurora_postgres_max_acus` | 0.5, 2 | Serverless v2 bounds; `min = 0` enables auto-pause |
| `aurora_postgres_seconds_until_auto_pause` | 300 | Idle timeout before scale-to-zero; only applied when `min_acus = 0` |
| `aurora_postgres_engine_ver` | 18.6 | Region-specific; verify with describe-db-engine-versions |
| `embedding_model_id` | amazon.titan-embed-text-v2:0 | Vector producer |
| `aurora_postgres_vector_dimension` | null | Explicit width; null uses the model default |
| `aurora_postgres_embedding_model_dimensions` | {} | Extra catalogue entries, merged |
| `dns_name`, `zone_name` | null | Private zone record and zone |
| `ingestion_prefix` | "" | S3 key prefix of the corpus. Governs both the EventBridge trigger and the data source's scope; empty means the whole bucket |
| `enable_documents_bucket_s3_trigger` | true | Fire the ingest pipeline on new objects |
| `rag_pipeline_batching_window_seconds` | 180 | SQS batching window before invoking the start Lambda |
| `rag_pipeline_lambda_batch_size` | 100 | Maximum SQS batch size |
| `rag_pipeline_name_prefix` | rag-pipeline | Name prefix for SQS, DLQ, Lambdas, state machine, log group |
| `rag_pipeline_number_of_results` | 5 | Chunks `RetrieveAndGenerate` may ground each answer in |
| `rag_pipeline_alarm_sns_topic_arns` | [] | Notification targets for the two pipeline alarms |
| `audit_alarm_sns_topic_arns` | [] | Notification targets for the two audit alarms. Merged with the topic created by `create_alarm_topic` |
| `create_alarm_topic` | false | Create an SNS topic and wire every alarm in the stack to it |
| `alarm_email_subscriptions` | [] | Email recipients for that topic; AWS requires each to confirm before delivery, and deletes unconfirmed subscriptions after three days |
| `evaluation_results_bucket_folder` | evaluation-results | Key prefix inside the results bucket |
| `knowledge_base_evaluation_model_id` | (**no default**) | Foundation model, inference-profile ID, or full ARN for RetrieveAndGenerate |
| `golden_dataset_s3_uri` | (**no default**) | S3 URI of the JSONL golden dataset. Must lie outside `ingestion_prefix` when both live in the documents bucket |
| `out_of_corpus_dataset_s3_uri` | `null` | Optional second JSONL dataset — questions the corpus cannot answer — run automatically after the primary one on every pipeline execution. Items carry `expected_behaviour` (`ungrounded` passes on `citation_count == 0`, `grounded` on `citation_count >= 1`, anything else is `not_scoreable`), and the report gains `aggregate.behaviour_breakdown` and `metadata.dataset_kind`. Null omits the second invocation and its `s3:GetObject` grant entirely. Not a safety set: the evaluation path bypasses the guardrail, so a "should refuse" question measures the model rather than the control — see `README.d/13-operations.md` |
| `litellm_image_tag` | `main-stable` | Tag of the LiteLLM image, resolved through the GHCR pull-through cache. That tag moves, so pin a release for a Terraform-reviewable diff |
| `litellm_cpu_architecture` | `ARM64` | `ARM64` or `X86_64`, Fargate `runtime_platform` values. Fargate does not fall back: some `main-vX.Y.Z` tags are amd64-only, so a tag change may need this set to `X86_64` |
| `litellm_task_cpu` | `1024` | Fargate CPU units. Must form a valid pair with `litellm_task_memory`; the pairing is checked at plan time by `validate_gateway_iam`. The **module** default is 512, which is the module's floor rather than Fargate's — 256/2048 is a legal and cheaper pair, and the seven `task_cpu` values the module accepts include 256. The root raises it because the 120 s startPeriod has to cover LiteLLM's import graph. CPU was not the OOM fix: that was `litellm_task_memory`, and raising CPU does not stop a hard memory limit from SIGKILLing the process |
| `litellm_task_memory` | `2048` | Fargate memory in MiB, a **hard** limit: overrunning it is exit 137 with no swap or throttle. The module default is 2048 as well, corrected from 1024 after the container was OOM-killed there; the two agreeing is what stops a direct module consumer getting a task that starts and is then SIGKILLed |
| `litellm_health_check_path` | `/health/readiness` | ALB target-group probe. `/health/liveliness` registers the task healthy with no upstream running, trading a 503 from the ALB for the proxy's own 500 |
| `litellm_log_level` | `INFO` | Passed as `LITELLM_LOG`. **`DEBUG` does not reveal the exception** behind LiteLLM's generic `403 Bedrock guardrail request failed` — measured, and an earlier revision of this table claimed otherwise, which sent at least one investigation looking for a log line that is never emitted. What `DEBUG` does show is the request LiteLLM sent: URL, headers and JSON body, enough to see `Authorization` masked as `Be****ed` when a non-empty `api_key` has been restored to a model entry. It also logs full prompts and responses to CloudWatch, so return it to `INFO` afterwards. See "Guardrail application" in `README.d/03-architecture.md` |
| `litellm_enable_execute_command` | `false` | ECS Exec, which grants a shell in the task as the task role. Applied when a task *starts*, so an apply alone does not reach running tasks |
| `litellm_alb_idle_timeout` | `300` | ALB **inactivity** timer, not a request timeout. A non-streamed generation sends no bytes while vLLM works, so 60 s severs a slow response as a 504 |
| `litellm_alb_ingress_cidr_blocks` | `[]` | CIDRs allowed to reach the proxy's internal ALB. Empty means unreachable; `0.0.0.0/0` would make this a public ALB |
| `litellm_alb_ingress_security_group_ids` | `[]` | SG ids allowed to reach the proxy's ALB, merged with the CIDR list rather than replacing it. `operator_security_group_id` is the usual value |
| `extra_endpoint_source_security_group_ids` | `[]` | Further SGs permitted to reach the interface endpoints, merged alongside the two `main.tf` registers directly (`sg_app` and the proxy's task SG). Duplicates are rejected at plan time |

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
