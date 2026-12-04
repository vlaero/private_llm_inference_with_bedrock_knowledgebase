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

The **producer is the LLM proxy described below**. Every request it serves is
run through `module.guardrail` on the way in and on the way out, and the
sanitised pair is written to the stream with `PutRecordBatch` before the
response is returned. The task role's `firehose:PutRecord` grant is scoped to
this one stream and nothing else.

The stream is configured as **Direct Put**, not Kinesis Streams, because the
producer is a single Fargate task pushing a few records per request. A stream
buffer would add a shard minimum and a second IAM grant for no throughput gain
at this volume. There is deliberately no transformation Lambda in the delivery
path: attaching one would put a second function between PutRecord and the
bucket, and a failure there lands in the error prefix *after* Firehose has
acknowledged the record — the producer would see success while the record
quietly accumulated as failed.

`audit_write_mode` defaults to `"blocking"`, so a rejected record fails the
request rather than being dropped. That is the reason `kinesis_firehose` is
default-on: an audit trail with holes is indistinguishable from a period of no
traffic, so the write cannot be allowed to depend on whether the NAT gateway
happens to be healthy.

### LLM proxy

`modules/workloads/litellm-gateway` runs LiteLLM on Fargate behind an
internal ALB, in the private app subnets. It is the only component in the
stack that reaches four separate systems in a single request:

    client -> ALB :4000 -> LiteLLM task
                            |-> app tier, llm_port      self-hosted model
                            |-> bedrock-runtime         ApplyGuardrail
                            |-> bedrock-agent-runtime   RetrieveAndGenerate
                            |-> kinesis-firehose        audit record
                            |-> ecr_api/dkr, logs, secretsmanager, s3

Everything on that list goes through an interface or gateway endpoint, so a
request does not touch NAT unless one of those endpoints is explicitly
disabled. The task's security group is registered on the endpoint SG by the
root, alongside `sg_app`; a workload omitted from that list has its endpoint
traffic silently dropped, which presents as an IAM denial rather than a
network one.

The ALB has **no ingress** until the deployment supplies
`alb_ingress_cidr_blocks` or `alb_ingress_security_group_ids`. Both default to
empty because an internal ALB with `0.0.0.0/0` ingress is a public ALB, which
is the opposite of this stack's design goal. The service will stabilise and
the target group will go healthy with no ingress at all — health checks come
from the ALB, not from outside it.

`sg_inference_caller` is deliberately **not** used here. The proxy has its own
task security group, and the module creates a single directional rule adding
that group as a source on `sg_app` for `llm_port`. Attaching the shared
inference-caller group instead would mean the task inherits whatever inbound
range that group happens to carry.

Configuration is delivered by an entrypoint wrapper. The task execution role
reads the secret, ECS injects the body as an environment variable, and the
wrapper writes it to `/tmp`, unsets the variable, then `exec`s LiteLLM so
signals reach the process directly. The unset is not cosmetic: the config
carries the proxy master key, and without it the key stays readable from the
container's process environment for the task's lifetime.

The secret is created empty and populated out of band, and a plan-time
precondition on `validate_gateway_iam` fails until it holds a value. An empty
secret produces a task that starts, aborts at config parse, and is rolled back
by the circuit breaker several minutes later — a failure that costs more and
names the wrong subsystem.

## Cost controls

The stack is built so idle cost can be driven down without redesign:

| Control | Behaviour |
|---|---|
| Aurora Serverless v2 | `min_acus = 0` enables auto-pause after `aurora_postgres_seconds_until_auto_pause` (default 300 s), subject to engine support in the region. |
| Spot compute | The LLM ASG defaults to Spot (`use_spot = true`). On-demand is a single flag flip. |
| Capacity bounds | ASG `min_size` / `max_size` stay small (0–2); desired capacity is ignored after create so scaling is operational, not a Terraform loop. |
| VPC endpoints vs NAT | Default-on interface endpoints keep routine control-plane and `RetrieveAndGenerate` traffic off the NAT gateway. Disabling an unpublished endpoint (e.g. `bedrock_agent_runtime` in ap-southeast-4) is supported and documented; traffic falls back to NAT. |
| Pipeline lifecycle | The ingest + evaluate module can be destroyed independently of the documents bucket. SQS, the DLQ, Lambdas, and the state machine leave with it. |
| No always-on public ALB | `sg_inference_caller` exists for a future caller; nothing public is attached by default. The only load balancer in the stack is the LLM proxy's internal ALB, which has no ingress until the deployment supplies one. |
| Idle profile | Three progressively deeper idle states, from scaling compute to zero through disabling the endpoint fleet and the NAT gateway. Roughly $350/month running down to about $25/month at rest. The staged procedure and its restore ordering are in `README.d/15-idle-and-restore.md`. |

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
