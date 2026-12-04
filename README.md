# Private LLM inference with a RAG knowledge base on AWS

> Assembled by `README.build.sh` from `README.d/`. Edit the parts, not
> `README.md`.

OpenTofu/Terraform stack for a private LLM environment: a Spot-backed GPU or
Inferentia2 Auto Scaling group serving **vLLM** or **Ollama**, plus an
**Aurora PostgreSQL + pgvector** cluster fronted by an **Amazon Bedrock
Knowledge Base**.

There is no public ingress to the application tier. Images arrive through an
**ECR pull-through cache**, AWS service traffic goes over **VPC endpoints**, and
the model endpoint is published in a **private Route 53 zone**.

## Design goals

This stack is deliberately narrower than a full “chat with your docs” demo. The
goals that shaped the design are:

- **Private by default.** No public ingress to the application tier. Access is
  via a private Route 53 zone and Session Manager; there is no ALB attached.
- **Air-gapped where the region allows.** Image pulls go through an ECR
  pull-through cache, AWS API traffic prefers VPC endpoints, and the evaluation
  path reaches Bedrock over an interface endpoint when the region publishes one.
- **Production-style ingestion and evaluation.** Documents trigger a batched
  pipeline that starts a Knowledge Base sync, waits for completion (or adopts a
  concurrent job), then scores the result against a golden dataset. The pipeline
  is event-driven, observable, and failure-aware.
- **Cost-controllable and destroyable.** Aurora Serverless v2 can scale to zero,
  compute is Spot-backed, and the ingest/evaluate path can be torn down
  independently of the document corpus.
- **Aligned with the skills a machine-learning engineer is expected to exercise**
  on AWS: data preparation and ingestion, foundation-model usage, orchestration,
  retrieval evaluation, and private networking — without requiring SageMaker.

## What this demonstrates

For a reader scanning the repository rather than operating it:

- OpenTofu/Terraform modular design with plan-time validation, remote-friendly
  outputs, and explicit destroy behaviour
- Private VPC design: no public app ingress, Session Manager only, catalogue-driven
  VPC endpoints, and clear fallback to NAT when an endpoint is unpublished
- Amazon Bedrock Knowledge Bases on an Aurora PostgreSQL + pgvector backend,
  including schema bootstrap, dimension constraints, and S3 data-source scope
- Event-driven ingestion with SQS batching, dead-letter handling, and Step
  Functions orchestration — including adoption of a concurrent Bedrock
  ingestion job instead of failing on `ConflictException`
- An evaluation path that loads a JSONL golden dataset, calls
  `RetrieveAndGenerate`, writes timestamped results, and exposes aggregate
  metrics suitable as a regression baseline
- A content-safety and audit path: a Bedrock guardrail module for input/output
  sanitisation, and a Firehose-to-S3 audit-log module for retained
  prompt/response records
- Operational tooling: root outputs for every day-to-day identifier, a
  read-only verification script, and documented re-evaluate / DLQ replay paths

## Status

Networking, Knowledge Base, ingestion orchestration (including concurrent-job
adoption), and results writing are operable as documented. The scoring
function is deliberately minimal (token overlap + exact match) so the pipeline
contract can stabilise before richer evaluation metrics are added. Regional
endpoint availability is called out where it affects default behaviour
(notably `bedrock-agent-runtime` in ap-southeast-4).

The audit-log module (bucket plus Firehose stream) is wired into the root and
provisioned, but nothing produces to it. The guardrail module is wired and
publishes an immutable version, but nothing calls `ApplyGuardrail` yet. The
LiteLLM gateway is provisioned end to end — two IAM roles, an internal ALB, a
Fargate task definition and the service that runs it — behind a configuration
secret created empty. A plan-time precondition fails the plan until that
secret holds a value, so `put-secret-value` is a prerequisite of the first
apply rather than a post-deploy step.

## What this deploys

| Layer | Module | Notes |
|---|---|---|
| Network | `modules/vpc` | VPC, public + app + database subnets, IGW, NAT on a persistent EIP, flow logs |
| Egress | `modules/vpc-endpoints`, `modules/platform/vpc-endpoints-sg` | Gateway + interface endpoints from a catalogue; shared endpoint SG |
| Image supply | `modules/ecr_pull_through` | Docker Hub, GHCR and ECR Public caches; credentials in Secrets Manager |
| Compute | `modules/workloads/ec2-spot-llm-stack/asg-spot` | Launch template, ASG, IAM, userdata and model cache buckets |
| Security groups | `modules/workloads/ec2-spot-llm-stack/security-groups` | Inference-caller SG (attached to nothing) and app SG; derives the listening port |
| State | `modules/s3-backup` | Instance state backup bucket |
| RAG store | `modules/aurora-postgres-bedrock-knowledge-base` | Aurora Serverless v2, pgvector, schema bootstrap via RDS Data API |
| Retrieval | `modules/aurora-postgres-bedrock-knowledge-base` | Knowledge Base (RDS backend) plus an S3 data source, optionally scoped to a corpus prefix |
| Documents | `modules/platform/documents-bucket` | Source documents, deliberately outside the cluster |
| Evaluation output | `modules/platform/evaluation-results-bucket` | Timestamped JSON evaluation results, separate from the documents corpus |
| Content safety | `modules/aws_bedrock_guardrail` | Input/output guardrail: content filters, denied topics, PII and regexes, banned words; publishes an immutable version. Wired; no caller yet |
| Audit log | `modules/platform/audit-log` | Firehose delivery stream plus versioned, retention-controlled S3 bucket for sanitised prompt/response records. Provisioned; no producer yet |
| Proxy config | `modules/platform/litellm-config-secret` | Secrets Manager container for the LiteLLM configuration and master key. Empty until populated out of band |
| LLM proxy | `modules/workloads/litellm-gateway` | LiteLLM gateway on Fargate behind an internal ALB: task-execution and task roles, ECR pull, config secret, `ApplyGuardrail`, Firehose write. The ALB carries no ingress until the deployment supplies one |
| Ingest + evaluate | `modules/rag-pipeline` | S3 -> EventBridge -> SQS (+DLQ) -> Step Functions -> evaluate Lambda -> results bucket; a discovery Lambda resolves concurrent-job conflicts |
| Naming | `modules/platform/private-dns-zone` | Private zone only; the A record is written by instance userdata |

