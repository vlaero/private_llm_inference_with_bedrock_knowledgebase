## Architecture

Interface endpoints attach to the private **app** subnets. The S3 gateway
endpoint — and DynamoDB, if you enable it — attaches to the private route tables
instead, so on a default apply there is exactly one gateway endpoint.

Aurora sits in the **database** subnets and is reached by the app tier over the
local VPC route on 5432. Bedrock never needs a route to the cluster: it writes
vectors through the RDS Data API, which is AWS-side and independent of where the
cluster lives.

The five S3 buckets on the right of the diagram (userdata, model cache, state
backup, documents, evaluation results) are reached over the S3 gateway
endpoint, so they cost no NAT hop. Documents and evaluation results are
touched by the pipeline Lambdas, which are also VPC-attached and therefore
also reach S3 through the gateway endpoint.

## Ingest + evaluate pipeline

~~~
S3 ObjectCreated (.pdf)
  -> EventBridge rule "<name_prefix>-kb-pdf-created"
  -> SQS "<name_prefix>-kb-ingestion-events"       (batched, 180 s)
  -> Lambda "<name_prefix>-start-kb-pipeline"
  -> Step Functions "<name_prefix>-ingest-evaluate"
       StartIngestionJob -> Wait 30s -> GetIngestionJob -> Choice
         COMPLETE -> invoke evaluate Lambda
         FAILED / STOPPED -> fail execution
         else -> re-enter Wait (30 s back-off)
  -> Lambda "<name_prefix>-evaluate"
  -> RetrieveAndGenerate per golden item -> PutObject results JSON
~~~

The knowledge base id, data source id, evaluation Lambda ARN, golden dataset
URI and results prefix are injected into the ASL via `templatefile()`,
which is why the SQS message only carries the S3 batch metadata — the state
machine is startable from any trigger without the caller needing to know
those values.

Failure handling:

- **SQS** redelivers to the start Lambda up to 3 times, then parks the
  message in `<name_prefix>-kb-ingestion-events-dlq` (14-day retention).
- **Step Functions** catches per-task errors and transitions to a Fail
  state. There is no redelivery of a failed execution; retry via
  `start-execution` after fixing the cause.
- **The evaluate Lambda** catches per-question exceptions and continues,
  recording an `error` field on the affected item; the aggregate counts
  track successful vs. failed questions.

## Boot sequence

The launch template ships only `bootstrap-userdata.sh`, templated with three
values: userdata bucket, object key, region. Everything else is baked into the
fetched workload script at upload time.
