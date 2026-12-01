## Architecture

Interface endpoints attach to the private **app** subnets. The S3 gateway
endpoint — and DynamoDB, if you enable it — attaches to the private route tables
instead, so on a default apply there is exactly one gateway endpoint.

Aurora sits in the **database** subnets and is reached by the app tier over the
local VPC route on 5432. Bedrock never needs a route to the cluster: it writes
vectors through the RDS Data API, which is AWS-side and independent of where the
cluster lives.

The S3 stores on the right of the diagram are all reached over the S3 gateway
endpoint, so none of them costs a NAT hop. That includes the pipeline Lambdas'
traffic: they are VPC-attached and reach S3 by the same route.

Six of those stores are created by this stack — userdata, model cache, state
backup, documents, evaluation results and the audit log. The seventh, the
golden dataset, is a data location rather than necessarily a managed resource:
`golden_dataset_s3_uri` may point at a prefix of the documents bucket (outside
`ingestion_prefix`, which the plan-time guard enforces) or at a bucket this
stack does not manage at all. Either way the evaluate Lambda reads it through
the gateway endpoint, and the `s3:GetObject` grant is scoped to the single
object derived from that URI rather than to the bucket.

The evaluate Lambda therefore has two S3 dependencies, not one: it reads the
golden dataset before the first question and writes the report afterwards.
Neither needs NAT.

### Audit log

`modules/platform/audit-log` provisions the two resources intended to hold
sanitised prompt/response records: a Firehose delivery stream and its S3
destination. Both sit inside the same S3 access path described above — the
producer puts to Firehose, and Firehose writes to the bucket via its own
service role — so neither needs a NAT hop.

The **producer is not yet part of this stack**, which is why the diagram shows
Firehose and the audit bucket as a disconnected pair. When an LLM proxy is
deployed in front of the inference path, it should run each prompt and
response through `modules/aws_bedrock_guardrail` and then put the sanitised
records onto the stream. Until it does, the stream receives no records and its
delivery metrics are not meaningful.

The stream is configured as **Direct Put**, not Kinesis Streams, because the
producer will be a Lambda pushing a few records per request. A stream buffer
would add a shard minimum and a second IAM grant for no throughput gain at
this volume. There is deliberately no transformation Lambda in the delivery
path: attaching one would put a second function between PutRecord and the
bucket, and a failure there lands in the error prefix *after* Firehose has
acknowledged the record — the producer would see success while the record
quietly accumulated as failed.

## Cost controls

The stack is built so idle cost can be driven down without redesign:

| Control | Behaviour |
|---|---|
| Aurora Serverless v2 | `min_acus = 0` enables auto-pause after `aurora_postgres_seconds_until_auto_pause` (default 300 s), subject to engine support in the region. |
| Spot compute | The LLM ASG defaults to Spot (`use_spot = true`). On-demand is a single flag flip. |
| Capacity bounds | ASG `min_size` / `max_size` stay small (0–2); desired capacity is ignored after create so scaling is operational, not a Terraform loop. |
| VPC endpoints vs NAT | Default-on interface endpoints keep routine control-plane and `RetrieveAndGenerate` traffic off the NAT gateway. Disabling an unpublished endpoint (e.g. `bedrock_agent_runtime` in ap-southeast-4) is supported and documented; traffic falls back to NAT. |
| Pipeline lifecycle | The ingest + evaluate module can be destroyed independently of the documents bucket. SQS, the DLQ, Lambdas, and the state machine leave with it. |
| No always-on ALB | `sg_inference_caller` exists for a future caller; nothing public is attached by default. |

Documents, evaluation-result objects and audit records are the durable
artefacts. Vectors are recomputable; the cluster is deliberately disposable
(`skip_final_snapshot = true`).

## Ingest + evaluate pipeline

~~~
S3 ObjectCreated (under ingestion_prefix)
  -> EventBridge rule "<name_prefix>-kb-pdf-created"
  -> SQS "<name_prefix>-kb-ingestion-events"          (batched, 180 s)
  -> Lambda "<name_prefix>-start-kb-pipeline"
  -> Step Functions "<name_prefix>-ingest-evaluate"
       InitRestartCount -> StartIngestionJob
         success -> NormalizeStart -> InitPollCount
         ConflictException -> adoption path:
           InitAdoptCount -> FindRunningIngestionJob
             (invokes discover-job Lambda, which paginates ListIngestionJobs)
           -> CheckAdoptableJob
                running job found -> AdoptRunningJob -> InitPollCount
                adopt budget exhausted -> IncrementRestartCount
                  -> CheckRestartBudget
                       restarts left -> StartIngestionJob
                       exhausted -> NoRunningJobFound (fail)
       InitPollCount
         -> WaitForIngestion (30 s) -> GetIngestionJob -> NormalizeStatus
         -> CheckIngestionStatus
              COMPLETE -> RunEvaluation
              FAILED / STOPPED -> IngestionJobUnsuccessful
              >240 polls -> IngestionTimedOut
              else -> WaitForIngestion
  -> Lambda "<name_prefix>-evaluate"
  -> GetObject golden dataset -> RetrieveAndGenerate per item -> PutObject results JSON
~~~

The knowledge base id, data source id, evaluation Lambda ARN, discovery
Lambda ARN, golden dataset URI and results prefix are injected into the ASL
via `templatefile()`, which is why the SQS message only carries the S3 batch
metadata — the state machine is startable from any trigger without the caller
needing to know those values.

The adoption path exists because Bedrock permits only one concurrent
ingestion job per data source. A second upload batch that arrives while the
first sync is running gets `ConflictException` from `StartIngestionJob`.
Rather than burn a retry budget and fail, that execution polls the job
currently holding the lock — which is doing equivalent work, since a job
re-syncs the whole data source regardless of what triggered it — and
evaluates it under that job's id. A conflict whose lock holder has already
finished is handled by re-attempting the start, bounded to three cycles.

## Failure handling

- **SQS** redelivers to the start Lambda up to 3 times, then parks the
  message in `<name_prefix>-kb-ingestion-events-dlq` (14-day retention).
- **Step Functions** catches per-task errors and transitions to a Fail
  state. There is no redelivery of a failed execution; retry via
  `start-execution` after fixing the cause.
- **The evaluate Lambda** catches per-question exceptions and continues,
  recording an `error` field on the affected item; the aggregate counts
  track successful vs. failed questions. A `ConflictException` inside
  `StartIngestionJob` does not reach this point — it is routed to the
  adoption path described above.

## Boot sequence

The launch template ships only `bootstrap-userdata.sh`, templated with three
values: userdata bucket, object key, region. Everything else is baked into the
fetched workload script at upload time.