There is **no ALB in front of the inference tier**. The only load balancer in
the stack is the internal one belonging to the LLM proxy, and it terminates
traffic for the proxy rather than for the vLLM/Ollama instances.
`inference_caller_security_group_id` is exported for a caller that wants to
add one — a public ALB, a bastion, a temporary test container. It is a
security group granting access to the app tier's inference port; the name
reflects the caller role rather than any one device.

## The RAG data path

Documents land in the documents bucket, under the prefix named by
`ingestion_prefix` (empty by default, meaning the whole bucket). An EventBridge
rule fires for every new object under that prefix and batches those events into
an SQS queue (3-minute batching window). A short Lambda starts the ingest +
evaluate state machine from that batch; the state machine calls
`bedrock:StartIngestionJob` against the knowledge base, polls `GetIngestionJob`
until the sync is `COMPLETE` (or fails the execution on `FAILED`), then invokes
the evaluation Lambda.

Bedrock permits only one concurrent ingestion job per data source, so a second
batch arriving during a sync gets `ConflictException`. The state machine
adopts the running job — via a small discovery Lambda that paginates
`ListIngestionJobs` — rather than failing, since every ingestion job re-syncs
the whole data source anyway.

The evaluation Lambda loads a JSONL golden dataset from S3, runs each question
through `bedrock-agent-runtime:RetrieveAndGenerate`, scores the answer, and
writes a timestamped JSON to the evaluation-results bucket under
`evaluation-results/`. Messages that repeatedly fail to start the state
machine land in a 14-day dead-letter queue rather than being silently
redelivered until retention expires.


```mermaid
flowchart TB
  Op["Operator or client"]
  R53["Route 53 private zone"]

  subgraph VPC["VPC"]
    IGW["Internet Gateway"]
    NAT["NAT Gateway on persistent EIP"]
    ASG["Spot ASG - vLLM or Ollama"]
    VPCE["Interface VPC endpoints"]
    Aurora["Aurora PostgreSQL Serverless v2 - pgvector"]
  end

  ECR["ECR pull-through cache"]
  SM["Secrets Manager - registry credentials"]
  KB["Bedrock Knowledge Base"]
  Guardrail["Bedrock guardrail"]
  Docs["S3 documents"]
  Results["S3 evaluation results"]
  %% The golden dataset bucket is not necessarily created by this stack; see
  %% README.d/03-architecture.md. It is drawn as a store either way because
  %% the evaluate Lambda's read is identical.
  Golden["S3 golden dataset"]
  %% Firehose and the audit bucket are provisioned, and the LLM proxy drawn
  %% below is their producer: it writes one sanitised record per request. No
  %% other component writes to the stream. See README.d/03-architecture.md.
  Firehose["Firehose delivery stream"]
  Audit["S3 audit log"]
  UD["S3 userdata"]
  MC["S3 model cache"]
  BK["S3 state backup"]

  subgraph Pipeline["Ingest + evaluate pipeline"]
    SQS["SQS ingestion-events queue"]
    DLQ["SQS dead-letter queue"]
    StartLambda["start-kb-pipeline Lambda"]
    SFN["Step Functions ingest-evaluate"]
    DiscLambda["discover-job Lambda"]
    EvalLambda["evaluate Lambda"]
  end

  %% The proxy runs in the VPC's private app subnets. Drawn as a sibling
  %% subgraph rather than nested inside VPC, so the task and ALB stay next to
  %% the ASG and the stores they actually talk to.
  subgraph Proxy["LLM proxy"]
    ALB["Internal ALB"]
    Task["Fargate task - LiteLLM"]
  end

  Op -->|"resolve FQDN"| R53
  R53 -->|"A record"| ASG
  ASG -->|"image pull 443"| VPCE
  VPCE --> ECR
  ECR -->|"GetSecretValue"| SM
  ASG -->|"TCP 5432"| Aurora
  KB -->|"vectors via Data API"| Aurora
  KB -->|"read documents"| Docs
  ASG -->|"boot script"| UD
  ASG -->|"model weights"| MC
  ASG -->|"instance state"| BK
  ASG -->|"private egress"| NAT
  NAT --> IGW

  Docs -->|"S3 event via EventBridge"| SQS
  SQS -->|"batch"| StartLambda
  SQS -->|"3 failed receives"| DLQ
  StartLambda -->|"start_execution"| SFN
  SFN -->|"StartIngestionJob / GetIngestionJob"| KB
  SFN -->|"invoke on ConflictException"| DiscLambda
  DiscLambda -->|"ListIngestionJobs (paginated)"| KB
  SFN -->|"InvokeFunction"| EvalLambda
  EvalLambda -->|"GetObject"| Golden
  EvalLambda -->|"RetrieveAndGenerate (via VPCE)"| KB
  EvalLambda -->|"PutObject"| Results

  ALB -->|"forward :4000"| Task
  Task -->|"llm_port"| ASG
  Task -->|"ApplyGuardrail"| Guardrail
  Task -->|"RetrieveAndGenerate"| KB
  Task -->|"PutRecordBatch"| Firehose
  Task -->|"ECR, secrets, logs 443"| VPCE

  Firehose -->|"GZIP objects"| Audit
```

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


