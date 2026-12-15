## Outputs

| Output | Description |
|---|---|
| `vpc_id`, `public_subnets`, `private_app_subnets`, `private_db_subnets` | Network identity |
| `private_route_table_ids` | Gateway endpoint attach targets |
| `inference_caller_security_group_id`, `app_security_group_id`, `vpc_endpoint_security_group_id` | Security groups. The first is the group to attach to any workload calling the app tier on `llm_port`; it was `alb_security_group_id` before the rename |
| `rag_db_security_group_id`, `rag_cluster_endpoint`, `rag_master_secret_arn`, `rag_vector_dimension` | Aurora |
| `knowledge_base_id`, `knowledge_base_data_source_id` | Bedrock |
| `rag_pipeline_state_machine_arn` | Target for `aws stepfunctions start-execution` |
| `evaluation_lambda_arn`, `evaluation_lambda_name` | Target for `aws lambda invoke` when re-evaluating; the name is also the CloudWatch log group suffix |
| `rag_pipeline_queue_url` | Target for `aws sqs send-message` when replaying a parked batch |
| `rag_pipeline_dlq_url` | Target for `aws sqs receive-message` when inspecting a parked batch |
| `documents_bucket_arn`, `documents_bucket_id` | Source corpus |
| `evaluation_results_bucket_id`, `evaluation_results_bucket_arn` | Results store; `RESULTS_BUCKET` for `scripts/verify_ingestion.sh` and `scripts/compare_evaluations.sh`. Holds `evaluation-results/` for reports and `evaluation-baselines/` for the baseline pointers the compare script writes |
| `audit_log_bucket_id`, `audit_log_bucket_arn`, `audit_log_delivery_stream_arn`, `audit_log_delivery_stream_name` | Audit store. The bucket id is what `README.d/14-teardown.md` exports before destroy; the stream ARN is what the proxy's `firehose:PutRecord` grant targets. The proxy writes to both once it is serving — verified by `scripts/verify-audit.sh` |
| `guardrail_id`, `guardrail_arn`, `guardrail_effective_version` | Content safety. `guardrail_arn` is the base ARN an IAM policy grants `bedrock:ApplyGuardrail` on; `guardrail_effective_version` is the value a caller passes as a request parameter |
| `litellm_config_secret_arn`, `litellm_config_secret_name` | The proxy's configuration secret. Provisional and empty — populate it with `aws secretsmanager put-secret-value` before the Fargate service starts |
| `knowledge_base_generation_model_arn` | Generation model resolved from `knowledge_base_evaluation_model_id`. One caller: the evaluate Lambda, which calls `RetrieveAndGenerate` and lets Bedrock generate. `module.litellm_gateway` holds the same ARN in `model_arns`, but its `local-grounded` route calls `Retrieve` and dispatches to the self-hosted vLLM, so it never invokes this model — the ARN is listed only because `enable_model_invocation = true` requires a non-empty `model_arns` and there is no other Bedrock generation model to name. It is **not** because a knowledge base requires model invocation; that pairing was removed as wrong about which call the proxy makes |
| `litellm_alb_dns_name`, `litellm_alb_zone_id` | The proxy's internal ALB. Resolvable only from inside the VPC; the zone id is for a Route 53 alias record |
| `litellm_service_name`, `litellm_cluster_name` | Targets for `aws ecs update-service`. Rolling the task after a new secret version, and the idle/restore procedure's scale-to-zero, both address the service by name -- and the cluster does not follow `<project>-<environment>` if the gateway module's `name_prefix` is overridden |
| `litellm_target_group_arn` | Target for `aws elbv2 describe-target-health`. When the ALB returns 503 this is what distinguishes "no registered target" from "registered but unhealthy" |
| `litellm_security_group_id`, `litellm_alb_security_group_id` | Task SG and ALB SG. The second is the group to add ingress to when making the proxy reachable |
| `private_zone_id`, `private_zone_name`, `llm_fqdn` | DNS; `llm_fqdn` is computed, no record is created by the module |
| `nat_eip`, `nat_eip_allocation_id` | Declared in `eip.tf`, not `outputs.tf` |
| `operator_security_group_id` | Declared in `sg_operator.tf`, not `outputs.tf`. Egress-only SG for a CloudShell VPC session; attach it, then grant it ALB ingress via `litellm_alb_ingress_security_group_ids` |
| `alarm_topic_arn` | Declared in `alarm-topic.tf`, not `outputs.tf`. The SNS topic created by `create_alarm_topic`, and **null** when that variable is false — so `tofu output -raw alarm_topic_arn` fails rather than printing an empty line. That is deliberate, and is why this row is not folded into the two above: those two are meaningful to read unconditionally, and this one only exists once the topic does |

Every identifier an operator needs for day-to-day work is re-exported at the
root. Two are not: the `rag_pipeline` module exports
`start_pipeline_lambda_name` and `sqs_queue_arn`, and neither is re-exported,
so those are the two read from state rather than from an output.

An earlier revision of this paragraph opened by claiming that *no* operational
task in this document required `tofu state show` and then supplied two such
commands in the following lines. A reader resolves that contradiction by
trusting whichever half they reach first.

~~~bash
tofu state show module.rag_pipeline.aws_lambda_function.start_pipeline
tofu state show module.rag_pipeline.aws_sqs_queue.ingestion_events
~~~

The evaluate Lambda, the buffer queue and the dead-letter queue all have root
outputs, so neither invocation nor queue inspection needs state parsing:

~~~bash
aws lambda invoke \
  --function-name "$(tofu output -raw evaluation_lambda_name)" \
  --payload '{"ingestion_job_id":"<job-id>"}' \
  --cli-binary-format raw-in-base64-out \
  /dev/stdout

