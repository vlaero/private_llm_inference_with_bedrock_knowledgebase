## The ingest + evaluate pipeline

Ingestion is not started by Terraform on apply — the state machine fires on
S3 upload, so cadence follows document arrival:

~~~
S3 ObjectCreated (.pdf)
  -> EventBridge "<name_prefix>-kb-pdf-created"
  -> SQS "<name_prefix>-kb-ingestion-events"          (batched, 180 s)
  -> Lambda "<name_prefix>-start-kb-pipeline"
  -> Step Functions "<name_prefix>-ingest-evaluate"
  -> Bedrock StartIngestionJob / poll GetIngestionJob
  -> Lambda "<name_prefix>-evaluate"
  -> results bucket
~~~

The knowledge base id, data source id, evaluation Lambda ARN, golden dataset
URI and results prefix are baked into the ASL, so starting the state machine
does not require the caller to know them. A manual run:

~~~bash
aws stepfunctions start-execution \
  --state-machine-arn "$(tofu output -raw rag_pipeline_state_machine_arn)" \
  --input '{"trigger":"manual"}'
~~~

The underlying Bedrock call is still available directly:

~~~bash
REGION=ap-southeast-4

aws bedrock-agent start-ingestion-job \
  --knowledge-base-id "$(tofu output -raw knowledge_base_id)" \
  --data-source-id    "$(tofu output -raw knowledge_base_data_source_id)" \
  --region            "$REGION"
~~~

## Evaluation results

Every successful execution writes one JSON object under the results prefix:

~~~text
s3://<project>-<environment>-evaluation-results-<region>-<account>/
  evaluation-results/<YYYYMMDD-HHMMSS>-ingestion-<ingestion-job-id>.json
~~~

Each file carries:

- `metadata` — knowledge base id, ingestion job id, golden dataset URI,
  evaluation timestamp, model ARN.
- `aggregate` — total, successful, failed counts plus `exact_match_rate`
  and `avg_token_overlap`.
- `results` — per-question `question`, `expected_answer`,
  `generated_answer`, `citation_count`, `scores` and an `error` field
  (null on success).

The bucket name is not exposed at the root; read it from state:

~~~bash
tofu state show module.evaluation_results_bucket.aws_s3_bucket.evaluation-results \
  | awk -F= '/^ *bucket +/ {gsub(/[" ]/,"",$2); print $2; exit}'
~~~

## Re-evaluating

The evaluation Lambda can be invoked directly against an existing ingestion
job. Its ARN and name are module outputs but are not re-exported at the
root, so read them from state:

~~~bash
EVAL_ARN=$(tofu state show module.rag_pipeline.aws_lambda_function.evaluate \
  | awk -F= '/^ *arn +/ {gsub(/[" ]/,"",$2); print $2; exit}')

aws lambda invoke \
  --function-name "$EVAL_ARN" \
  --payload "$(jq -n \
      --arg kb "$(tofu output -raw knowledge_base_id)" \
      --arg uri "$(tofu state show module.rag_pipeline.aws_lambda_function.evaluate \
                    | grep GOLDEN_DATASET_URI -m1 || echo s3://replace/me)" \
      '{knowledge_base_id:$kb, golden_dataset_uri:$uri, ingestion_job_id:"manual"}')" \
  --cli-binary-format raw-in-base64-out \
  response.json

jq . response.json
~~~

In practice, easier than fighting `aws lambda invoke` quoting is to start a
fresh state-machine execution with a bare `{"trigger":"manual"}` payload —
the ASL supplies the same values to the Lambda's `Payload` block.

## Dead-letter queue

Messages that the start Lambda fails to convert into a state-machine
execution, three times in a row, park in
`<name_prefix>-kb-ingestion-events-dlq` for 14 days. Those represent
trigger-side failures (IAM drift, state-machine validation, unusually large
batches) — a failure inside the state machine after it started is not
represented here.

~~~bash
DLQ_URL=$(tofu state show module.rag_pipeline.aws_sqs_queue.ingestion_events_dlq \
  | awk -F= '/^ *url +/ {gsub(/[" ]/,"",$2); print $2; exit}')

# Peek at up to 10 messages (does not delete them):
aws sqs receive-message \
  --queue-url "$DLQ_URL" \
  --max-number-of-messages 10 \
  --visibility-timeout 5 \
  --message-attribute-names All
~~~

There is no built-in replay path in SQS. After fixing the cause, send the
body (`Messages[].Body` from the response above) back to the main queue with
`aws sqs send-message`.

## Query the model endpoint

From inside the VPC or over VPN:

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
| Secret already scheduled for deletion | Destroyed within the 30-day window; force-delete or wait |
| Pull-through rule fails first, succeeds on retry | `depends_on` no longer lists the policy and secret version |
| Vector-dimension mismatch on ingest | `vector_dimension` is below what the model emits; reset to null |
| `chunk column must be indexed` | `init_db_schema` did not run, or `schema_version` was not bumped |
| `no identity-based policy allows rds:DescribeDBClusters` | Bedrock validated the storage config before the policy landed; re-apply |
| `Cannot invoke foundation model. AccessDenied` from the evaluate Lambda | `knowledge_base_evaluation_model_id` is a bare model ID but the region requires a cross-region inference profile; pass the profile ARN instead |
| `The knowledge base accepts only one concurrent ingestion job` | ConflictException; the SFN retry backoff (120 s, up to 3 attempts) handles it. Nothing to do unless it recurs at the retry cap |
| Evaluation JSON is never written | Check S3 permissions on the results prefix (`WriteEvaluationResults`) and whether the state machine completed on Step Functions, not on the Lambda's execution logs |
| Messages accumulate in the DLQ | The start Lambda is failing on `start_execution`. Check IAM (`states:StartExecution`) and the state-machine definition |
| Changing desired capacity does nothing | Expected; the ASG ignores it after creation |
| Launch template change has no effect on running instances | Expected; userdata runs once per boot |
| Cannot SSH | No port 22 ingress; use Session Manager |
| Fewer AZs than expected | `az_count` truncates `azs` |
| Plan replaces the NAT EIP | `external_nat_ip_ids` toggled between empty and non-empty |
| `private_db_subnets must contain at least 2 CIDRs` | Add a CIDR; disabling database subnets is not a valid workaround |