```mermaid
sequenceDiagram
    autonumber
    participant LT as Launch template
    participant Boot as Instance boot
    participant S3 as S3 userdata bucket
    participant Work as Workload script
    participant ECR as ECR pull-through cache
    participant DB as Aurora pgvector
    participant DNS as Route 53 private zone

    LT->>Boot: user_data is bootstrap-userdata.sh
    Note over Boot: templated with bucket, key and region only
    Boot->>S3: aws s3 cp with retry, up to 10 attempts
    S3-->>Boot: userdata.sh or userdata-vllm.sh or userdata-vllm-neuron.sh
    Boot->>Work: chmod +x then exec
    Note over Work: every other value was baked in at upload
    Work->>ECR: pull container image
    ECR-->>Work: cached layers
    Work->>DB: connect on 5432
    Work->>DNS: upsert A record for fqdn
```

Two independent guards make a first apply safe:

- `aws_launch_template.spot` declares `depends_on` on all three
  `aws_s3_object` resources, because `templatefile()` only reads
  `aws_s3_bucket.userdata.id`, which resolves before any object is written.
- The fetch retries up to 10 times, sleeping `attempt x 5` seconds — about 225
  seconds total. This covers transient S3 errors and any ordering the graph
  cannot express on its own.

The script chosen is decided at plan time:

| llm_framework | asg_instance_types[0] | Script |
|---|---|---|
| `ollama` | any | `userdata.sh` |
| `vllm` | starts with `inf2.` | `userdata-vllm-neuron.sh` |
| `vllm` | anything else | `userdata-vllm.sh` |

All three are uploaded regardless of which is selected, so switching
`llm_framework` does not require repopulating the bucket.

## Repository layout

```text
.
├── main.tf  variables.tf  outputs.tf  versions.tf
├── providers.tf            # AWS provider + default_tags
├── eip.tf                  # persistent NAT EIP
├── terraform.tfvars.example # copy to terraform.tfvars for required vars
├── README.build.sh         # assembles README.md from README.d/
├── README.d/               # README source parts, .mmd holds Mermaid source
├── docs/diagrams/          # optional D2 sources + render.sh; not used by the build
└── modules/
    ├── vpc/  vpc-endpoints/  ecr_pull_through/  s3-backup/
    ├── aurora-postgres-bedrock-knowledge-base/
    ├── aws_bedrock_guardrail/
    ├── rag-pipeline/       # ingest + evaluate (SQS + Lambdas + Step Functions)
    │                       # evaluate/handler.py, templates/*.tftpl
    ├── platform/           # documents-bucket, evaluation-results-bucket,
    │                       # private-dns-zone, vpc-endpoints-sg, audit-log,
    │                       # litellm-config-secret
    └── workloads/
        ├── ec2-spot-llm-stack/
        │                   # asg-spot, security-groups
        └── litellm-gateway/
                            # roles, ALB, ECS service, task definition
```

## Prerequisites

- OpenTofu or Terraform 1.10 or newer; AWS provider `~> 6.28.0`,
  `hashicorp/archive` `~> 2.4` (both pulled by `tofu init`).
- AWS CLI on the machine running apply: `init_db_schema` shells out to
  `aws rds-data execute-statement`. CloudShell satisfies this. Also needed
  for ad-hoc ingestion / DLQ inspection (see `README.d/13-operations.md`).
- A Route 53 zone named by `zone_name`; the model record is created in the
  private zone of that name.
- Bedrock model access in `aws_region` for both `embedding_model_id` and
  `knowledge_base_evaluation_model_id`. If the evaluation model is only
  invocable through a cross-region inference profile in this region,
  supply the profile ARN — the IAM policy handles both forms.
- Six variables with no defaults: `dockerhub_username`,
  `dockerhub_password`, `github_username`, `github_password`,
  `knowledge_base_evaluation_model_id`, `golden_dataset_s3_uri`.
  `terraform.tfvars.example` documents each of them.
- A remote state backend is strongly recommended. The `s3-backup` module
  backs up instance state, not Terraform state.

## Quick start

Six variables have no default and must be supplied:
`dockerhub_username`, `dockerhub_password`, `github_username`,
`github_password`, `knowledge_base_evaluation_model_id`,
`golden_dataset_s3_uri`. `terraform.tfvars.example` documents each of them
with placeholder values. Copy and fill in:

~~~bash
cp terraform.tfvars.example terraform.tfvars
# ... edit terraform.tfvars to remove the REPLACE_WITH_* placeholders
tofu init
tofu plan
tofu apply
~~~

If you keep environment-specific variable files instead, use the example as
a template for each:

~~~bash
cp terraform.tfvars.example dev.tfvars
# ... edit dev.tfvars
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

# ap-southeast-4 does NOT publish bedrock-agent-runtime, and it is default-on.
# Disabling it returns RetrieveAndGenerate to the NAT gateway.
vpc_endpoints = { bedrock_agent_runtime = false }

# Required by the RAG pipeline module; the .example file has fuller comments.
knowledge_base_evaluation_model_id = "apac.amazon.nova-lite-v1:0"
golden_dataset_s3_uri              = "s3://<documents-bucket>/golden/eval.jsonl"
~~~

Registry credentials (`dockerhub_username`, `dockerhub_password`,
`github_username`, `github_password`) are best supplied as
`TF_VAR_<name>` env vars so they can be kept out of any file that is ever
accidentally committed; the `.gitignore` excludes the committed-tfvars path
either way.

## AZ selection