aws sqs get-queue-attributes \
  --queue-url "$(tofu output -raw rag_pipeline_queue_url)" \
  --attribute-names ApproximateNumberOfMessages

aws sqs get-queue-attributes \
  --queue-url "$(tofu output -raw rag_pipeline_dlq_url)" \
  --attribute-names ApproximateNumberOfMessages
~~~

## Security and network isolation

Short summary of the isolation model; detail lives in the security-group and
endpoint sections.

- **No public application ingress.** The inference-caller security group is
  exported but attached to nothing. Instance access is Session Manager only
  (no port 22).
- **Private DNS only.** The model endpoint is published in a private Route 53
  zone; there is no public record managed by this stack.
- **Endpoint-first egress.** ECR, S3, Logs, SSM, Secrets Manager, Firehose,
  and (where published) `bedrock-agent-runtime` and `bedrock-runtime` prefer
  VPC endpoints. The two Bedrock endpoints are separate services: the first
  serves `RetrieveAndGenerate` and ingestion, the second serves
  `ApplyGuardrail` and model invocation. NAT exists as a controlled fallback,
  not the default path for those services. Today it is exercised
  mainly during userdata/bootstrap work on the EC2 inference instances;
  moving inference to Spot ECS or Bedrock would reduce that traffic further.
- **Separation of corpus and vectors.** The documents bucket sits outside the
  Aurora module so the corpus survives cluster rebuilds. Evaluation results use
  a separate bucket.
- **Golden dataset isolation.** Plan-time validation rejects a golden dataset
  URI that falls inside the Knowledge Base ingestion scope, so reference
  answers cannot be embedded and retrieved during scoring.
- **Least-privilege pipeline IAM.** Step Functions and the evaluation Lambda
  are scoped to the specific Knowledge Base, data source, golden object, and
  results prefix rather than broad `s3:*` / `bedrock:*` grants.

## Security groups

Two independent paths reach the app tier. Both must be listed: an audit that
checked only `sg_inference_caller` would miss the proxy, which is the workload
carrying arbitrary model traffic.

~~~text
0.0.0.0/0 --llm_port--> sg_inference_caller --llm_port--> sg_app
                                                          (attached to the ASG instances)

operator --4000/80--> litellm_alb_sg --4000--> sg_proxy --llm_port--> sg_app

Egress from the app tier, each granted by a source rule on the destination:

  -> Aurora 5432       the RAG SG lists sg_app as a source
  -> endpoints 443     the endpoint SG lists sg_app as a source
  -> NAT               only when an endpoint is disabled
~~~

- `sg_inference_caller` (formerly `sg_alb`) is attached to nothing. It plays
  two roles that coincide for a public ALB but are otherwise independent: it
  accepts `0.0.0.0/0` on `llm_port`, and it is trusted by `sg_app` as a source
  on that port. Attaching this group to a new workload grants the call without
  requiring that workload to take inbound traffic — the container listens on
  its own port, not `llm_port`. Until something is attached, no public ingress
  exists.
- `sg_proxy` is the LiteLLM task's group. It accepts `container_port` (4000)
  from the proxy's ALB group and nothing else, and
  `module.litellm_gateway` creates a single ingress rule adding it
  as a source on `sg_app` for `llm_port`. That rule lives in the gateway module
  rather than here because this module has no knowledge of the proxy, and
  adding a variable for a workload it does not own would put the coupling in
  the wrong place.
- `sg_operator` (declared in `sg_operator.tf`) is the group for an operator
  CloudShell VPC session. It has **no ingress** and all egress: the session
  reaches the CloudShell service through the NAT gateway, and reaches the
  proxy by being a source on `litellm_alb_sg`. Attaching it therefore grants
  the ability to call the ALB and nothing else. Its id is the
  `operator_security_group_id` root output; the two-step attach is documented
  in `terraform.tfvars.example`. Without it there is no in-VPC path to the
  ALB at all, because the resolver is a private Route 53 zone.
- The proxy's own ALB group is separate again, so widening the operator range
  on that ALB never widens the container that runs the model traffic.
- `sg_app` therefore has **two** ingress rules on `llm_port`: one from
  `sg_inference_caller`, one from `sg_proxy`. Neither is a CIDR rule.
- `sg_app` must be listed in `source_security_group_ids` on the endpoint SG. A
  new workload added without that entry has its endpoint traffic silently
  dropped.
- The evaluation Lambda also attaches to `sg_app`. Its outbound traffic to S3,
  CloudWatch Logs and `bedrock-agent-runtime:RetrieveAndGenerate` goes through
  interface and gateway endpoints, all of which are default-on. The same holds
  for the LLM proxy task's `bedrock-runtime:ApplyGuardrail` calls, via the
  `bedrock_runtime` endpoint. NAT is only
  exercised when an endpoint is explicitly disabled, or when a future endpoint
  is added and the corresponding AWS service is not yet published in
  `aws_region`.
- The Aurora SG is not registered on the endpoint SG; Bedrock reaches the
  cluster AWS-side via the Data API.
- No port 22 ingress exists anywhere, so instance shell access is via Session
  Manager. That path needs three Systems Manager interface endpoints, and none
  of them requires the NAT gateway:
  - `ssm` and `ssmmessages` — the pair Session Manager itself requires.
    **Both are default-on.**
  - `logs` — records session output to CloudWatch instead of only streaming it
    to the terminal. **Default-on.**
  - `ec2messages` — carries the wider Systems Manager traffic (Run Command and
    other agent operations) that Session Manager does not need. **Default-off**;
    enable it with `vpc_endpoints = { ec2messages = true }` if you want those
    features without NAT.
  In a region where one of these is unpublished, disabling it puts that
  traffic back on the NAT gateway rather than breaking Session Manager
  outright.
