## The ingest + evaluate pipeline

Ingestion is not started by Terraform on apply — the state machine fires on
S3 upload, so cadence follows document arrival:

~~~
S3 ObjectCreated (under ingestion_prefix)
  -> EventBridge "<name_prefix>-kb-pdf-created"
  -> SQS "<name_prefix>-kb-ingestion-events"          (batched, 180 s)
  -> Lambda "<name_prefix>-start-kb-pipeline"
  -> Step Functions "<name_prefix>-ingest-evaluate"
  -> Bedrock StartIngestionJob / poll GetIngestionJob
     (adopts a running job on ConflictException via the discover-job Lambda)
  -> Lambda "<name_prefix>-evaluate"
  -> results bucket
~~~

The knowledge base id, data source id, evaluation Lambda ARN, discovery
Lambda ARN, golden dataset URI and results prefix are baked into the ASL, so
starting the state machine does not require the caller to know them. A manual
run:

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

## Verifying an ingest

`scripts/verify_ingestion.sh` runs a read-only check across the whole chain.
Seven sections: ingestion-job summary, row shape, index definitions and build
state, a retrieval probe, the latest evaluation report, the recent Step
Functions executions with a deployed-definition check, and the evaluate
Lambda's environment. It exits non-zero on a missing cluster or secret, and
prints explanations alongside the raw output so the report reads on its own:

~~~bash
KB_ID=$(tofu output -raw knowledge_base_id) \
DS_ID=$(tofu output -raw knowledge_base_data_source_id) \
RESULTS_BUCKET=$(tofu output -raw evaluation_results_bucket_id) \
GOLDEN_DATASET_URI=s3://.../aws_rag_golden_dataset.jsonl \
./scripts/verify_ingestion.sh
~~~

The section-6 check is worth reading carefully the first time: it greps the
deployed state-machine definition for markers of each ASL generation and tells
you which one is running. The markers are nested (each revision carries the
previous one), so the newest test runs first: `InitRestartCount`, then
`AdoptRunningJob`, then `NormalizeStart`, then a raw `ingestionJob.` path.
Section 7 reports the Lambda's actual `RESULTS_PREFIX` and
`EVALUATION_NUMBER_OF_RESULTS`, which is where a "section 5 found no reports"
problem usually resolves.

## Evaluation results

Every successful execution writes one JSON object under the results prefix:

~~~text
s3://<project>-<environment>-eval-<region>-<hash>/
  evaluation-results/<YYYYMMDD-HHMMSS>-ingestion-<ingestion-job-id>.json
~~~

Each file carries:

- `metadata` — knowledge base id, ingestion job id, golden dataset URI,
  evaluation timestamp, model ARN, the schema of the first golden item, and
  `number_of_results` (the retrieval width used).
- `aggregate` — total, successful, failed, skipped, `reference_answers_present`
  and `scored_without_reference`, plus `exact_match_rate` and
  `avg_token_overlap`.
- `results` — per-question `question`, `expected_answer`,
  `generated_answer`, `citation_count`, `scores` and an `error` field
  (null on success).

The bucket name comes from a root output:

~~~bash
tofu output -raw evaluation_results_bucket_id
~~~

