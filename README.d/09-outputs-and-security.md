## Outputs

| Output | Description |
|---|---|
| `vpc_id`, `public_subnets`, `private_app_subnets`, `private_db_subnets` | Network identity |
| `private_route_table_ids` | Gateway endpoint attach targets |
| `alb_security_group_id`, `app_security_group_id`, `vpc_endpoint_security_group_id` | Security groups |
| `rag_db_security_group_id`, `rag_cluster_endpoint`, `rag_master_secret_arn`, `rag_vector_dimension` | Aurora |
| `knowledge_base_id`, `knowledge_base_data_source_id` | Bedrock |
| `rag_pipeline_state_machine_arn` | Target for `aws stepfunctions start-execution` |
| `documents_bucket_arn`, `documents_bucket_id` | Source corpus |
| `evaluation_results_bucket_id`, `evaluation_results_bucket_arn` | Results store; `RESULTS_BUCKET` for `scripts/verify_ingestion.sh` |
| `private_zone_id`, `private_zone_name`, `llm_fqdn` | DNS; `llm_fqdn` is computed, no record is created by the module |
| `nat_eip`, `nat_eip_allocation_id` | Declared in `eip.tf`, not `outputs.tf` |

The `rag_pipeline` module also exports `evaluation_lambda_arn`,
`evaluation_lambda_name`, `start_pipeline_lambda_name`, `sqs_queue_arn` and
`sqs_queue_url`; only `state_machine_arn` is re-exported at the root. For the
rest, read from state:

~~~bash
tofu state show module.rag_pipeline.aws_lambda_function.evaluate
tofu state show module.rag_pipeline.aws_sqs_queue.ingestion_events_dlq
~~~

The evaluate Lambda's ARN is not exposed at the root, so direct invocation
still reads it from state:

~~~bash
EVAL_ARN=$(tofu state show module.rag_pipeline.aws_lambda_function.evaluate \
  | awk -F= '/^ *arn +/ {gsub(/[" ]/,"",$2); print $2; exit}')
~~~

## Security groups

~~~text
0.0.0.0/0 --llm_port--> sg_alb --llm_port--> sg_app --> ASG
                                                |
                                                +-> Aurora 5432 (RAG SG source rule)
                                                +-> endpoints 443 (endpoint SG source rule)
                                                +-> NAT (fallback when an endpoint is off)
~~~

- `sg_alb` allows `0.0.0.0/0` on `llm_port` and is attached to nothing. It
  exists so a caller adding an ALB inherits a working rule set; until something
  is attached, no public ingress exists.
- `sg_app` has exactly one ingress rule, sourced from `sg_alb`. No CIDR
  ingress.
- `sg_app` must be listed in `source_security_group_ids` on the endpoint SG. A
  new workload added without that entry has its endpoint traffic silently
  dropped.
- The evaluation Lambda also attaches to `sg_app`. Its outbound traffic to S3,
  CloudWatch Logs and `bedrock-agent-runtime:RetrieveAndGenerate` goes through
  interface and gateway endpoints, all of which are default-on. NAT is only
  exercised when an endpoint is explicitly disabled, or when a future endpoint
  is added and the corresponding AWS service is not yet published in
  `aws_region`.
- The Aurora SG is not registered on the endpoint SG; Bedrock reaches the
  cluster AWS-side via the Data API.
- No port 22 ingress exists anywhere. Use Session Manager.