~~~hcl
local.azs       = var.use_az_count ? data.aws_availability_zones.available.names : var.azs
local.final_azs = slice(local.azs, 0, min(var.az_count, length(local.azs)))
~~~

Three consequences worth knowing:

- `az_count` caps the list even when `use_az_count = false`. Three entries in
  `azs` with `az_count = 2` silently deploys two AZs.
- `use_az_count = true` ignores `azs` entirely.
- The root `azs` validation only requires one entry. The real two-AZ floor for
  the database tier comes from `validate_db_subnets` in `modules/vpc`, not from
  the root variable.

Subnet minimums are checked twice: in root `variables.tf` for
`private_app_subnets` (always 2+) and `private_db_subnets` (2+ while
`enable_database_subnets` is true), and again in `modules/vpc`'s
`terraform_data.validate_db_subnets` for direct module consumers.

Flow logs are always on at 60-second aggregation into
`/aws/vpc/<project>-<environment>-flow-logs`. The format string uses Terraform's
`$${...}` escape to emit literal `${` field names; do not un-escape it.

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

The default `audit_write_mode` is `"blocking"`, meaning a failed audit write
fails the request. Sending that write through NAT would make request success
depend on the NAT gateway — a much stronger coupling than a routing detail,
and the argument for the endpoint rather than the fallback.

Nothing produces to the stream yet, so the endpoint currently carries no
traffic. A deployment that is not yet running the proxy can recover the idle
cost with `vpc_endpoints = { kinesis_firehose = false }`. As with every
interface endpoint it shares the endpoint SG, so a caller whose security group
is not registered there will see its traffic silently dropped until it is.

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
| `evaluation_results_bucket_folder` | evaluation-results | Key prefix inside the results bucket |
| `knowledge_base_evaluation_model_id` | (**no default**) | Foundation model, inference-profile ID, or full ARN for RetrieveAndGenerate |
| `golden_dataset_s3_uri` | (**no default**) | S3 URI of the JSONL golden dataset. Must lie outside `ingestion_prefix` when both live in the documents bucket |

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
| `evaluation_results_bucket_id`, `evaluation_results_bucket_arn` | Results store; `RESULTS_BUCKET` for `scripts/verify_ingestion.sh` |
| `audit_log_bucket_id`, `audit_log_bucket_arn`, `audit_log_delivery_stream_arn`, `audit_log_delivery_stream_name` | Audit store. The bucket id is what `README.d/14-teardown.md` exports before destroy; the stream ARN is what the proxy's `firehose:PutRecord` grant targets. Nothing writes to either until the proxy is deployed, which requires populating its configuration secret |
| `guardrail_id`, `guardrail_arn`, `guardrail_effective_version` | Content safety. `guardrail_arn` is the base ARN an IAM policy grants `bedrock:ApplyGuardrail` on; `guardrail_effective_version` is the value a caller passes as a request parameter |
| `litellm_config_secret_arn`, `litellm_config_secret_name` | The proxy's configuration secret. Provisional and empty — populate it with `aws secretsmanager put-secret-value` before the Fargate service starts |
| `knowledge_base_generation_model_arn` | Generation model resolved from `knowledge_base_evaluation_model_id`. Shared by the evaluate Lambda and the proxy so both call `RetrieveAndGenerate` against the same model; a proxy generating with a different one would invalidate the evaluation baseline |
| `litellm_alb_dns_name`, `litellm_alb_zone_id` | The proxy's internal ALB. Resolvable only from inside the VPC; the zone id is for a Route 53 alias record |
| `litellm_service_name` | Target for `aws ecs update-service --force-new-deployment`, which is how you roll the task after a new secret version |
| `litellm_security_group_id`, `litellm_alb_security_group_id` | Task SG and ALB SG. The second is the group to add ingress to when making the proxy reachable |
| `private_zone_id`, `private_zone_name`, `llm_fqdn` | DNS; `llm_fqdn` is computed, no record is created by the module |
| `nat_eip`, `nat_eip_allocation_id` | Declared in `eip.tf`, not `outputs.tf` |
| `operator_security_group_id` | Declared in `sg_operator.tf`, not `outputs.tf`. Egress-only SG for a CloudShell VPC session; attach it, then grant it ALB ingress via `litellm_alb_ingress_security_group_ids` |

Every identifier an operator needs for day-to-day work is re-exported at the
root, so no operational task in this document requires `tofu state show`. The
`rag_pipeline` module additionally exports `start_pipeline_lambda_name` and
`sqs_queue_arn`; those two are not re-exported, so read them from state:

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

## Plan-time validators

Six `terraform_data` resources turn configuration mistakes into preconditions
rather than apply-time failures. Their messages are the fastest way to identify
what you got wrong:

| Resource | Enforces |
|---|---|
| `validate_db_subnets` (`modules/vpc`) | At least 2 AZs and 2 `private_db_subnets` when database subnets are enabled |
| `validate_vpc_endpoints` (`modules/vpc-endpoints`) | Known override keys, gateway endpoints have route tables, interface endpoints have subnets, no `private_dns` on a gateway, valid type |
| `validate_vpc_endpoints_sg` (`modules/platform/vpc-endpoints-sg`) | No duplicate source SG ids; port in 1-65535 |
| `validate_vector_dimension` (Aurora) | Model present in the dimension catalogue; chosen width is one the model can emit; width within 1-2000 |
| `validate_data_source_config` (Aurora) | `create_data_source = true` implies `data_source_bucket_arn` is set |
| `validate_golden_dataset_separation` (`modules/rag-pipeline`) | The golden dataset URI must not fall inside the ingestion bucket and prefix |