Headline metrics are a **regression baseline**, not a quality score. See
[What the evaluation actually measures](#what-the-evaluation-actually-measures)
for how to read `exact_match_rate`, `avg_token_overlap`, citations, and
missing reference answers.

### What the evaluation actually measures

The current scorer is intentionally thin. It exists to prove the pipeline
end-to-end and to give a **regression baseline**, not to claim answer quality.

| Metric | How to read it |
|---|---|
| `exact_match_rate` | Effectively always near zero. `RetrieveAndGenerate` is non-deterministic and the reference string is a previously generated answer, not a human transcription. Do not treat a non-zero value as success. |
| `avg_token_overlap` | A rough lexical overlap between reference and generated text. Useful only as a change detector against a previous run on the same corpus, model, and `number_of_results`. |
| `citation_count` | Whether the model grounded the answer in retrieved passages. Zero citations on a factual question is a retrieval problem. |
| `reference_answers_present` / `scored_without_reference` | Whether the golden file actually supplied answers the handler recognises. If references are missing, the headline metrics are unmeasured, not zero. |
| `failed` vs `successful` | Per-question exceptions inside the Lambda (timeouts, throttling, malformed items). The run continues; failures are recorded on the item. |

The orchestration (S3 → Step Functions → results object) is the stable contract.
Richer metrics — LLM-as-judge, faithfulness, context precision, or a RAGAS-style
suite — can replace the scoring function without changing the state machine or
the results-bucket layout.

## Audit log

`modules/platform/audit-log` provisions the two resources intended to hold
sanitised prompt/response records: a Firehose delivery stream and its S3
destination. **Nothing in this stack writes to them yet.** The producer is the
LiteLLM proxy. Its infrastructure is provisioned, but it cannot be applied
until its configuration secret holds a value — see the `config_secret_version_written`
precondition on `validate_gateway_iam`. That LiteLLM config is also where the
Firehose callback belongs: it must run each prompt and response through the
guardrail wired in as `module.guardrail` before putting the sanitised record on
the stream. Until that config exists, the stream receives no records and its
CloudWatch metrics are not meaningful.

Points an operator should watch when the proxy goes live:

- **Records layout.** Delivered records land GZIP-compressed under
  `records/year=.../month=.../day=.../hour=.../`. Delivery failures land under
  `errors/year=.../month=.../day=.../<error-type>/`. When a delivery log line
  reports a rejected record, the corresponding object is under `errors/` —
  the cause is almost always a wrong content type or an oversized record, not
  a bucket-policy change.
- **Sanitisation is the producer's responsibility.** The module stores what it
  is given and applies no filtering. If the proxy puts unguarded text on the
  stream, the "sanitised" qualifier in the bucket's name is false.
- **Retention.** Default 90 days on live objects and 30 days on noncurrent
  versions, tunable with `retention_days` on the module call (`null` disables
  the lifecycle rule entirely).
- **VPC endpoint.** `kinesis_firehose` is default-on (see
  `README.d/08-endpoints-and-inputs.md`), because the default
  `audit_write_mode` of `"blocking"` makes a failed audit write fail the
  request — so a NAT hop on this path would be an availability dependency
  rather than a routing detail. It carries no traffic until the proxy exists,
  so `vpc_endpoints = { kinesis_firehose = false }` is the way to avoid the
  idle cost in the meantime.
- **Health metric.** `AWS/Firehose` `DeliveryToS3.Success` on the delivery
  stream name. The module does not provision an alarm on it; add one when the
  proxy is live and the stream starts carrying traffic.

## Re-evaluating

The evaluation Lambda can be invoked directly against an existing ingestion
job. Both its name and its ARN are root outputs, so no state parsing is needed:

~~~bash
EVAL_NAME=$(tofu output -raw evaluation_lambda_name)

aws lambda invoke \
  --function-name "$EVAL_NAME" \
  --payload "$(jq -n --arg kb "$(tofu output -raw knowledge_base_id)" \
                   '{knowledge_base_id:$kb, ingestion_job_id:"manual"}')" \
  --cli-binary-format raw-in-base64-out \
  response.json

jq . response.json
~~~

The function's log group is `/aws/lambda/$EVAL_NAME`, so the same value covers
tailing its output as well:

~~~bash
aws logs tail "/aws/lambda/$(tofu output -raw evaluation_lambda_name)" --follow
~~~

In practice, easier than fighting `aws lambda invoke` quoting is to start a
fresh state-machine execution with a bare `{"trigger":"manual"}` payload —
the ASL supplies the same values to the Lambda's `Payload` block.

## Dead-letter queue

Messages that the start Lambda fails to convert into a state-machine
execution, three times in a row, park in the ingestion dead-letter queue for
14 days. Those represent trigger-side failures (IAM drift, state-machine
validation, unusually large batches) — a failure inside the state machine
after it started is not represented here.

Both queue URLs are root outputs, so inspecting the DLQ and replaying into the
buffer queue both work without state parsing:

~~~bash
DLQ_URL=$(tofu output -raw rag_pipeline_dlq_url)
MAIN_URL=$(tofu output -raw rag_pipeline_queue_url)

# Peek at up to 10 messages (does not delete them):
aws sqs receive-message \
  --queue-url "$DLQ_URL" \
  --max-number-of-messages 10 \
  --visibility-timeout 5 \
  --message-attribute-names All
~~~

The DLQ alarm (`<name_prefix>-kb-ingestion-dlq-not-empty`) fires on any
non-zero depth, so a queue count is also a quick health check:

~~~bash
aws sqs get-queue-attributes \
  --queue-url "$(tofu output -raw rag_pipeline_dlq_url)" \
  --attribute-names ApproximateNumberOfMessages
~~~

There is no built-in replay path in SQS. After fixing the cause, send the
body (`Messages[].Body` from the receive response) back to the main queue:

~~~bash
aws sqs send-message \
  --queue-url "$(tofu output -raw rag_pipeline_queue_url)" \
  --message-body '<body>'
~~~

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
| `The golden dataset ... is inside the ingestion scope ...` | Move the dataset outside `ingestion_prefix`, or keep it in a separate bucket |
| `No dimension catalogue entry for embedding model` | `embedding_model_id` is not in the built-in list and `aurora_postgres_embedding_model_dimensions` does not add it |
| `vector_dimension N is not supported by` | The width is not one the model can emit. Omit it to use the model default |
| `min_capacity must be 0 ... or at least 0.5` | Values between 0 and 0.5 are not valid Aurora capacity units |
| `max_capacity must be at least 0.5` | Would leave an auto-pausing cluster with no capacity to scale into |
| `seconds_until_auto_pause must be between 300 and 86400` | AWS requires at least 5 minutes idle before scale-to-zero |
| `Unknown VPC endpoint keys` | Typo in `vpc_endpoints`; check the catalogue |
| `Could not find private service` | An endpoint is enabled that is not published in the region; see the default-on/off table in `README.d/08-endpoints-and-inputs.md` |
| `source_security_group_ids contains duplicates` | The same SG id is listed twice on the endpoint SG |
| Instance cannot reach S3 or ECR | Its SG is missing from the endpoint SG sources, or the endpoint is off |
| Session Manager cannot connect | `ssm` or `ssmmessages` disabled in `vpc_endpoints`, or no NAT to fall back on. `ec2messages` is only needed for the wider SSM feature set |
| `Failed to download s3://... after 10 attempts` | Userdata bucket empty or unreachable; confirm the three `aws_s3_object` resources applied |
| Pull-through rule or secret collides with another deployment | Same account and region sharing a prefix. Set distinct `*_ecr_repository_prefix` values |
| Secret already scheduled for deletion | `secret_recovery_window_in_days` is non-zero; force-delete or wait |
| Pull-through rule fails first, succeeds on retry | `depends_on` no longer lists the policy and secret version |
| Vector-dimension mismatch on ingest | `vector_dimension` is below what the model emits; reset to null |
| `chunk column must be indexed` | `init_db_schema` did not run, or `schema_version` was not bumped |
| `column "document_name" of relation "bedrock_kb" does not exist` | `schema_version` was not bumped past 3, so the column never landed |
| `no identity-based policy allows rds:DescribeDBClusters` | Bedrock validated the storage config before the policy landed; re-apply |
| `Cannot invoke foundation model. AccessDenied` from the evaluate Lambda | `knowledge_base_evaluation_model_id` is a bare model ID but the region requires a cross-region inference profile; pass the `apac.` form or the full ARN instead |
| `Invocation of model ID ... with on-demand throughput isn't supported` | Same cause; supply `apac.amazon.nova-lite-v1:0` or the inference-profile ARN |
| `The knowledge base accepts only one concurrent ingestion job` | `ConflictException` from `StartIngestionJob`. Handled by the adoption path; if the cause surfaces in an execution trace, section 6 of `scripts/verify_ingestion.sh` will tell you whether the deployed ASL predates the adoption states |
| Execution fails with `ConflictUnresolved` | The adoption path exhausted its restart budget. `scanned = 0` in the cause points at IAM or wrong KB/data-source IDs; `scanned > 0` at genuine contention |
| Execution fails with `IngestionTimedOut` | The polling budget (240 polls × 30 s, ~2 h) was exhausted. The Bedrock job is **not** cancelled by this pipeline — check `list-ingestion-jobs` before retrying |
| Execution hangs after a conflict | `FindRunningIngestionJob` failed on IAM or the discovery Lambda's environment; the Lambda's own log group names which |
| Evaluation JSON is never written | Check S3 permissions on the results prefix (`WriteEvaluationResults`) and whether the state machine completed on Step Functions, not on the Lambda's execution logs |
| `avg_token_overlap` is 0.0 with `failed: 0` | The golden dataset had no answer field the handler recognised; see `ANSWER_FIELDS` in `modules/rag-pipeline/evaluate/handler.py` and the `lambda golden dataset` line in section 7 of the verify script |
| Aggregate shows `total_questions: 0` | A schema mismatch on the golden dataset. The handler now raises rather than writing an empty report |
| Messages accumulate in the DLQ | The start Lambda is failing on `start_execution`. Check IAM (`states:StartExecution`) and the state-machine definition. Inspect with `aws sqs receive-message --queue-url "$(tofu output -raw rag_pipeline_dlq_url)"` |
| No records in the audit bucket | Expected until the proxy is serving traffic. The endpoint, the IAM grant and the delivery stream are all in place; what remains is populating the configuration secret (the `config_secret_version_written` precondition blocks the plan until it holds a value) and adding the Firehose callback to the LiteLLM config |
| Records land under `errors/` instead of `records/` | Producer sent something S3 rejected: wrong content type, oversized record, or a change to the Firehose role's policy. The error-type sub-prefix names the cause |
| Changing desired capacity does nothing | Expected; the ASG ignores it after creation |
| Launch template change has no effect on running instances | Expected; userdata runs once per boot |
| Cannot SSH | No port 22 ingress; use Session Manager, whose endpoints are listed in `README.d/09-outputs-and-security.md` |
| Fewer AZs than expected | `az_count` truncates `azs` |
| Plan replaces the NAT EIP | `external_nat_ip_ids` toggled between empty and non-empty |
| `private_db_subnets must contain at least 2 CIDRs` | Add a CIDR; disabling database subnets is not a valid workaround |
| Cluster never reaches the paused state with `min_acus = 0` | Engine version does not support scale-to-zero; the setting is accepted but not honoured |