The last entry deserves explanation, because an earlier version of this stack
had no such guard and it is easy to violate by accident.

`inclusion_prefixes` on the data source is an allow-list with no deny form. So
if `golden_dataset_s3_uri` points into the documents bucket *and*
`ingestion_prefix` covers that path (or is empty, meaning the whole bucket),
the reference answers get embedded into `bedrock_kb` and become retrievable.
Every evaluation then scores the pipeline against text it was allowed to
retrieve — plausible-looking numbers measuring nothing.

The guard rejects that combination at plan time. It only applies when both
paths are in the same bucket; a dataset in a separate bucket is unreachable
by construction and needs no prefix discipline.

## Critical constraints

Most of these exist to keep a value plan-time-known. Changing one turns a clear
error into a confusing one.

1. **The NAT EIP is always created.** `count = 1` unconditionally so
   `aws_eip.nat[0]` is always valid, even with the NAT disabled. Making it
   conditional requires guarding `main.tf` with `try()`.
2. **`main.tf` always sets `reuse_nat_ips = true`** and feeds either
   `external_nat_ip_ids` or the managed EIP, so toggling that variable shows a
   NAT change on plan.
3. **`single_nat_gateway` and `one_nat_gateway_per_az` are mutually exclusive**,
   enforced in `variables.tf`.
4. **`external_nat_ip_ids` is validated against `length(var.azs)`**, not the
   truncated AZ list, so it is stricter than the real NAT count when `az_count`
   truncates.
5. **`asg_desired_capacity` is ignored after creation** via `ignore_changes`.
   Scale through the ASG API, not by editing the variable.
6. **`asg_instance_types[0]` selects the userdata script.** Reordering can
   silently switch a vLLM deployment between CUDA and Neuron.
7. **AMI architecture and instance types must agree.** Defaults are Graviton
   with arm64. `inf2` instances are x86_64, so that path needs
   `asg_instance_types`, `ami_architecture` and `ami_name_filter` changed
   together.
8. **`min_size`, `max_size` and `key_name` are not exposed.** The ASG runs 0 to
   2 with no key pair.
9. **IMDS is required with hop limit 2.** Narrowing the hop limit breaks the
   in-container ECR credential path.
10. **Userdata ETags are content hashes of the rendered script.** They derive
    from `local.userdata_rendered`, so editing a script produces an in-place
    update on the `aws_s3_object`.
11. **Running instances never re-run userdata.** The ASG tracks
    `latest_version`, so changes affect only later launches.
12. **`create_data_source` gates the data source, not the bucket ARN**, because
    a sibling-module bucket ARN is unknown at plan time and `count` rejects
    unknowns. The root passes a literal `true`.
13. **`vector_dimension` must match what the model emits.** Knowledge Bases does
    not pass the `dimensions` parameter, so Titan v2 always ingests at 1024.
    The HNSW index caps the column at 2000.
14. **`engine_version` must stay a string.** The instance reads it from the
    variable, not the computed cluster attribute, to avoid an inconsistent
    final plan.
15. **Editing the `init_db_schema` SQL does not re-run it.** Bump
    `schema_version` (currently 3) on every SQL change. Version 3 added the
    `document_name` column that Bedrock writes without declaring it in
    `field_mapping`.
16. **The Bedrock role needs `rds:DescribeDBClusters` and
    `rds:DescribeDBInstances`**, not just Data API writes, or
    `CreateKnowledgeBase` fails validation.
17. **The documents bucket stays outside the Aurora module.** Documents survive
    cluster rebuilds; vectors are recomputable.
18. **The Route 53 IAM policy is conditional.** It is created only when
    `enable_route53_update_policy` is true, which the root derives from
    `zone_name != null` rather than from `zone_arn`, so a replacement of the
    zone does not make the count unknown. With no private zone configured the
    instance has no permission to write a record, which is the correct
    behaviour.
19. **The ASL template ends in `.tftpl`, not `.json`.** `templatefile()` does
    not care about the extension, but JSON linters do — the `${...}`
    interpolation sites are not valid JSON until rendered. Renaming the file
    requires updating the `templatefile()` path in
    `modules/rag-pipeline/main.tf`.
20. **`ingestion_prefix` defaults to empty, not `/`.** S3 object keys never
    begin with a leading slash, so a `/` default would silence the EventBridge
    rule entirely. Supply the prefix as a plain string (`documents/`), not
    `/documents/`.
21. **`ingestion_prefix` governs both the trigger and the data-source scope.**
    A mismatch in either direction is silent: an object inside the synced
    scope but outside the trigger prefix is ingested only when something else
    triggers a run; an object inside the trigger prefix but outside the synced
    scope starts a job that finds nothing. Both derive from the same root
    variable so they cannot drift by configuration alone.
22. **SQS and Step Functions have different failure semantics.** The start
    Lambda fails as a unit on `start_execution` exceptions and SQS redelivers
    the batch up to `maxReceiveCount = 3` before parking messages in the DLQ.
    A malformed record inside the batch is silently skipped (not retried). A
    failure hidden inside the state machine — `StartIngestionJob`,
    `RetrieveAndGenerate`, evaluate Lambda — fails the execution, not the
    queue; look at Step Functions, not the DLQ.
23. **A `ConflictException` is not a failure.** Bedrock permits one
    concurrent ingestion job per data source. The state machine adopts the
    running job and polls it, or re-attempts the start if the lock holder has
    already finished. Do not interpret an adopted execution as a failed one;
    the pass markers are `InitAdoptCount` and `AdoptRunningJob` in the
    execution history, not the absence of `ConflictException`.
24. **The adopted job's ID is what `RunEvaluation` records.** On the adoption
    path, `RunEvaluation` receives the adopted job's ID, not this execution's.
    A colliding pair of executions therefore both reach `RunEvaluation` and
    both write a report for the same ingestion job. That is deliberate — the
    report is the only artefact confirming the corpus was evaluated — and the
    two reports differ only by model non-determinism.
25. **The discovery Lambda must be invoked, not read.** `FindRunningIngestionJob`
    expects the `lambda:invoke` wrapper, so every downstream state reads
    `$.running.Payload.*` rather than `$.running.*`. This was verified against
    a live ingest and is why `lambda:InvokeFunction` is scoped to both the
    evaluation and discovery functions on the state-machine role.
26. **The golden dataset IAM is object-scoped.** `s3:GetObject` is granted on
    the exact object derived from `golden_dataset_s3_uri`; changing the URI
    changes the granted resource. A typo in the bucket part produces a plan
    against the wrong object and an `AccessDenied` at evaluation time.
27. **The golden dataset must lie outside the ingestion scope** when both live
    in the documents bucket. `validate_golden_dataset_separation` in
    `modules/rag-pipeline` rejects the combination at plan time; the reason is
    that embedded reference answers become retrievable and turn the evaluation
    into a self-fulfilling benchmark.
28. **The evaluation model accepts three forms.** A bare foundation-model ID, a
    cross-region inference-profile ID prefixed `us.`/`eu.`/`apac.`/`us-gov.`,
    or a full ARN. The IAM policy covers all three; if RetrieveAndGenerate
    fails with `AccessDenied`, switch to the `apac.` form or the full ARN —
    `amazon.nova-lite-v1:0` on its own is not invocable on-demand in
    ap-northeast-2.
29. **A `min_acus` of 0 auto-pauses the cluster but is not instantaneous.**
    `MinCapacity: 0` alone is not enough: it needs a supported
    `seconds_until_auto_pause` window (`MinCapacity = 0` is the only case in
    which Aurora accepts the argument) and an engine version AWS supports for
    scale-to-zero. Acceptance at apply is not evidence of pausing; check
    `aws rds describe-db-clusters` after ~10 minutes idle.
30. **The evaluation Lambda timeout is 900 s — the Lambda maximum.** Rough
    budget: ~150 questions at 5 s each including cold start, or ~300 at 3 s
    each. Growing the golden dataset past this needs a batching orchestrator,
    not a longer timeout.

## ECR pull-through cache

| Rule | Prefix | Upstream | Credential |
|---|---|---|---|
| Docker Hub | docker-hub | registry-1.docker.io | Secrets Manager |
| GHCR | ghcr | ghcr.io | Secrets Manager |
| ECR Public | ecr-public | public.ecr.aws | none |

Secrets are named `ecr-pullthroughcache/<prefix>` with a policy granting
`ecr.amazonaws.com` `GetSecretValue`, and each rule depends on its policy and
secret version. That ordering is load-bearing: without it the rule can validate
the credential before the policy exists and fail intermittently on a first
apply.

Operational notes:

- Secret names are not environment-scoped. Two deployments in the same account
  and region collide.
- `secret_recovery_window_in_days` defaults to 0, so `tofu destroy`
  force-deletes the secret and the name is immediately reusable. A non-zero
  value (AWS accepts 7-30) trades that for a deletion safety net but blocks
  an immediate re-apply with "scheduled for deletion" until you force-delete
  or wait.
- Rotating a password writes a new secret version; no rule recreation needed.

## Database schema

~~~text
bedrock_integration.bedrock_kb
  id uuid primary key,
  chunk text not null,
  vector vector(n) not null,
  metadata jsonb,
  document_name text

  bedrock_kb_vector_hnsw_idx   HNSW, vector_cosine_ops, m=16, ef_construction=64
  bedrock_kb_metadata_idx      GIN on metadata
  bedrock_kb_chunk_tsv_idx     GIN on to_tsvector('simple', chunk)
~~~

The tsvector index is mandatory: the RDS backend rejects a table with an
unindexed text column. The `simple` configuration is deliberate, since it
applies no stemming and no stop-word removal, so identifiers survive. It is part
of the index expression, so switching to `english` later needs a drop and
recreate plus a `schema_version` bump, because `IF NOT EXISTS` keys on the index
name only.

The `ALTER COLUMN ... TYPE vector(n)` statement is a deliberate re-assertion: a
no-op when the width matches, an error when it does not, since pgvector has no
cast between dimensions. That makes an unmigrated change fail here rather than
on every ingest.

`document_name` is not part of the field mapping the knowledge base declares —
that block has four slots and this is not one of them. Bedrock populates it
from the source object's key regardless, and pgvector rejected every insert
with `SQLState: 42703` until the column existed. The schema-add was
`schema_version = 3`. The same column is what `location.s3Location.uri` in a
Retrieve response is built from, so it is not cosmetic. The `metadata` column
holds the sidecar fields (typically `sourceUrl`), not the identity, which is
why a "count distinct documents" query must read `document_name`.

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

## Teardown

Destroy is the last resort, not the only option. If the goal is to stop paying
rather than to remove the deployment, the staged idle profiles in
`README.d/15-idle-and-restore.md` take the running cost from about $350/month
to about $25/month while keeping every durable artefact and every restore path
intact. Running is a superset of that document's Tier 1.

~~~bash
tofu destroy -var-file=dev.tfvars
~~~

**There is no final snapshot.** `aws_rds_cluster.rag_db` sets
`skip_final_snapshot = true` unconditionally and no variable overrides it,
so the vector store is gone after destroy. The documents bucket and
evaluation-results bucket are also destroyed — export their contents first
if the corpus or the evaluation history matters, because re-ingest can only
recover from re-uploaded documents.

Both bucket names are root outputs (see `README.d/09-outputs-and-security.md`),
so the export is one command each rather than a `tofu state show` pipeline:

~~~bash
DOCS_BUCKET=$(tofu output -raw documents_bucket_id)
RESULTS_BUCKET=$(tofu output -raw evaluation_results_bucket_id)

aws s3 sync "s3://$DOCS_BUCKET/"                       ./documents/
aws s3 sync "s3://$RESULTS_BUCKET/evaluation-results/" ./evaluation-results/
~~~

The six S3 buckets (userdata, model cache, state backup, documents,
evaluation results, audit log) do not set `force_destroy = true`, so a
non-empty bucket causes destroy to fail with a clear error rather than being
silently emptied — a final guard against the export above being skipped by
mistake.

Once the LLM proxy starts producing records (see `README.d/13-operations.md`),
the audit bucket becomes compliance-sensitive: emptying it does not merely
lose audit records, it removes the retention trail. Export it explicitly
before destroy. The bucket id is a root output, alongside the other two:

~~~bash
AUDIT_BUCKET=$(tofu output -raw audit_log_bucket_id)
aws s3 sync "s3://$AUDIT_BUCKET/" ./audit-log/
~~~

The persistent NAT EIP is released on destroy despite being stable across
applies. The pull-through secrets are force-deleted by default
(`secret_recovery_window_in_days = 0`), so a re-apply in the same account and
region succeeds immediately; raising that variable trades the immediate
reuse for a deletion safety net.

The ingest + evaluate pipeline destroys with the rest of the stack. SQS,
the DLQ and CloudWatch log groups all go with it; Step Functions executions
in progress at the time of destroy are terminated.

## Idling and restoring

A default deployment runs at roughly **$350/month**, and around three quarters
of that is in two line items that have nothing to do with traffic: the
interface endpoint fleet and the internal ALB. Both bill for existing, not for
being used.

There are three progressively deeper idle states below. Each trades restore
time for cost, and none of them touches the durable artefacts: the documents,
evaluation-results and audit buckets, the Terraform state, and the contents of
Secrets Manager all survive every tier, including the full destroy described in
`README.d/14-teardown.md`.

Read the table, then take the shallowest tier that gets you under the target.

### What costs what

Approximate, at the unit rates shown so the arithmetic can be re-derived
against current pricing for `aws_region`. Prices move, and a decision on the
last few dollars needs a current number rather than this one.

| Resource | Unit rate | Monthly at defaults |
|---|---|---|
| Interface VPC endpoints | $0.01 per endpoint-AZ-hour | **~$175–197** (8–9 × 3 AZs × $0.01 × 730) |
| NAT gateway | $0.045/hour | ~$33 |
| Internal ALB | $0.0225/hour | ~$16 |
| Aurora Serverless v2 | $0.12 per ACU-hour | ~$44 at `min_acus = 0.5` |
| Spot ASG, one instance | varies by type and Spot price | ~$30–60 |
| Fargate, two tasks | $0.02048/hour each | ~$30 |
| Elastic IP, unattached | $0.005/hour | $3.60 |
| Secrets Manager, three secrets | $0.40 per secret | $1.20 |
| S3 / ECR / CloudWatch storage | per GB-month | a few dollars |

Nine interface endpoints are on by default. A region that does not publish
`bedrock_agent_runtime` — ap-southeast-4 is one — runs at eight, which is why
the range above is $175–197 rather than a single figure.

The S3 endpoint is a **Gateway** endpoint: it attaches to route tables rather
than subnets and bills nothing. It is never worth idling.

### Tier 1 — compute off

Saves roughly **$110/month**. Restore is two CLI calls and about two minutes.

The ASG and the ECS service both ignore `desired_count` after creation, so
neither is controlled through Terraform and neither produces a plan diff when
scaled by hand.

~~~bash
P=myapp-dev   # <project>-<environment>

# Proxy first, so nothing is forwarding while the model disappears.
aws ecs update-service \
  --cluster "$P-litellm-cluster" \
  --service "$P-litellm-service" \
  --desired-count 0

# Then the inference instances.
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name "$P-spot-asg" \
  --desired-capacity 0

# And the cluster, via tfvars rather than the API: this one is declarative.
#   aurora_postgres_min_acus = 0
tofu apply -var-file=dev.tfvars
~~~

`min_acus = 0` enables auto-pause. The cluster stops billing for compute after
`aurora_postgres_seconds_until_auto_pause` (default 300 s) with no connections
— it does not stop instantly, and the setting is silently not honoured if the
engine version does not support scale-to-zero. Confirm with
`aws rds describe-db-clusters` after ten minutes idle rather than assuming it
from the apply.

**Restore, in this order:**

~~~bash
P=myapp-dev

# 1. Instances up first. The proxy's readiness probe checks upstream
#    connectivity, so a proxy started first is marked unhealthy by the target
#    group and rolled back by the circuit breaker before vLLM is ready.
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name "$P-spot-asg" \
  --desired-capacity 1

# 2. Wait for the model endpoint, not just the instance.
until curl -sf "http://$(tofu output -raw llm_fqdn):8000/v1/models" >/dev/null; do
  sleep 15
done

# 3. Now the proxy.
aws ecs update-service \
  --cluster "$P-litellm-cluster" \
  --service "$P-litellm-service" \
  --desired-count 2
~~~

Aurora resumes on the first connection, so there is no third step unless you
also raised `min_acus`; that is a tfvars edit and an apply.

### Tier 2 — endpoint fleet off

Adds roughly **$175/month** of saving on top of Tier 1. Restore is one apply
plus a few minutes for the endpoints to provision and their ENIs to register.

~~~hcl
# In dev.tfvars, on top of the Tier 1 changes.

# The whole map, not just the changed keys. var.vpc_endpoints is replaced
# wholesale rather than merged, so a partial map silently re-enables everything
# it does not mention. Leaving only s3 (Gateway, free) keeps every S3 read
# working; nothing else is in use while the stack is at rest.
vpc_endpoints = {
  bedrock_agent_runtime = false   # also required in ap-southeast-4 where running
  bedrock_runtime       = false
  ecr_api               = false
  ecr_dkr               = false
  ssm                   = false
  ssmmessages           = false
  logs                  = false
  secretsmanager        = false
  kinesis_firehose      = false
}

# Nothing should be able to wake the pipeline while it is idled. Without this,
# a single upload to the documents bucket starts a Step Functions execution
# that then runs with no endpoints and no `logs` endpoint to record the
# failure.
enable_documents_bucket_s3_trigger = false
~~~

**Before applying**, check nothing is mid-flight:

~~~bash
aws stepfunctions list-executions \
  --state-machine-arn "$(tofu output -raw rag_pipeline_state_machine_arn)" \
  --status-filter RUNNING
~~~

An execution caught by the endpoint removal falls back to NAT and mostly
succeeds, but it is tidier to let it finish.

Two capabilities are lost while idled, both by design: Session Manager cannot
reach an instance (there are none, and `ssm`/`ssmmessages` are off), and any
Lambda invocation goes unlogged because the `logs` endpoint is disabled rather
than merely unused.

**Restore:** the reverse. Endpoints first, because the ASG boot pulls images
through `ecr_api`/`ecr_dkr` and reads userdata from S3; with those endpoints
absent the boot still works but falls back to NAT, which is both slower and
exactly the traffic the endpoints exist to avoid.

~~~hcl
vpc_endpoints = { bedrock_agent_runtime = false }   # ap-southeast-4
enable_documents_bucket_s3_trigger = true
~~~

~~~bash
tofu apply -var-file=dev.tfvars
# then the Tier 1 restore sequence
~~~

### Tier 3 — NAT off

Adds about **$29/month net** ($33 saved, $3.60 for the retained address).
Restore is one apply.

~~~hcl
enable_nat_gateway = false
~~~

The Elastic IP survives on purpose — `eip.tf` creates it unconditionally and
`main.tf` keeps `reuse_nat_ips = true` — because a changing egress address is
the one thing this stack is built to avoid. An unattached EIP bills a little;
that is the price of a stable address.

At this point nothing in the VPC has any egress at all: no NAT, no interface
endpoints. That is fine at rest and deliberate, but it means an instance is
unreachable for debugging without re-enabling NAT or the SSM endpoints first.

### What is left, and why

At Tier 3 the floor is about **$25/month**: the ALB, the EIP, the secrets and
the stored objects.

**There is no way to pause the ALB.** It bills for existing, and the only way
to stop paying is to destroy it. That means destroying
`module.litellm_gateway` — but that module's security group is referenced by
`module.vpc_endpoints_sg`, so a targeted destroy has to name both plus
`module.vpc_endpoints`, and the endpoint SG ends up holding rules that point at
a group that no longer exists. For $16/month it is not worth the state surgery
unless the deployment is dormant for months; below that threshold, leave it.

The same reasoning applies to the other near-zero items. The configuration
secret costs $0.40/month and holds the only copy of the proxy's master key; the
guardrail versions cost nothing and deleting them would break any caller pinned
to a version. Neither is worth touching.

### Verifying a restore

~~~bash
P=myapp-dev

# 1. The ASG has an instance and it reached InService.
aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names "$P-spot-asg" \
  --query 'AutoScalingGroups[0].Instances[].[InstanceId,LifecycleState,HealthStatus]' \
  --output table

# 2. The model endpoint answers. This is the dependency the proxy waits on.
curl -s "http://$(tofu output -raw llm_fqdn):8000/v1/models"

# 3. The proxy answers, and its config survived (an empty answer array here
#    means the config was not loaded, not that the proxy is down).
curl -s "http://$(tofu output -raw litellm_alb_dns_name)/v1/models" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY"

# 4. The pipeline still works end to end.
KB_ID=$(tofu output -raw knowledge_base_id) \
DS_ID=$(tofu output -raw knowledge_base_data_source_id) \
RESULTS_BUCKET=$(tofu output -raw evaluation_results_bucket_id) \
GOLDEN_DATASET_URI=s3://.../aws_rag_golden_dataset.jsonl \
./scripts/verify_ingestion.sh
~~~

### Pitfalls worth knowing

- **`tofu plan` should be empty at each tier once applied.** A non-empty plan
  after scaling the ASG by hand is expected if `asg_desired_capacity` in tfvars
  disagrees with reality — but it is ignored, so a diff there means something
  else changed.
- **Queued messages outlive the idle.** With the trigger disabled no new
  messages arrive, and the event source mapping is disabled, so anything
  already in `ingestion_events` simply sits until restore. It is polled only
  when the mapping is re-enabled, and the main queue retains for 24 hours.
- **Auto-pause is not guaranteed by the setting.** It depends on the engine
  version. An engine without scale-to-zero accepts `min_acus = 0` and never
  pauses, which reads as "idle but still billing $44".
- **Spot capacity is not reserved.** A Tier 1 restore re-acquires Spot, and the
  requested types may be unavailable in the AZs offered at that moment. The ASG
  retries, but a restore can take longer than two minutes for reasons that have
  nothing to do with this stack.
- **Tier 2 disables the endpoint that logs failures.** If you are idling to
  investigate a problem, fix it first or keep `logs = true`.

