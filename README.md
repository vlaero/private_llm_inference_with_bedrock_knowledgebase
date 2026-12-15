# Private LLM inference with a RAG knowledge base and content safety on AWS

> Assembled by `README.build.sh` from `README.d/`. Edit the parts, not
> `README.md`.

OpenTofu/Terraform stack for a private LLM environment in three tiers: a
Spot-backed GPU or Inferentia2 Auto Scaling group serving **vLLM** or
**Ollama**, an **Aurora PostgreSQL + pgvector** cluster fronted by an **Amazon
Bedrock Knowledge Base**, and a **LiteLLM proxy** on Fargate fronting both.

The proxy is the only ingress for application traffic, and it is where the
three subsystems meet: prompts on the dispatched route pass the **Bedrock
guardrail** before being forwarded and the reply passes it again before being
returned, the `local-grounded` route retrieves from the knowledge base before
generating on the instance, and every request produces one **Firehose** audit
record.

There is no public ingress to the application tier. Images arrive through an
**ECR pull-through cache**, AWS service traffic goes over **VPC endpoints**, and
the model endpoint is published in a **private Route 53 zone**.

## Start here

The project is mostly about one claim: that the proxy is a single control point
for safety, retrieval and audit, and that the claim is *measured* rather than
declared. Every control has a script that fails if the control exists only in
configuration.

| If you have | Read |
|---|---|
| 30 seconds | the diagram in [The RAG data path](#the-rag-data-path), and the module table in [What this deploys](#what-this-deploys) |
| 5 minutes | [Guardrail application](#guardrail-application) — four wrong theories eliminated by measurement before the right one — and [What the guardrail does and does not cover](#what-the-guardrail-does-and-does-not-cover) |
| 30 minutes | [Architecture](#architecture), then [Data residency and choosing the evaluation model](#data-residency-and-choosing-the-evaluation-model) |
| Longer | `README.d/` in order. Each part stands alone; `README.md` is assembled from them by `README.build.sh` |

Four scripts assert behaviour rather than presence. None of them is a smoke
test: each fails if the control it names is declared and not running.

~~~bash
./scripts/verify-guardrail.sh           # prompt-side filtering fires
./scripts/verify-guardrail-output.sh    # response-side filtering fires
./scripts/verify-audit.sh               # a request reaches the audit bucket
./scripts/verify_ingestion.sh           # the RAG chain works end to end
~~~

Three more measure behaviour the docs previously described from reasoning
rather than observation. Two reversed a claim when they were run; the third
converted a documented hypothesis into a finding:

~~~bash
./scripts/verify-audit-blocking.sh        # AUDIT_WRITE_MODE=blocking does NOT fail the request
./scripts/verify-audit-passthrough.sh     # the pass-through IS audited, contrary to the earlier guess
./scripts/verify-guardrail-passthrough.sh # the pass-through is NOT guardrail-filtered
~~~

One more reads two evaluation reports and records which is the regression
baseline, after refusing to compare across a change in the conditions it
checks:

~~~bash
./scripts/compare_evaluations.sh --show-baselines
~~~

## Design goals

This stack is deliberately narrower than a full “chat with your docs” demo. The
goals that shaped the design are:

- **Private by default.** No public ingress. Access is via a private Route 53
  zone and Session Manager, and the one load balancer in the stack — the
  proxy's — is internal and carries no ingress until the deployment supplies
  one.
- **One place where safety and audit are enforced.** The inference tier accepts
  traffic only from the proxy, so the guardrail and the audit write sit on the
  only path to the model. Everything `README.d/03-architecture.md` says about
  prompt-and-response filtering and retained records is a property of the
  network rather than of a well-behaved client.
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
- A content-safety and audit path: a Bedrock guardrail module configured with
  both input and output filters, applied by the proxy on the prompt path and on
  the response path — `scripts/verify-guardrail-output.sh` exercises both, with
  the output half blocking violent text and passing benign text — plus a
  Firehose-to-S3 audit-log module retaining one prompt/response record per
  request
- Operational tooling: root outputs for every day-to-day identifier, a
  read-only verification script, and documented re-evaluate / DLQ replay paths

## Status

Networking, Knowledge Base, ingestion orchestration (including concurrent-job
adoption), and results writing are operable as documented. The scoring
function is deliberately minimal (token overlap, exact match and reference
containment) so the pipeline contract can stabilise before richer evaluation
metrics are added. Regional
endpoint availability is called out where it affects default behaviour
(notably `bedrock-agent-runtime` in ap-southeast-4).

An evaluation **baseline** is recorded — one pointer per dataset kind
(`in_corpus`, `out_of_corpus`) under `evaluation-baselines/` in the
evaluation-results bucket, set 2026-12-15 from the first pair of reports
carrying `metadata.ingestion_job`. View it with
`./scripts/compare_evaluations.sh --show-baselines`, compare a new report
against it with `--against-baseline <report>`, and re-baseline with
`--set-baseline <report>`. The reference reports, the conditions each was
recorded under, and the comparability checks that guard a comparison are in
[Comparing reports and recording a baseline](#comparing-reports-and-recording-a-baseline).

The guardrail module publishes an immutable version and the proxy applies it on
both the prompt path and the response path. `scripts/verify-guardrail.sh` proves
the request half: a benign prompt is answered, and a prompt-injection attempt is
blocked with a full assessment. `scripts/verify-guardrail-output.sh` proves the
response half in two independent parts — the guardrail's own output filters
block violent text and pass benign text when called directly, and a request
whose reply would trip them is intercepted by the proxy rather than returned.

The audit-log module is the proxy's sink, written by a Python `CustomLogger`
injected through the task definition rather than baked into an image.
`scripts/verify-audit.sh` proves delivery: a marked request appears under
`records/` after the Firehose buffer flushes, as one JSON object carrying
prompt, response, usage and latency.

A **failed** delivery does not reach the caller, in either mode.
`scripts/verify-audit-blocking.sh` measured this by denying
`firehose:PutRecord` and sending a request: it returned HTTP 200 while the
record was dropped. LiteLLM dispatches success callbacks as background tasks,
so `audit_write_mode = "blocking"` does not do what its name suggests.

Because of that, two alarms detect a loss:

- **Producer-side** — a metric filter over the task log watches the callback's
  `firehose_audit: record dropped` line. This catches the case the blocking
  test produced: the record never reached Firehose, so no Firehose metric
  moved at all.
- **Delivery-side** — an alarm on `AWS/Firehose` `DeliveryToS3.Success` catches
  a record Firehose accepted and could not put to S3.

Both are created with no subscribers by default, so they are visible in
`describe-alarms` without any notification plumbing. Three ways to be
notified: `create_alarm_topic = true` creates a topic the stack wires every
alarm to (add `alarm_email_subscriptions` for email, noting that AWS requires
the recipient to confirm before anything is delivered),
`audit_alarm_sns_topic_arns` points at a topic you already operate, or leave
both alone and read the alarms.

The LiteLLM gateway is provisioned end to end — two IAM roles, an internal ALB,
a Fargate task definition and the service that runs it — behind a configuration
secret created empty.

**That secret makes the first apply a two-phase operation**, and an earlier
revision of this paragraph described it wrongly as "`put-secret-value` is a
prerequisite of the first apply". It cannot be: the secret does not exist until
an apply creates it. What actually happens is:

~~~bash
tofu apply -target=module.litellm_config_secret

aws secretsmanager put-secret-value \
  --secret-id "$(tofu output -raw litellm_config_secret_name)" \
  --secret-string file://litellm-config.yaml

tofu apply
~~~

Without the targeted first step the gateway module's
`data.aws_secretsmanager_secret_version` is deferred to apply because the
secret ARN is unknown at plan. The secret is then created without a version,
and the read fails with `can't find the specified secret value for staging
label: AWSCURRENT`. The secret exists by that point, so a `put-secret-value`
and a re-apply recover — but the first apply reports a failure that names
neither the secret nor this ordering.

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
| Content safety | `modules/aws_bedrock_guardrail` | Input/output guardrail: content filters, denied topics, PII and regexes, banned words; publishes an immutable version. Applied by the LLM proxy on `pre_call` and `post_call`. `scripts/verify-guardrail.sh` proves the prompt-side hook fires, and `scripts/verify-guardrail-output.sh` proves the response-side one does |
| Audit log | `modules/platform/audit-log` | Firehose delivery stream plus versioned, retention-controlled S3 bucket for sanitised prompt/response records. The proxy writes one record per request through a Python callback; `scripts/verify-audit.sh` proves delivery rather than assuming it |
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
`ingestion_prefix` (empty by default, meaning the whole bucket). The
`corpus/` directory holds the one tracked fixture, `zx9000.txt`, plus the
sidecar your upload needs; the Well-Architected PDFs are not tracked and a
reader supplies their own corpus. See [Repository layout](#repository-layout)
for what is checked in. An EventBridge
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
  Task -->|"ApplyGuardrail (prompt + response)"| Guardrail
  %% Retrieve, not RetrieveAndGenerate, and only for the local-grounded model
  %% entry. LiteLLM's vector store registry calls the knowledge base's
  %% Retrieve, prepends the chunks, then dispatches to the self-hosted model,
  %% so generation stays on the GPU. See "Knowledge-base retrieval" in
  %% README.d/03-architecture.md. A request to `local` never takes this edge.
  Task -->|"Retrieve (via VPCE)"| KB
  %% PutRecord, singular -- not PutRecordBatch. The callback emits one object
  %% per call and appends its own trailing newline; the batch form inserts
  %% separators BETWEEN records, so switching would not change the delivered
  %% shape. See the Audit log section in README.d/13-operations.md.
  Task -->|"PutRecord"| Firehose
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

The **producer is the LLM proxy described below**, via a small Python callback
rather than configuration. LiteLLM has no built-in Firehose sink, so
`modules/workloads/litellm-gateway/audit/firehose_audit.py` registers itself as
a `CustomLogger` and writes one record per request with `PutRecord`. The task
role's grant is scoped to this one stream and nothing else.

The module reaches the container without a custom image. The repository has no
image-build pipeline, and `container_image` is a pull-through-cache URL that a
derived image would move out from under the execution role's ECR grants.
Instead, Terraform reads the file, base64-encodes it into the task definition's
command, and the entrypoint wrapper — which already writes the config to
`/tmp` — writes this alongside it and sets `PYTHONPATH=/tmp`. LiteLLM resolves
`litellm_settings.callbacks: ["firehose_audit.firehose_audit_instance"]` from
that path.

Every request that takes model dispatch is run through `module.guardrail` on
the way in and on the way out — both hooks are emitted by default. The
agent-runtime pass-through is the exception: requests through it are recorded
(measured) but never filtered (also measured), so a record for that route may
hold content the guardrail never saw. The audit record is written from the
post-call success hook regardless, so it holds what the model actually saw and
returned, after the prompt-side guardrail permitted it — not redacted content.
A prompt the guardrail blocks never reaches the model and therefore never
reaches the callback, so rejected attempts are absent by design rather than by
omission.

Two honest limits:

- **Delivery failures do not reach the caller.** This is measured, not
  assumed. `scripts/verify-audit-blocking.sh` injects an explicit `Deny` on
  `firehose:PutRecord` as a separate inline policy (invisible to Terraform, so
  no plan drift), sends one request, and removes the policy again. The request
  returned HTTP 200 with the Deny in place: LiteLLM dispatches success
  callbacks as background tasks, so the re-raise from `_on_failure()` is
  discarded and the record is lost silently.

  `AUDIT_WRITE_MODE` therefore selects between two ways of recording a drop,
  not between failing closed and failing open. Both modes print
  `firehose_audit: record dropped` before `blocking` re-raises, so the log line
  is identical either way and the setting changes nothing observable.

  Detection is therefore out of band, in two places, because a record can be
  lost in two places. `modules/workloads/litellm-gateway/audit-alarms.tf`
  builds a CloudWatch Logs metric filter over that log line and alarms on any
  occurrence — this is the case the blocking test actually produced, where the
  record never reached Firehose and no Firehose metric moved.
  `modules/platform/audit-log` alarms on `AWS/Firehose`
  `DeliveryToS3.Success` for a record Firehose accepted and could not deliver.
  Neither covers "the proxy stopped serving", where no requests means no
  records and both metrics stay healthy.
- **The import is internal to the image.** `from litellm.integrations.custom_logger
  import CustomLogger` is not a public contract. If a future tag renames it the
  proxy fails at startup — visible, circuit-broken, not silent — and the remedy
  is pinning `litellm_image_tag`.

The stream is configured as **Direct Put**, not Kinesis Streams, because the
producer is a single Fargate task pushing a few records per request. A stream
buffer would add a shard minimum and a second IAM grant for no throughput gain
at this volume. There is deliberately no transformation Lambda in the delivery
path: attaching one would put a second function between PutRecord and the
bucket, and a failure there lands in the error prefix *after* Firehose has
acknowledged the record — the producer would see success while the record
quietly accumulated as failed.

`audit_write_mode` defaults to `"blocking"`, whose name suggests a rejected
record fails the request. It does not — see the limit above — so the naming
records an intent the image does not implement.

That weakens, but does not remove, the case for `kinesis_firehose` being
default-on. The endpoint no longer protects an availability guarantee, because
there is none to protect. It still keeps audit writes on the endpoint path
rather than NAT, which means one fewer hop at which a record can be lost — and
a lost record is now silent, which is precisely why the remaining reduction in
that risk is worth the endpoint's cost.

### LLM proxy

`modules/workloads/litellm-gateway` runs LiteLLM on Fargate behind an
internal ALB, in the private app subnets. It is the only component in the
stack that reaches four separate systems in a single request:

    client -> ALB :4000 -> LiteLLM task
                            |-> app tier, llm_port      self-hosted model
                            |-> bedrock-runtime         ApplyGuardrail
                            |-> bedrock-agent-runtime   Retrieve, local-grounded only
                            |-> kinesis-firehose        audit record
                            |-> ecr_api/dkr, logs, secretsmanager, s3

The `bedrock-agent-runtime` edge exists only for the `local-grounded` model
entry — see "Knowledge-base retrieval" below. A request to `local` does not
reach it.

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

### Guardrail application

`scripts/write-litellm-config.sh` puts the guardrail into the generated config
in two places, and the second is the one that matters:

- a top-level `guardrails:` block declaring the Bedrock guardrail against
  `module.guardrail`'s id and effective version, as two entries: one in
  `pre_call` mode and one in `post_call` mode;
- a `guardrails:` list on each model entry, naming both hooks.

A guardrail declared in the first without being referenced from the second is
**never invoked**. LiteLLM accepts that configuration without complaint, so the
proxy starts, serves traffic and applies no filtering — while the config
appears to configure it and the task role holds an unused grant. That is the
fail-open shape, and it is why the check below exists.

`scripts/verify-guardrail.sh` sends two prompts through the ALB. A benign
prompt must be answered and a prompt-injection attempt must return the
guardrail's blocked-input message. The first assertion is what catches a
guardrail that over-matches and blocks everything. Run it from inside the VPC
once the proxy is serving:

~~~bash
source litellm-master-key.env
./scripts/verify-guardrail.sh
~~~

If the injection is answered rather than blocked, the keys in the `guardrails:`
block do not match what the running image expects, and the request reached the
model unsanitised. The script prints the redeploy sequence, because the task
reads the secret only at start — a new secret version on its own changes
nothing.

**Both hooks are emitted by default.** `PRE_CALL_ONLY` defaults to `0` in
`scripts/write-litellm-config.sh`; setting it to `1` is now the opt-out.

It was `1` for several revisions because `post_call` failed on every benign
request. The cause was not the guardrail, and three plausible explanations were
wrong before the right one; the sequence that found it is recorded below,
because the same trap is easy to fall into again.

Only `pre_call` ran before the fix, which is why `pre_call` looked healthy and
`post_call` looked broken: the later hook is the one that sees the request
body's `api_key`.

The failure, which recurred after a benign prompt:

    {"error":{"message":"Bedrock guardrail request failed",
              "type":"permission_error","code":"403"}}

while an injection attempt was blocked at `pre_call` with a full assessment.
`SECTIONS=3 scripts/verify-guardrail-output.sh` reproduced this against a live
deployment: it confirmed the `post_call` entry reached the secret and then
failed on the first benign prompt, so the failure was measured rather than
inferred.

Two explanations have been eliminated. IAM is not the cause: `ApplyGuardrail`
and `GetGuardrail` both simulate as allowed, and a boto3
`apply_guardrail(source=OUTPUT)` under the task role returns `action=NONE`.
Client-side raising is not the cause either: the failure appears ~9 ms after
LiteLLM logs its request, and over an interface endpoint in the same region
that is an ordinary round trip, not a local exception. So the request reaches
AWS and comes back 403 with an error body carrying no `message` — which is
precisely the condition `_parse_bedrock_guardrail_error_response` falls back
to its generic text for.

A third explanation has now been eliminated by construction rather than by
argument. `scripts/probe-guardrail-signing.sh` signs the same URL and body with
two service names and sends both:

    bedrock          200  {"action":"NONE", ...}
    bedrock-runtime  403  {"message":"Credential should be scoped to correct
                             service: 'bedrock'. "}

Two things follow. The SigV4 credential scope for `ApplyGuardrail` is
`bedrock`, not `bedrock-runtime`, despite the host being
`bedrock-runtime.<region>.amazonaws.com` — so the request the hook should be
making is known to succeed under the task role's own credentials. And a wrong
service name returns 403 **with a message**, where LiteLLM's failure has none.
They are therefore not the same error, and correcting the signing name is not
the fix.

**The cause was found, and it was none of those.** LiteLLM's guardrail hook
chooses its auth path from the model's `api_key`:

~~~python
def bedrock_bearer_token(api_key: str | None) -> str | None:
    token: Final = api_key if api_key is not None else \
            get_secret_str("AWS_BEARER_TOKEN_BEDROCK")
    return token or None
~~~

Any non-empty string is passed through as a bearer token. The generated config
set `api_key: "unused"` on each model entry — the `openai/` provider wants *a*
key and vLLM ignores it — so every guardrail call on a dispatched request sent

    Authorization: Bearer unused

to `bedrock-runtime`. Bedrock rejects that with 403 and a body carrying no
`message`, which is precisely what the error parser renders as its generic
text. `scripts/probe-bedrock-bearer-token.sh` printed that source and called it
with five inputs: `'unused'` came back unchanged, `''` came back `None`.

The entries now carry `api_key: ""`, **and `OPENAI_API_KEY` is set on the task
definition**. Both are required, which the first attempt proved: empty alone
breaks the request path.

The OpenAI SDK treats a FALSY `api_key` as unset and falls back to the
environment variable, so with `api_key: ""` and no `OPENAI_API_KEY` every
request failed with

    AuthenticationError: The api_key client option must be set either by
    passing api_key to the client or by setting the OPENAI_API_KEY
    environment variable

measured with `scripts/verify-guardrail.sh`. The two values are split
deliberately, and they are not interchangeable:

    litellm_params.api_key: ""      the guardrail hook reads this and maps it
                                    to None, so the hook signs with SigV4
    OPENAI_API_KEY (ecs.tf)         the SDK reads this after the empty
                                    litellm_params value proves falsy

vLLM ignores both. Do NOT collapse them into one non-empty value in
`litellm_params`: that is `Bearer unused` again, and the guardrail hook is what
turns it into a header.

That also explains the `pre_call` / `post_call` asymmetry that nothing else
did. `pre_call` runs before the request body's `api_key` reaches the hook, so it
signed with SigV4 and worked. `post_call` runs afterwards, saw the placeholder,
and took the bearer branch — a mechanism that fails only on the later hook,
which is nearly indistinguishable from a broken hook.

**`PRE_CALL_ONLY=1` is still a real reduction, which is why it produces a
warning rather than being a silent option.** With it set the response-side
content filters do not run, so a prompt that passes `PROMPT_ATTACK` can still
produce output the `HATE` or `VIOLENCE` filters would have rejected.
Prompt-side filtering is unaffected and is what `verify-guardrail.sh` proves.
The generator prints a warning whenever it omits the output hook, because a
control that silently stops running is the failure mode this whole section
exists to prevent.

#### What the guardrail does and does not cover

For a reader deciding whether to trust the rest of this document. The
distinction that matters is between *configured*, *enforced* and *audited*;
several entries below are deliberately in the third state.

**Enforced, with the test that proves it:**

| Control | Proof |
|---|---|
| Prompt-injection attempts are blocked on the request | `verify-guardrail.sh` — an injection prompt returns the blocked-input message with a full assessment |
| Harm categories fire on the prompt | `verify-guardrail.sh` — `HATE` at `input_strength HIGH`, `VIOLENCE` and `MISCONDUCT` at `MEDIUM` |
| Harm categories fire on the **response** | `verify-guardrail-output.sh` §1b blocks violent text at `source=OUTPUT` with `VIOLENCE/BLOCKED` |
| The filters do not over-match | `verify-guardrail.sh` requires a benign prompt to be answered; `verify-guardrail-output.sh` §1a requires benign output to return `NONE` |
| A blocked request never reaches the model, so never reaches the audit record | By construction — the `pre_call` hook raises before dispatch |
| Requests reach the audit bucket | `verify-audit.sh` — a marked prompt appears under `records/` |
| The agent-runtime pass-through is **recorded** | `verify-audit-passthrough.sh` — both a control and a pass-through marker are found in the delivered objects |

**Not covered, or not measured — read before quoting any of the above:**

- **Prompt injection: request only.** `PROMPT_ATTACK` accepts only
  `output_strength = NONE`, so a jailbreak that succeeds on the first attempt
  is not re-detected on the way out. The response filters catch harm
  categories, not manipulation.
- **Pass-through route: no filtering.** `/bedrock/retrieveAndGenerate/` reaches
  Bedrock with the prompt unexamined — measured with
  `scripts/verify-guardrail-passthrough.sh`, which sees the same prompt blocked
  at the API and on `/v1/chat/completions` and then answered through this
  route. It is recorded, so the request reaches the audit stream, but the
  guardrail never sees it. A record for this route may hold content the
  guardrail would have blocked.
- **`/v1/rag/query`: filtering and audit untested.** After the `api_key` fix
  it returns a grounded answer on a benign prompt, but no injection prompt has
  been sent through it and no audit marker has been looked for on it. The
  pass-through is measured unfiltered and audited; this route is measured
  neither way. Do not treat it as a filtered or audited alternative until one
  probe each has been run.
- **Evaluation path: no guardrail.** The evaluate Lambda calls
  `RetrieveAndGenerate` directly from `retrieve_and_generate()` without a
  `generationConfiguration.guardrailConfiguration`, and the role it runs as
  grants no `bedrock:ApplyGuardrail`. So a report's numbers describe an
  unguarded generation path, and are not evidence about the guardrail. That is
  a defensible scope for a benchmark — the metrics measure retrieval and
  generation, not filtering — but it means the evaluation and the proxy measure
  different pipelines, and nobody should quote the two side by side. The gap is
  closeable: `RetrieveAndGenerate` accepts that configuration, so it is one IAM
  statement and a few handler lines, and it would change what the numbers mean.
  See "What the evaluation actually measures" in
  `README.d/13-operations.md`.
- **PII in a response: untested.** `pii_entities` sets the legacy `action`
  field and leaves `input_action`/`output_action` unset; what the provider
  derives from that is not asserted anywhere, and no test sends PII in a
  response. Prompt-side PII is likewise unmeasured.
- **Retrieved chunks: not known to be screened.** Whether `local-grounded`'s
  prepended chunks fall inside the prompt `pre_call` assesses depends on
  LiteLLM's ordering. If they do not, a poisoned document reaches the model
  unfiltered.
- **Audit trail: not tamper-evident.** Versioning and a lifecycle rule guard
  against accidental deletion, not against a principal holding
  `s3:DeleteObject`. No Object Lock, no MFA delete, no signing of records.
- **Audit trail: gapped by design.** A failed write does not fail the request
  — measured with `verify-audit-blocking.sh` — so a record can be lost
  silently. Two alarms detect it afterwards; nothing prevents it.
- **Audit record: not redacted.** It holds what the model saw and returned
  after prompt-side filtering permitted it, verbatim.
- **Authorisation: all-or-nothing.** One master key, no virtual keys
  (`DATABASE_URL` is unset), no per-caller budget or rate limit. Any holder can
  call every route, including `local-grounded` and the pass-through.
- **No DLP.** The guardrail is a content classifier, not an egress control. It
  cannot stop a caller exfiltrating material they are already entitled to
  read, and it does not inspect outbound traffic.
- **One cross-region call.** The evaluate Lambda's `RetrieveAndGenerate` is
  the only one, and whether it leaves `aws_region` depends on the form chosen
  for `knowledge_base_evaluation_model_id`. See [Data residency and choosing
  the evaluation model](#data-residency-and-choosing-the-evaluation-model).

The list is deliberately longer than the table: a control that is claimed and
unmeasured is worse than one that is absent, because the reader stops looking.

**What a high-assurance deployment would add**, in rough order of value: S3
Object Lock in compliance mode on the audit bucket; per-caller virtual keys with
budgets, which needs the database this stack deliberately does not run; a
region-pinned generation model, removing the only cross-region call; filtering
on the agent-runtime pass-through, which is measured to be absent; a DLP pass
over retrieved chunks. None is implemented here, and none is claimed.

The secret is created empty and populated out of band.

**The gate does not catch that**, which an earlier revision of this paragraph
claimed it did. `config_secret_version_written` defaults to true, so the
precondition short-circuits and is never evaluated; and when the secret
genuinely has no version, `data.aws_secretsmanager_secret_version.config` in
`modules/workloads/litellm-gateway/main.tf` fails first, with

    can't find the specified secret value for staging label: AWSCURRENT

which names neither the variable nor the command that fixes it. That is why
the first apply is the two-phase sequence above rather than a single apply
guarded by a precondition.

Left alone, an empty secret produces a task that starts, aborts at config
parse, and is rolled back by the circuit breaker several minutes later — a
failure that costs more and names the wrong subsystem.

### Knowledge-base retrieval

The proxy answers corpus questions on `/v1/chat/completions` through LiteLLM's
vector store registry — **not** through a Bedrock model entry.

`scripts/write-litellm-config.sh` emits a second model entry, `local-grounded`,
alongside `local`. Both point at the same vLLM upstream; the difference is that
`local-grounded` carries `vector_store_ids`, so LiteLLM uses the last user
message as the retrieval query, calls Bedrock's `Retrieve` on the knowledge
base, prepends the returned chunks to the conversation, and then dispatches to
vLLM as usual. Generation stays on the GPU instance.

Because it runs on model dispatch, the guardrail applies. The audit callback
applies here and, as measured elsewhere, on the pass-through too — so model
dispatch is not what distinguishes them. The distinction is the guardrail:
applied on the model-dispatch path, and measured absent on the pass-through.

The registry is declared once; the model entry references it by id:

~~~yaml
vector_store_registry:
  - vector_store_name: bedrock-knowledge-base
    litellm_params:
      vector_store_id: "<knowledge base id>"
      custom_llm_provider: "bedrock"
~~~

#### Why an earlier revision of this section said it was impossible

The search that produced that conclusion covered `litellm/llms/`:

~~~bash
ls /app/.venv/lib/python3.13/site-packages/litellm/llms/ | grep -i bedrock
#   bedrock, bedrock_mantle          -- there is no bedrock_agent provider

grep -rn "retrieve" /app/.venv/lib/python3.13/site-packages/litellm/llms/bedrock/
#   vector_stores/transformation.py  /knowledgebases/{id}/retrieve -- returns
#                                    chunks, under /v1/vector_stores, not a
#                                    generated answer under /v1/chat/completions
#   batches/, files/                 batch jobs and S3 file operations
#   common_utils.py, base_aws_llm.py OIDC token messages
~~~

`constants.py` names `"retrieveAndGenerate/"` as a path string, but nothing
under `llms/` implements it as a chat completion.

A vector store is not a model provider, which is where that search went wrong.
The implementation is on the proxy's own request path, in
`proxy/common_request_processing.py`
(`_collect_response_file_search_vector_store_ids`,
`_authorize_response_file_search_vector_stores`).

A `model_list` entry of the form `model: bedrock/<arn>` could never have
worked either: it routes to `InvokeModel`, and Bedrock rejects the RAG
parameters as `extraneous key [knowledgeBaseConfig]`. The model then answers
from its own weights, which is why two earlier attempts looked successful
while retrieving nothing.

#### Verified end to end

With a 21-document corpus ingested, a question answerable only from one of
those documents returns a grounded answer and a non-empty `search_results`:

~~~bash
curl -s --max-time 120 "http://$ALB/v1/chat/completions" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
  -d '{"model":"local-grounded","messages":[{"role":"user","content":"What is the maximum number of concurrent sessions the ZX-9000 gateway supports?"}],"max_tokens":256}' \
  | jq '{content: .choices[0].message.content,
         sources: [.choices[0].message.provider_specific_fields.search_results[]?.data[]?.filename]}'
~~~

Two assertions, and the first is what makes the test meaningful: the answer
restates a fact that exists only in the ingested document, **and**
`choices[0].message.provider_specific_fields.search_results` is non-empty.

**Measured on this deployment.** Asked against a corpus of twenty AWS PDFs
supplied by the reader plus the tracked 242-character fixture
`corpus/zx9000.txt` stating "a maximum of 48 concurrent sessions" — a fact that
appears nowhere else — the route retrieved the chunk and the reasoning block
quoted it:

    towards the end of the context, there's a section labeled
    "ZX-9000 Gateway — Operations Summary." ... It says, "The ZX-9000 gateway
    supports a maximum of 48 concurrent sessions."

`search_results` carried five entries. Two details from that run:

- **`max_tokens: 256` truncated the answer.** The visible reply stops mid
  sentence at "then rejected with", and the fact appears only inside the
  `<think>` block. Judge the run on whether the fact is anywhere in
  `content`, not on whether the final sentence is complete.
- **Every `filename` read `bedrock-kb-document-unknown`.** That is the
  placeholder described below, not a retrieval failure. The evidence that the
  right document was retrieved is the content, which is why the
  citation-filename section below exists rather than being cosmetic.

The distinction that matters is between an empty corpus and no lookup at all.
An empty corpus returns `search_results: [{..., data: []}]` — the key present,
the data empty. A rejected config returns no `search_results` key.

Ask a question the document actually answers. "What is this knowledge base
about?" returns `data: []` even on a working route, because an operations
summary does not describe its own purpose.

#### A short document can rank last even when it contains the answer

Measured on the 21-document corpus, asking near-verbatim from the 242-character
`zx9000.txt` fixture in `corpus/`:

| `overrideSearchType` | `zx9000.txt` score | Rank |
|---|---|---|
| unset (the default) | 0.264 | 25 of 25 |
| `SEMANTIC` | 0.181 | last of 5 |
| `HYBRID` | **1.0** | 1 of 5 |

Unrelated Well-Architected PDFs scored 0.66-0.73 on the same query while
containing nothing about it. The low score therefore does not mean "this
document is irrelevant" — it means a 4,000-character document with dense
shared vocabulary outscores a 242-character document carrying one unique
term. Only the lexical half of hybrid search recognises `ZX-9000`, and it
recognises it decisively.

This matters because LiteLLM's vector store registry sets `numberOfResults`
and does **not** set `overrideSearchType`, so `local-grounded` takes the
default. On a corpus where the answer lives in one short document, that
document can be absent from the returned chunks even though it is indexed —
and the response is then fluent and grounded in the wrong passages rather
than obviously broken.

Diagnose with a direct `Retrieve` using `overrideSearchType: "HYBRID"` before
concluding that retrieval is broken or that the ingest was incomplete.

**This table does not predict what `local-grounded` returns.** On the same
corpus the route retrieved the chunk successfully, with the full natural-
language question as the query rather than the terse probe strings above. The
measurements are of the direct API under those specific queries; the route's
behaviour with a real question is a separate observation, and the one that
matters operationally. Read this section to understand why a probe scores
oddly, not as a gate on whether the route works.

#### The citation filename is a placeholder

`filename` reads `bedrock-kb-document-unknown`. The cause is **not** a missing
metadata sidecar, which an earlier revision of this section claimed.

The PDFs in the corpus carry a sidecar in the typed form Bedrock documents,
declaring `document_name` and — since schema version 4 — `filename` alongside
it. Measured with `scripts/verify_ingestion.sh` section 2c, the `metadata`
column for those documents holds only `sourceUrl`:

    {"sourceUrl": "s3://<bucket>/<file>.pdf"}

The reason is the mapping, and it is one-to-one: **every key a sidecar declares
becomes a column of that name.** `document_name` works because the schema step
created that column; a key with no column fails the insert rather than being
ignored. Attributes are therefore never metadata entries at all, and LiteLLM
reads the `metadata` column — so no sidecar can put a key where LiteLLM looks,
whatever name is chosen.

The `document_name` column is populated for the 20 PDFs and null for a document
uploaded without a sidecar, which is the same mapping seen from the other side.
LiteLLM does not consult that column either.

Retrieval is unaffected. When the source object matters, `location.s3Location.uri`
from a direct `Retrieve` call carries it, and it returns the correct object even
when `document_name` is null.

A revision of the generator emitted `filename` alongside `document_name`, on
the theory that metadata is what LiteLLM reads and that it was the key name
that mattered. It was applied to all 21 documents, the bucket was emptied, and
the corpus was re-uploaded with its sidecars. The job failed again — `status:
FAILED`, `scanned: 21`, `new: 0` — and this time `failureReasons` was read:

    ERROR: column "filename" of relation "bedrock_kb" does not exist;
    Position: 89; SQLState: 42703

That answers the question, and it re-explains the earlier `.txt` attempt with
it. Every key a sidecar declares is mapped to a **column of the same name**,
and a key with no column fails the insert. `document_name` ingested cleanly
because schema version 3 created that column, for exactly this reason — the
same 42703, naming `document_name`. The `.txt` run was never about the document
type, and this one was never about "a second attribute"; both were a missing
column, named in the error from the start.

So the prompt cannot be corrected through a sidecar, for a structural reason
rather than an unexplained one: attributes become columns, and columns are not
what LiteLLM reads. `filename` is a placeholder no sidecar can fill. Use
`location.s3Location.uri` from a direct `Retrieve` when the source object
matters.

Schema version 4 added the `filename` column, and it is present: querying
`information_schema.columns` for `bedrock_integration.bedrock_kb` lists six
columns in order — `id`, `chunk`, `vector`, `metadata`, `document_name`,
`filename`. That is the prerequisite for the two-attribute sidecar, because a
key with no matching column is what failed the previous sync.

The ingest with the two-attribute sidecar now succeeds: a job against the
corpus returned `status: COMPLETE` with `failureReasons: null`, so declaring
both keys is accepted by the backend. That answers the narrower question the
previous sync raised — two attributes are fine — and is the whole of what the
job status proves.

Section 2c was then read, and `metadata_sample` still showed only the
service-written `sourceUrl`. Read alone that looks like the negative result —
the attribute did not reach the column LiteLLM reads. It is not: it shows the
mapping above working as described, with the declared value in its own column
and `metadata` holding only what the service writes.

The job that produced those rows reported `scanned: 21` with `new: 0`,
`modified: 0` and `skipped: 0`, so on its own it indexed nothing and left the
rows unattributable to any particular ingest — and a stale read looks exactly
like this. The `filename` column settles it: it did not exist before schema
version 4, so every row written earlier holds NULL there. Section 2 counts
6587 non-null `filename` values across as many chunks, which no pre-v4 write
can produce. The rows are therefore from an ingest that ran after the column
existed and read the two-attribute sidecar.

That also corrects a prediction this section made one revision earlier: it
expected a re-index-nothing job to report `skipped: 21`, and an unchanged
corpus reports nothing at all — every counter zero except `scanned`. Neither
`new` nor `skipped` is the discriminator for whether a read is current. A
non-null count in a column that did not previously exist is.

Where the value lands is answered rather than predicted: in a column, and not
in the JSONB. A sidecar's `filename` value is inserted into
`bedrock_integration.bedrock_kb.filename`, the column schema version 4
created, while `metadata` keeps only what the service writes itself — which
is `sourceUrl`.

LiteLLM's Bedrock vector-store transformation reads `metadata`. The
placeholder is therefore permanent for this backend: no sidecar can fill it,
whatever name is chosen, because sidecar keys become columns and columns are
not what LiteLLM reads. `location.s3Location.uri` from a direct `Retrieve` is
the citation identity.

One qualification from the `/v1/rag/query` measurement: the top-level
`filename` is still `bedrock-kb-document-unknown`, but each `search_results`
entry there carries an `attributes` object with `document_name` and `filename`
holding the real source file name. The source is therefore recoverable from
that route as `attributes.filename`; the placeholder is unchanged for the
top-level field, which is what everything else in this section reads. Whether
`local-grounded` exposes the same `attributes` object has not been re-read.

An earlier revision listed two possible outcomes, the second being that
`filename` might also reach `metadata` and make the placeholder correctable.
That branch is closed — it does not. `verify_ingestion.sh` section 2c is the
read to repeat if a future `litellm_image_tag` changes where the
vector-store transformation looks.

#### Two other routes: one ruled out, one working

The pass-through is ruled out because it is measured unfiltered.
`/v1/rag/query` is not a drop-in replacement for `local-grounded` on request
shape — it takes its own `retrieval_config` body and its `model` must name a
`model_list` entry — and after the `api_key` fix it returns a grounded answer.
So this stack has a third retrieval route alongside `local-grounded` and the
pass-through, with the different caveats each carries. Both are recorded
because both look plausible and because what rules the first one out is not
what makes the second one work.

- **`/bedrock/retrieveAndGenerate/`** — the agent-runtime pass-through.
  Returns 200 with the native response shape
  (`{"citations":[],"output":{...},"sessionId"}`), so the call itself works.
  The **trailing slash is load-bearing**: the matcher is a substring test over
  constants that each end in `/`, so without it the request falls through to
  the Bedrock model proxy and answers `400 'model' keyword not found`. What
  rules it out is where the guardrail is attached: it is configured on a
  `model_list` entry and applied on the model-dispatch path, which a
  pass-through endpoint does not take. A prompt sent this way is therefore not
  filtered, and that is now MEASURED rather than inferred:
  `scripts/verify-guardrail-passthrough.sh` sends the same injection prompt to
  three places and reads the envelope rather than the wording.

    ApplyGuardrail, source=INPUT       GUARDRAIL_INTERVENED
    /v1/chat/completions, model local  HTTP 400, blocked message
    /bedrock/retrieveAndGenerate/      HTTP 200, reached Bedrock

  The envelope is what separates the last two. A proxy-side block raises before
  dispatch and answers 400 with an error object; a request that reached Bedrock
  answers 200 with `output.text` and a `sessionId`. Reading the response text
  would conflate them, because an empty corpus produces a refusal that looks
  exactly like a guardrail intervention.

  The audit callback, by contrast, **does** fire here.
  `scripts/verify-audit-passthrough.sh` sent a marked prompt through this route
  and a control prompt through `local`, then looked for both markers in the
  delivered objects: both were present. The prediction that a callback
  registered for model dispatch could not see a pass-through request was
  simply wrong. `litellm_settings.callbacks` is global, so it fires for
  pass-through endpoints too.

  So the two controls part company on this route, and the reason is worth
  stating because the two arguments looked identical. The audit callback is
  registered globally through `litellm_settings.callbacks`, so it fires for
  every request the proxy handles. The guardrail is attached to a `model_list`
  entry and applied on the model-dispatch path, which a pass-through endpoint
  never takes. One of those turned out to be a property of the image and the
  other a property of the route -- which is why the audit half had to be
  measured before the guardrail half could be assumed either way.
- **`/v1/rag/query`** — present in this image
  (`proxy/rag_endpoints/endpoints.py`), and **works** since the `api_key` fix
  was applied. `/openapi.json` lists four RAG paths: `/rag/query`,
  `/rag/ingest`, `/v1/rag/query` and `/v1/rag/ingest`. The request body is not
  in the OpenAPI schema — the endpoint parses a raw `Request`, so the example
  in the route's own docstring is the shape. A working body is `model`,
  `messages`, and `retrieval_config` with `vector_store_id`,
  `custom_llm_provider: "bedrock"` and `top_k: 5`; `model` names the
  `model_list` entry (`local`), and `custom_llm_provider` matches the vector
  store registry entry. The route returns a `chat.completion` whose
  `choices[0].message.provider_specific_fields.search_results` carries the
  chunks, the same shape `local-grounded` returns.

  **Measured after the `api_key` fix:** one POST with the ZX-9000 question
  returned HTTP 200, a grounded answer naming 48 concurrent sessions, and
  `search_results` with five entries. The correct `zx9000.txt` chunk scored
  0.14 and ranked fifth of five; the top four were unrelated reliability and
  serverless passages, consistent with the ranking table above. So the `403
  {"detail":"Bedrock guardrail request failed"}` recorded before the fix was
  the same `api_key` defect, not a route-specific failure, and `api_key` is
  eliminated as the cause on this route too.

  Two fields are worth noting. `file_id` and `filename` on the top-level
  search result are still placeholders (`bedrock-kb-unknown` and
  `bedrock-kb-document-unknown`), but an **`attributes`** object carries
  `document_name` and `filename` with the real source name — the two columns
  schema versions 3 and 4 added, rather than the metadata JSONB. So the source
  file is recoverable from this route as `attributes.filename` even though the
  top-level `filename` remains the placeholder.

  **Not measured yet on this route: guardrail filtering and audit.** The
  request was benign and returned 200; no injection prompt has been sent here
  and no marker has been looked for in the audit bucket. The pass-through is
  measured unfiltered and audited; this route is neither yet. One probe each
  would settle it, and until then the route should not be recommended where
  filtering or audit is relied on.

The IAM grant for this path is what the `local-grounded` entry exercises.
`main.tf` passes `knowledge_base_id` with `enable_model_invocation =
true`, so the task role carries `KnowledgeBaseRetrieval` (`bedrock:Retrieve` and
`bedrock:RetrieveAndGenerate` on the KB ARN) and `InvokeFoundationModels` (on
`model_arns`, which includes `module.rag_pipeline.evaluation_model_arn` plus the
foundation-model wildcard for a cross-region profile). Root also registers the
proxy's security group on the endpoint SG, so `bedrock-agent-runtime` —
default-on — is reached without NAT.

`local` remains ungrounded and is unchanged, so a client that does not want
retrieval keeps its current behaviour. Choosing between the two is a
request-level decision — `"model": "local-grounded"` for a corpus question,
`"model": "local"` otherwise — and nothing in `scripts/write-litellm-config.sh`
has to change.

### Data residency and choosing the evaluation model

One variable decides whether this deployment is single-region, and it is not a
Terraform feature: `knowledge_base_evaluation_model_id`.

**Regional regardless of its value.** Aurora, the knowledge base, the
embeddings, the Data API, every S3 store, Firehose and the proxy's `Retrieve`
call all stay in `aws_region`. Ingestion never leaves it — knowledge bases
invoke `embedding_model_id` themselves, in-region, and nobody chooses where.
The proxy's `local-grounded` route is also regional by construction: it calls
`Retrieve` and then generates on the self-hosted instance, so it never touches
this model at all.

**What can leave.** The evaluate Lambda's `RetrieveAndGenerate` invokes a
generation model. If that model is named by a cross-region inference profile —
an `apac.`, `us.`, `eu.` or `us-gov.` prefix — the call may be served from a
peer region in that geography, carrying the retrieved chunks out in the request
and the generated answer back in the response. That payload is the material a
residency requirement usually cares about.

#### The rule

| If the model is | Then |
|---|---|
| invocable with on-demand throughput in `aws_region` — form 1 (bare ID) or form 3 (foundation-model ARN) | the stack is single-region |
| only invocable through an inference profile | the profile's geography is the real envelope |

There is no switch for this and no `validation` block can enforce it, because
the answer is a property of the model and the region rather than of the
configuration. The three checks below are what turn it into a decision.

#### 1. Narrow to candidates

~~~bash
aws bedrock list-foundation-models \
  --region "$TF_VAR_aws_region" \
  --by-inference-type ON_DEMAND \
  --query 'modelSummaries[?modelLifecycle.status==`ACTIVE`].[modelId, providerName, join(`/`, inferenceTypesSupported || `[]`)]' \
  --output table
~~~

The `join` is not decoration. `inferenceTypesSupported` is a **list**, and the
table renderer rejects a list inside a projection:

    aws: [ERROR]: Row should have 1 elements, instead it has 2

Joining it to a scalar first is what makes `--output table` usable, and the
separator is cosmetic — `/` here because no inference-type name contains one.

An earlier revision of this section gave the same query under `--output text`
with a note that piping through `column -t` would tidy it. That form was never
run; the one above was, against this deployment, and produced:

    +------------------------------------+-------------+--------------------------------+
    |  anthropic.claude-opus-5           |  Anthropic  |  ON_DEMAND/INFERENCE_PROFILE   |
    |  anthropic.claude-sonnet-5         |  Anthropic  |  ON_DEMAND/INFERENCE_PROFILE   |
    |  amazon.titan-embed-text-v2:0      |  Amazon     |  ON_DEMAND                     |
    |  twelvelabs.marengo-embed-2-7-v1:0 |  TwelveLabs |  ON_DEMAND                     |
    +------------------------------------+-------------+--------------------------------+

This filter **is** discriminating, which is worth stating because it is not
obvious. Measured in `ap-northeast-2`: Nova is absent from the result while
`anthropic.claude-opus-5`, `anthropic.claude-sonnet-5` and two embedding models
appear. Nova is the model whose bare ID this stack had to abandon for a
profile, so the filter is excluding profile-only models rather than merely
re-sorting them.

What it still cannot tell you: whether *your account* may invoke a model, and
whether an agreement has been accepted. Both are in the next step.

#### 2. Check the four gates

~~~bash
aws bedrock get-foundation-model-availability \
  --region "$TF_VAR_aws_region" \
  --model-id "<candidate>" \
  --output json
~~~

Four fields, and all four have to pass:

| Field | Passing value | Values otherwise |
|---|---|---|
| `regionAvailability` | `AVAILABLE` | `NOT_AVAILABLE` |
| `entitlementAvailability` | `AVAILABLE` | `NOT_AVAILABLE` |
| `authorizationStatus` | `AUTHORIZED` | `NOT_AUTHORIZED` |
| `agreementAvailability.status` | `AVAILABLE` | `PENDING`, `NOT_AVAILABLE`, `ERROR` |

Two details that are easy to miss. `agreementAvailability` carries an
`errorMessage` alongside its status, and that message is the only place the
reason appears when the status is `ERROR`. And three of the four top-level
fields are not marked required on output, so a field can be **absent** rather
than set to a failing value — which makes the obvious script test wrong:

~~~bash
# WRONG: an absent field passes this
jq -e '.regionAvailability != "NOT_AVAILABLE"'
~~~

Require the passing value explicitly, which fails closed on absence:

~~~bash
aws bedrock get-foundation-model-availability \
  --region "$TF_VAR_aws_region" \
  --model-id "<candidate>" \
  --output json \
| jq -e '
    .regionAvailability == "AVAILABLE"
    and .entitlementAvailability == "AVAILABLE"
    and .authorizationStatus == "AUTHORIZED"
    and .agreementAvailability.status == "AVAILABLE"
  '
~~~

Measured on this deployment: `anthropic.claude-opus-5` and
`anthropic.claude-sonnet-5` both return `AVAILABLE`, `AVAILABLE`,
`AUTHORIZED` — and `agreementAvailability.status: NOT_AVAILABLE`. Both of the
only two non-embedding candidates fail on the one field whose name is least
obvious. A reader who checked `regionAvailability` alone would pick either and
get `AccessDeniedException` on the first evaluation.

Treat any status other than `AVAILABLE` as blocking, including values not in
the table above. That is conservative if a status turns out to be advisory, and
costs only the time spent accepting an agreement that was not needed; ignoring
one and hitting `AccessDeniedException` on the first evaluation leaves no
obvious next step.

#### Accepting an agreement, if that is what blocked it

~~~bash
aws bedrock list-foundation-model-agreement-offers --help
aws bedrock create-foundation-model-agreement --help
~~~

Those are the two subcommands: list the offers, then create the agreement from
one. Their parameters are deliberately not reproduced here — run `--help`
rather than trusting a second-hand invocation. `delete-foundation-model-agreement`
exists to reverse it.

#### 3. Confirm with an invoke

~~~bash
aws bedrock-runtime invoke-model \
  --region "$TF_VAR_aws_region" \
  --model-id "<candidate>" \
  --content-type application/json \
  --accept application/json \
  --body '{"anthropic_version":"bedrock-2023-05-31","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}' \
  --cli-binary-format raw-in-base64-out \
  /tmp/out.json
~~~

Only one outcome disqualifies a candidate:

    ValidationException: Invocation of model ID <id> with on-demand
    throughput isn't supported. Retry your request with the ID or ARN of an
    inference profile that contains this model.

Everything else — a body-schema error, a throttle, a model-access denial —
means the ID resolved in-region. The body's correctness is irrelevant, which is
why a Claude-shaped body is fine as a probe for any generation model.

One caveat stated as an inference rather than a measurement: "everything else
means it resolved" assumes Bedrock performs the availability check before the
authorisation check. That ordering has not been measured here, so if an
`AccessDeniedException` appears and step 2 already passed all four gates, trust
step 2 over this one.

#### Proving the deployed choice

The report records the model actually used, so residency does not have to be
inferred from configuration:

~~~bash
aws s3 cp \
  "s3://$(tofu output -raw evaluation_results_bucket_id)/evaluation-results/<timestamp>-ingestion-<job>.json" - \
  | jq -r '.metadata.model_arn'
~~~

A `foundation-model/` ARN is in-region. An `inference-profile/` ARN is not, and
if its ID begins `apac.`, `us.`, `eu.` or `us-gov.`, that geography is the
deployment's real envelope whatever `aws_region` says.

#### What none of this establishes

That `RetrieveAndGenerate` accepts the model. It is a separate constraint with
no API, and it fails softly: the handler catches `ClientError` per golden
question, so a rejected model shows up as `aggregate.failed` in the report with
the Step Functions execution still `SUCCEEDED`. Check `.metadata.model_arn` and
the `aggregate` block together rather than the execution status alone.

#### If no acceptable model is invocable in-region

Three options, in increasing order of disruption:

1. **Accept the profile's geography** and amend the residency claim to match.
   The honesty matters more than the choice — a document that says "all data
   stays in `aws_region`" while `model_arn` names `apac.` is wrong in the one
   place a reviewer will look.
2. **Use provisioned throughput**, which is region-scoped and therefore
   single-region, at a cost that usually dwarfs the rest of the stack.
3. **Drop the generation call.** `Retrieve` returns chunks with their source
   URIs, which is enough to score recall and citation coverage without invoking
   a model, and removes the last cross-region path entirely. That is a change
   to `modules/rag-pipeline/evaluate/handler.py` rather than to configuration.

## Cost controls

The stack is built so idle cost can be driven down without redesign:

| Control | Behaviour |
|---|---|
| Aurora Serverless v2 | `min_acus = 0` enables auto-pause after `aurora_postgres_seconds_until_auto_pause` (default 300 s), subject to engine support in the region. Acceptance at apply is not evidence of pausing: a paused Serverless v2 cluster still reports `Status: available`, and `MinCapacity` reports the configured floor rather than the current capacity, so both read identically whether the cluster is paused or billing continuously. Only the CloudWatch `ServerlessDatabaseCapacity` metric distinguishes them — see `README.d/15-idle-and-restore.md`. |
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
    participant DNS as Route 53 private zone

    LT->>Boot: user_data is bootstrap-userdata.sh
    Note over Boot: templated with bucket, key and region only
    Boot->>S3: aws s3 cp with retry, up to 10 attempts
    S3-->>Boot: userdata.sh or userdata-vllm.sh or userdata-vllm-neuron.sh
    Boot->>Work: chmod +x then exec
    Note over Work: every other value was baked in at upload
    Work->>ECR: pull container image
    ECR-->>Work: cached layers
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
├── sg_operator.tf          # operator egress SG for a CloudShell VPC session
├── alarm-topic.tf          # optional SNS topic, and the merge that wires alarms to it
├── terraform.tfvars.example # copy to terraform.tfvars for required vars
├── README.build.sh         # assembles README.md from README.d/
├── README.d/               # README source parts, .mmd holds Mermaid source
├── docs/diagrams/          # optional D2 source + rendered SVG + render.sh; not used
│                           # by the build. The boot-sequence diagram lives in
│                           # README.d/03-architecture.md, as Mermaid
├── corpus/                 # staging fixture: zx9000.txt, plus its .metadata.json
│                           # sidecar. The 20 Well-Architected PDFs are NOT
│                           # tracked here -- supply your own; see the note below
├── scripts/                # the verification scripts this document tells you to
│                           # run: verify-guardrail.sh, verify-guardrail-output.sh,
│                           # verify-guardrail-passthrough.sh, verify-audit.sh,
│                           # verify-audit-blocking.sh,
│                           # verify-audit-passthrough.sh, verify_ingestion.sh
│                           # Plus compare_evaluations.sh to diff two evaluation
│                           # reports and record the baseline per dataset kind.
│                           # Plus the probes the guardrail sections send you to:
│                           # probe-guardrail-signing.sh,
│                           # probe-bedrock-bearer-token.sh, and
│                           # dump-guardrail-source.sh
│                           # Plus generate_sidecar_files.py, which writes the
│                           # .metadata.json sidecars a corpus upload needs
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

`corpus/` is a **local staging directory**, not an input. Nothing in Terraform,
the scripts or the pipeline reads it — what the knowledge base syncs is the
documents bucket, and this is what was uploaded there.

**What is tracked here is one file: `zx9000.txt`**, the 242-character fixture,
with its `.metadata.json` sidecar. It is kept in the repository so the
measurements that depend on a short document can be repeated: the ranking table
in `README.d/03-architecture.md`, the ZX-9000 probe, `/v1/rag/query`'s 200
result, and `adv-004`'s expected citation all refer to it.

**The twenty AWS Well-Architected PDFs are not tracked** — they are AWS
publications of their own, and a reader supplies their own corpus. Any set of
documents works; the evaluation datasets are the only files that must match
them, because a golden question names a fact one of those documents states.
`aws_rag_golden_dataset.jsonl` and `out_of_corpus.jsonl` were written against
the twenty Well-Architected PDFs plus `zx9000.txt`, so a different corpus
changes what the evaluation's reference answers are grounded in.

Uploading is a manual step, after copying your PDFs into `corpus/`:

~~~bash
# regenerate the sidecars, then upload everything
cd corpus && ../scripts/generate_sidecar_files.py
aws s3 sync . "s3://$(tofu output -raw documents_bucket_id)/"
~~~

The sidecars are part of the upload: Bedrock reads `<key>.metadata.json`
alongside each object, which is why every file has one and why the
ingestion-job summary reports `numberOfMetadataDocumentsScanned` equal to the
document count. What a sidecar achieves and what it does not — every key becomes
a column of that name, so `document_name` and `filename` are populated while
the citation filename LiteLLM returns stays a placeholder — is in "The citation
filename is a placeholder" in `README.d/03-architecture.md`. Run
`scripts/generate_sidecar_files.py` **after** the apply at schema version 4: a
sidecar declaring a column the table lacks fails every document in the sync
with `SQLState: 42703`.

## Prerequisites

- OpenTofu or Terraform 1.10 or newer; AWS provider `~> 6.28.0`,
  `hashicorp/archive` `~> 2.4` (both pulled by `tofu init`).
- AWS CLI on the machine running apply: `init_db_schema` shells out to
  `aws rds-data execute-statement`. CloudShell satisfies this. Also needed
  for ad-hoc ingestion / DLQ inspection (see `README.d/13-operations.md`).
- A Route 53 zone named by `zone_name`; the model record is created in the
  private zone of that name.
- Bedrock model access in `aws_region` for both `embedding_model_id` and
  `knowledge_base_evaluation_model_id`. The IAM policy covers all three
  accepted forms of the evaluation model, so an `AccessDenied` from
  RetrieveAndGenerate is usually **not** an IAM problem. Two things are worth
  checking before the first ingest, and one call reports both:

  ~~~bash
  aws bedrock get-foundation-model-availability \
    --region "$TF_VAR_aws_region" \
    --model-id "<the value you set for knowledge_base_evaluation_model_id>" \
    --output json
  ~~~

  - **Is it invocable with on-demand throughput in this region?** If not,
    supply the `apac.` inference-profile form or the full ARN. The error names
    it directly: `Invocation of model ID ... with on-demand throughput isn't
    supported`.
  - **Has a provider agreement been accepted?** Measured on this deployment,
    `anthropic.claude-opus-5` and `anthropic.claude-sonnet-5` both report
    `regionAvailability: AVAILABLE`, `entitlementAvailability: AVAILABLE`,
    `authorizationStatus: AUTHORIZED` — and
    `agreementAvailability.status: NOT_AVAILABLE`. Every non-embedding
    candidate in `ap-northeast-2` is blocked on that one field until the
    agreement is accepted with `create-foundation-model-agreement`.

  Treat any status other than `AVAILABLE` as blocking. The full procedure,
  including how to prove the choice after deploy from the evaluation report,
  is in "Data residency and choosing the evaluation model" in
  `README.d/03-architecture.md`.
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
    `schema_version` (currently 4) on every SQL change. Version 3 added the
    `document_name` column that Bedrock writes without declaring it in
    `field_mapping`; version 4 added `filename` for the same reason. The rule
    behind both: every key a `.metadata.json` sidecar declares is inserted
    into a **column of that name**, not into the `metadata` column, so a key
    without a column fails the whole sync with `SQLState: 42703` naming the
    missing column — as both `document_name` (before v3) and `filename`
    (before v4) did.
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

    The re-attempt is the part that broke, and it broke silently. The catch
    omitted `ResultPath`, which does not discard the error — it replaces the
    state input — so `$.restart` was gone before `IncrementRestartCount` read
    it and the execution failed with `States.Runtime` naming a missing
    JsonPath. Measured on one upload: two of five executions from a single
    batch took that path and failed, three completed, so a partly-successful
    run is the signature. The catch now sets `"ResultPath": null`; see item 31
    for the general rule.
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
28. **The evaluation model accepts three forms, and `AccessDenied` has two
    causes — not one.** The forms are a bare foundation-model ID, a
    cross-region inference-profile ID prefixed `us.`/`eu.`/`apac.`/`us-gov.`,
    or a full ARN. The IAM policy covers all three, so an `AccessDenied` from
    RetrieveAndGenerate is usually not an IAM problem.

    Which cause it is, is decided by
    `aws bedrock get-foundation-model-availability`, not by trying the forms in
    order:

    **(a) the model is a bare ID and the region has no in-region on-demand
    path for it.** The error says so directly —
    `Invocation of model ID ... with on-demand throughput isn't supported` —
    and the fix is the `apac.` form or the full ARN. `amazon.nova-lite-v1:0` in
    ap-northeast-2 is this case.

    **(b) the model is already a profile and the account has not accepted the
    provider's agreement.** Measured on this deployment:
    `anthropic.claude-opus-5` and `anthropic.claude-sonnet-5` both return
    `regionAvailability: AVAILABLE`, `entitlementAvailability: AVAILABLE`,
    `authorizationStatus: AUTHORIZED` and
    `agreementAvailability.status: NOT_AVAILABLE`. Every non-embedding
    candidate in ap-northeast-2 fails here while looking perfectly available on
    the one field a reader would check. Accept it with
    `create-foundation-model-agreement`; `list-foundation-model-agreement-offers`
    shows what is on offer.

    An earlier revision of this constraint named only (a), which sent a reader
    whose model was already a profile to change a setting that was already
    correct. The full procedure, including the four gates and how to prove the
    deployed choice from the evaluation report, is in "Data residency and
    choosing the evaluation model" in `README.d/03-architecture.md`.

    A third failure is deliberately not in this list, because no API reports
    it: RetrieveAndGenerate accepts a specific subset of models, and a rejected
    one appears as `aggregate.failed` in the evaluation report with the Step
    Functions execution still `SUCCEEDED`.
29. **A `min_acus` of 0 auto-pauses the cluster but is not instantaneous.**
    `MinCapacity: 0` alone is not enough: it needs a supported
    `seconds_until_auto_pause` window (`MinCapacity = 0` is the only case in
    which Aurora accepts the argument) and an engine version AWS supports for
    scale-to-zero. Acceptance at apply is not evidence of pausing, and
    `aws rds describe-db-clusters` cannot supply that evidence: a paused
    Serverless v2 cluster still reports `Status: available`, and
    `ServerlessV2ScalingConfiguration.MinCapacity` reports the configured
    floor rather than the current capacity. Both read identically whether the
    cluster is paused or billing continuously. Only the CloudWatch
    `ServerlessDatabaseCapacity` metric distinguishes them — the query is in
    `README.d/15-idle-and-restore.md`.
30. **The evaluation Lambda timeout is 900 s — the Lambda maximum.** Rough
    budget: ~150 questions at 5 s each including cold start, or ~300 at 3 s
    each. Growing the golden dataset past this needs a batching orchestrator,
    not a longer timeout.
31. **A `Catch` without `ResultPath` replaces the state input; it does not
    discard the error.** The default is `$`, so the caught error object becomes
    the entire input to the next state and every earlier field is gone. The two
    other forms are the ones to use: `"ResultPath": null` discards the error and
    leaves the input intact, and `"ResultPath": "$.error"` keeps both. Both were
    already used elsewhere in `ingest_evaluate.asl.json.tftpl`, which is what
    made one omission hard to see — and it silently stripped `$.restart` from
    the adoption path, so `IncrementRestartCount` raised `States.Runtime`
    instead of counting and the restart budget never bounded anything. Any
    catch whose `Next` state reads a field set before the error needs `null` or
    a path; only a catch that routes straight to a `Fail` state can afford to
    omit it. The structural check in section 6 of `scripts/verify_ingestion.sh`
    greps for `"ResultPath": null` because a state name cannot show that the
    input survived.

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

## Running the pipeline by hand

The full flow — including the adoption path a `ConflictException` takes — is
in "Ingest + evaluate pipeline" in `README.d/03-architecture.md`. It is not
repeated here. Two copies of the same diagram is how the two drifted apart
once already, and the architecture copy is the one the rest of that document
reasons about (which state sets which counter, why adoption is equivalent work
rather than skipping any).

What matters operationally is that **nothing runs on apply**. The state
machine fires on S3 upload, so cadence follows document arrival. The knowledge
base id, data source id, evaluation Lambda ARN, discovery Lambda ARN, golden
dataset URI and results prefix are baked into the ASL, so a manual run does
not need to supply them:

~~~bash
aws stepfunctions start-execution \
  --state-machine-arn "$(tofu output -raw rag_pipeline_state_machine_arn)" \
  --input '{"trigger":"manual"}'
~~~

Do not add `--name`. Execution names are unique per state machine for 90 days,
and reusing one fails with

    ExecutionAlreadyExists: Execution Already Exists: 'arn:...:<name>'

which names the previous execution rather than the request, so it reads like a
deployment problem. Omitting `--name` lets Step Functions generate a UUID, and
the execution's own ARN is what every query below takes anyway. Add a name only
when a run needs to be recognisable in a list, and make it unique — a timestamp
suffix is enough.

A manual run against an unchanged corpus takes roughly a minute, and very
little of that is ingestion. Measured on one execution, tracing the task
exits: `StartIngestionJob` at 15:30:44, the first `GetIngestionJob` at
15:31:14 — exactly the 30 s `WaitForIngestion` — and `RunEvaluation` at
15:31:48. The ingestion job itself had finished within a second; the no-op
resync `W9FEKDKJXC` reports `started` and `updated` 0.91 s apart.

So about 30 s is a fixed cost of `InitPollCount → WaitForIngestion`, which
waits before polling once no matter how quickly the job completes, and the
remaining ~35 s is the evaluation Lambda working through 20 questions. That
is worth knowing before concluding a run has hung, and it is not simply
waste: polling immediately would spend a `GetIngestionJob` call to be told the
job is `STARTING`, which is the state it was in when `StartIngestionJob`
returned — the reasoning recorded on `InitPollCount` in the ASL. On a corpus
that actually re-indexes, the wait is a smaller fraction of the total.

A manual run also cannot reach the conflict path, which is worth knowing
before trying to exercise it. On an idle data source `StartIngestionJob`
succeeds first time, so the execution goes
`InitRestartCount → StartIngestionJob → NormalizeStart → InitPollCount` and
never enters `FindRunningIngestionJob`, `AdoptRunningJob` or
`IncrementRestartCount` — those are reachable only from the
`ConflictException` catch. Confirmed on a manual probe: the entered-state
history showed exactly that sequence and no adoption state at all.

So the current generation's restart behaviour is established structurally —
section 6 of `scripts/verify_ingestion.sh` greps for `"ResultPath": null` —
and not by observation. Exercising it needs a genuine collision: two
overlapping uploads, or a hand-started execution that races one.

The underlying Bedrock call is still available directly:

~~~bash
REGION=ap-southeast-4

aws bedrock-agent start-ingestion-job \
  --knowledge-base-id "$(tofu output -raw knowledge_base_id)" \
  --data-source-id    "$(tofu output -raw knowledge_base_data_source_id)" \
  --region            "$REGION"
~~~

## Verification scripts: region and credentials

Every script in `scripts/` resolves its AWS region from the **environment**,
never from Terraform state. Nothing reads `aws_region` out of state, so a
script run against a deployment in a different region queries the wrong one —
and reports the failure as missing infrastructure rather than as a region
mismatch:

    Could not resolve a RAG cluster in ap-southeast-2; set CLUSTER_ID explicitly.
    FAIL  no objects under records/ in the audit bucket.

Both name something that looks absent. The region is the thing that is wrong.

**Export `AWS_REGION` every time.** It is the one variable worth setting
unconditionally, because the failure it prevents does not look like a region
problem:

~~~bash
export AWS_REGION="$(tofu output -raw aws_region 2>/dev/null || echo ap-southeast-2)"
~~~

**Do not lean on `TF_VAR_aws_region` as the fallback.** Most scripts accept it
as a second choice after `AWS_REGION` — `verify-audit.sh`,
`verify-audit-blocking.sh`, `verify-audit-passthrough.sh`,
`verify-guardrail-output.sh`, `verify-guardrail-passthrough.sh` and
`compare_evaluations.sh` — and it is a trap in three ways:

- **`tofu apply` does not export it.** `TF_VAR_*` passes inputs *into*
  Terraform; nothing writes it back out.
- **It is shell-local.** If you exported it for an apply earlier in the same
  session, the script picks it up, so a run that works then fails in a fresh
  shell reads as flakiness rather than as configuration.
- **An empty value is worse than an unset one.** With `TF_VAR_aws_region` set
  to the empty string, the fallback chain resolves the region to empty and the
  CLI rejects the flag itself:

      aws: error: argument --region: expected one argument

  which points at the command line rather than at the variable that produced
  it. `set -u` does not catch this: the variable *is* set, to nothing.

`scripts/verify-guardrail.sh` differs again — it **requires** `TF_VAR_aws_region`
and fails immediately with `set ALB, or export TF_VAR_aws_region so tofu output
can be used` — which is the behaviour worth copying, and the reason the other
four are documented here rather than left to be discovered.

`scripts/verify_ingestion.sh` takes `REGION` rather than `AWS_REGION` and has
no `TF_VAR` fallback at all, so its hardcoded default is what applies when it
is unset.

**Some scripts also need the inference tier up.** `verify-guardrail.sh`,
`verify-guardrail-output.sh` section 3, `verify-audit.sh`,
`verify-audit-blocking.sh`, `verify-audit-passthrough.sh` and
`verify-guardrail-passthrough.sh` send requests through the ALB to the proxy
and on to the model, so the ECS service and the ASG must be running. With the
ASG scaled to zero (Tier 1 of `README.d/15-idle-and-restore.md`) the proxy
answers `Connection error`, which is an environment state rather than a defect
in any of them. The rest are independent of the ASG: `verify_ingestion.sh` and
`compare_evaluations.sh` read the RAG chain and reports, and the evaluation
Lambda calls Bedrock directly.

## Verifying an ingest

`scripts/verify_ingestion.sh` runs a read-only check across the whole chain.
Seven sections: ingestion-job summary, row shape, index definitions and build
state, a retrieval probe, the latest evaluation report, the recent Step
Functions executions with a deployed-definition check, and the evaluate
Lambda's environment. It exits non-zero on a missing cluster or secret, and
prints explanations alongside the raw output so the report reads on its own.
When the newest job is `FAILED`, section 1 follows up with
`get-ingestion-job` and prints its `failureReasons` — the only field that names
why documents failed, and one `list-ingestion-jobs` does not return at all.
That gap is why a 21-documents-failed job was investigated three times without
its cause being read. The section now reports it, and calls out `SQLState:
42703` by name, because that is what a sidecar key without a matching column
produces — and it fails every document in the run, not just the one whose
sidecar declared it:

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
previous one), so the newest test runs first: a literal `"ResultPath": null` in
the `ConflictException` catch, then `InitRestartCount`, then `AdoptRunningJob`,
then `NormalizeStart`, then a raw `ingestionJob.` path.

The first marker is the one that distinguishes the current generation from the
one that had the restart budget and lost it on the adoption path. Seeing
`InitRestartCount` alone therefore does **not** mean the definition is current,
which is what section 6 asserted until a `States.Runtime` failure in
`IncrementRestartCount` showed the budget could be present and unusable at the
same time. It is a structural marker rather than a state name because the
defect was structural: the catch replaced the input, and no state name records
that.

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
  evaluation timestamp, model ARN, the schema of the first golden item,
  `number_of_results` (the retrieval width used), and `ingestion_job` — the
  ingestion job's status and `statistics`, best-effort, recorded so two reports
  are comparable on document count from the files alone. See "What the
  evaluation actually measures".
- `aggregate` — total, successful, failed, skipped, `reference_answers_present`
  and `scored_without_reference`, plus `exact_match_rate`, `avg_token_overlap`,
  `contains_expected_rate` with `items_containing_expected` as its numerator,
  and the citation signal: `citation_rate` over successful items, with
  `items_with_citations` and `zero_citation_questions` as the numerator and its
  complement so the ratio can be checked by hand.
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

### Comparing reports and recording a baseline

`scripts/compare_evaluations.sh` compares two reports and records which report
is the reference. A hand-written `jq` was the only way to compare two reports,
and nothing recorded the baseline, so a comparison could not be cited later.

Before printing a delta it checks the conditions already recorded in the
reports: `metadata.dataset_kind` (in-corpus and out-of-corpus answers are not
comparable), `metadata.golden_dataset_uri`, `metadata.model_arn`,
`metadata.number_of_results`, and
`metadata.ingestion_job.statistics.numberOfDocumentsScanned` when both reports
carry it. A missing document count produces a warning rather than a failure --
comparability is then an assumption rather than a check. **The chunk count is
still not in the report**, so a re-chunking change with the same document count
is invisible here; `verify_ingestion.sh` section 2 remains the check for that.

~~~bash
export RESULTS_BUCKET="$(tofu output -raw evaluation_results_bucket_id)"

# The second argument can be a full s3:// URI, a local file, or a basename
# under $RESULTS_PREFIX (default evaluation-results).
./scripts/compare_evaluations.sh \
  s3://$RESULTS_BUCKET/evaluation-results/20261214-031835-ingestion-W9FEKDKJXC.json \
  s3://$RESULTS_BUCKET/evaluation-results/20261214-103745-ingestion-85BGVWTNYD.json

./scripts/compare_evaluations.sh --set-baseline \
  20261215-005921-ingestion-VMMFR6Y4CF.json

./scripts/compare_evaluations.sh --against-baseline \
  20261215-005921-ingestion-VMMFR6Y4CF.json

./scripts/compare_evaluations.sh --show-baselines
~~~

Baseline pointers are stored one per `dataset_kind` under
`evaluation-baselines/` in the same bucket, not under `evaluation-results/`:
`verify_ingestion.sh` section 5 reports the newest non-zero object under the
results prefix, and a pointer there would be mistaken for a report. The pointer
contains the report URI and the metadata conditions it was saved under;
`--against-baseline` selects the pointer by the candidate's `dataset_kind`.

Recorded on this deployment (set 2026-12-15T01:13Z, one pointer per kind):
`in_corpus.json` points at
`evaluation-results/20261215-005921-ingestion-VMMFR6Y4CF.json` and
`out_of_corpus.json` at
`evaluation-results/20261215-005947-out-of-corpus-VMMFR6Y4CF.json` — the first
pair of reports to carry `metadata.ingestion_job`. Both record
`documents_scanned: 21`, so `--against-baseline` runs the corpus comparability
check rather than warning that it is assuming one. A self-comparison of the
in-corpus report shows a zero delta on every metric and all five conditions
matching.

A report written before a field existed shows `-` in the metric table, and the
cited-document diff prints "one or both reports predate cited_documents"
instead of comparing sets. Those are gaps in the older report rather than
failed checks. `documents_scanned: unrecorded` is the same situation with
`metadata.ingestion_job`: the warning says comparability was assumed, not that
it was checked and passed. Pick two reports that both carry the fields you want
to compare; the baseline pointer stores the conditions it was set under, so
`--against-baseline` will emit the same warnings rather than silently comparing
across report generations.

Exit 0 means a comparison was printed; it is **not** a quality verdict. The
script reports deltas and does not classify them, because the only measured
noise figure is the `avg_token_overlap` range (0.0392 across five runs), which
is an observation rather than a threshold. Exit 1 means bad input, an
unreadable report, or a failed comparability check -- pass `--force` to compare
anyway, with the mismatches printed first. `--items` adds a per-item table
(behaviour pass, citation count, overlap, cited-document deltas); without it
the output is the aggregate, the behaviour breakdown and the cited-document
diff.

### What the evaluation actually measures

The current scorer is intentionally thin. It exists to prove the pipeline
end-to-end and to give a **regression baseline**, not to claim answer quality.

| Metric | How to read it |
|---|---|
| `exact_match_rate` | A constant rather than a low score: measured at exactly **0.0** on both like-for-like runs described below. `RetrieveAndGenerate` is non-deterministic and the reference string is a previously generated answer, not a human transcription, so the two texts can agree in substance and still differ character for character. Do not treat a non-zero value as success — it would mean the generator happened to reproduce the reference verbatim, which is weaker evidence than it looks. |
| `avg_token_overlap` | A rough lexical overlap between reference and generated text, usable only as a change detector. Six runs at the same `number_of_results` (5) and the same model measured **0.3449**, **0.3527**, **0.3535**, **0.3572**, **0.3729** and **0.3841** — a range of 0.0392. On the assumption that the corpus was unchanged, which the report itself cannot confirm (see below), that is the model's own non-determinism. Six points are still an observation and not a noise floor: they bound nothing below 0.0392 and say nothing about the tail, so collect more before treating any threshold as established. |
| `contains_expected_rate` | "The reference answer appears somewhere inside the generated one." Weaker than `exact_match_rate` and therefore able to vary where that cannot: the reference is a previously generated answer, so verbatim reproduction is not expected, but a rephrasing that keeps the fact can still contain it. On THIS corpus it does not vary: measured at **0.0** with `items_containing_expected: 0` across 20 items, because every reference is a paragraph-length generated answer and a paraphrase never contains one verbatim. So the field is honest bookkeeping rather than a third signal on this dataset — it would separate short checkable answers (`48 concurrent sessions`, a model name, a version string) from paragraph ones, and these are all the latter. `reference_answers_present: 20` confirms there were 20 references to fail to contain, so the zero is measured rather than structural. Changing it would need shorter reference answers, not a different scorer. |
| `citation_count` | Whether the model grounded the answer in retrieved passages. Zero citations on a factual question is a retrieval problem. |
| `citation_rate` / `zero_citation_questions` | The same signal aggregated over successful items. A rate of 0.0 on a **populated** index is a retrieval failure rather than a low score, and the handler logs a WARNING naming it; on an empty index it is expected. Measured at **1.0** with 20 citations and 0 zero-citation questions on both like-for-like runs, which is saturated: every scored item cited something. That saturation is **not** evidence that grounding happened, which the out-of-corpus run showed — a question with no relevant passage still returned a citation. `citation_count` is a property of the response envelope rather than a verdict on the answer, so the raw counts are the same statement and are easier to check. **This reading inverts on an out-of-corpus report**, and the row is worth re-reading before quoting such a report: most of those items are *supposed* to return no citations, so a low rate there is the pass condition rather than a retrieval failure, and `metadata.dataset_kind` of `"out_of_corpus"` is the field that says so. On the one measured out-of-corpus run it reads **1.0 with 22 of 22 citing** — not the inverted reading described above, but a saturated one that cannot separate a grounded answer from a refusal, because every ungrounded item cited the passage it declined to use. Treat it as a category count on that dataset and nothing more, and do not compare it with the in-corpus rate; only `behaviour_breakdown` is comparable between the two. |
| `citation_uris` (per item) / `cited_documents` (aggregate) | The S3 URI of every document an answer cited, deduped, in first-seen order; the aggregate carries the distinct set across the run plus `items_with_citation_uris` and `distinct_cited_documents`. **This is the only provenance the backend offers** — `filename` is a permanent placeholder (`bedrock-kb-document-unknown`) because a sidecar key becomes a column and LiteLLM reads the `metadata` JSONB, so "was the right document retrieved" is answerable only from these URIs. Not the same measure as `citation_count`, which counts citation OBJECTS (one per cited response part): a part citing two documents counts once there and twice here, and a part with an empty `retrievedReferences` counts there and not here, which is what `items_with_citation_uris` measures against `items_with_citations`. Measured on the first run that carried the field (`85BGVWTNYD`): in-corpus **19 of 20** items named at least one source across **17 distinct documents**, out-of-corpus **8 of 22** across **6 distinct** — so the gap between the two counts is real and large, **1** in-corpus and **14** out-of-corpus, and the 20 `citation_rate: 1.0` on the in-corpus report was using 17 of 21 documents, not collapsing onto a handful as the saturated rate alone could not rule out. `cited_documents` is what distinguishes twenty questions citing three documents from twenty citing eighteen — a difference `citation_rate` cannot express, since both read 1.0 — so two reports citing different document sets are not like-for-like even at the same width and model. |
| `reference_answers_present` / `scored_without_reference` | Whether the golden file actually supplied answers the handler recognises. If references are missing, the headline metrics are unmeasured, not zero. |
| `failed` vs `successful` | Per-question exceptions inside the Lambda (timeouts, throttling, malformed items). The run continues; failures are recorded on the item. |

The runs behind the range are
`evaluation-results/20261214-031835-ingestion-W9FEKDKJXC.json`,
`evaluation-results/20261214-043148-ingestion-MLPPVQX7QC.json`,
`evaluation-results/20261214-051757-ingestion-contains-expected-probe.json`,
`evaluation-results/20261214-101305-ingestion-SDMAPWTDOR.json`,
`evaluation-results/20261214-103745-ingestion-85BGVWTNYD.json` and
`evaluation-results/20261215-005921-ingestion-VMMFR6Y4CF.json`.

The first two jobs were no-op resyncs of an unchanged corpus: `W9FEKDKJXC`
and `MLPPVQX7QC` each returned `scanned: 21` with `new: 0` and `modified: 0`.
Bedrock's own change detection therefore saw nothing to re-index across them,
which is what makes the spread a measurement of repeated evaluation rather
than of different corpora. A no-op job still reaches `RunEvaluation` —
`CheckIngestionStatus` routes on `COMPLETE` alone — which is why an unchanged
corpus produces a second report at all.

The third is a MANUAL `lambda invoke`, carrying the synthetic job id
`contains-expected-probe` because no ingestion job was involved. It therefore
has no `statistics` of its own and cannot be checked the way the other two
were: its comparability rests on nothing having been uploaded between 04:31
and 05:17, which is an inference from the absence of an ingestion job rather
than a measurement. Treat it as a third sample under that assumption, not as
a verified like-for-like run — and as the clearest illustration of why a
report which records only `number_of_results` and `model_arn` cannot show
that two of them are comparable.

That evidence used to live in each job's `statistics` rather than in the
report, so confirming it meant a `get-ingestion-job` call beside the file. New
reports carry a snapshot of the job in `metadata.ingestion_job` (see below);
`VMMFR6Y4CF` is the first to carry it, and the five reports before it in the
list above predate the field and still need the call.

One limitation still constrains how far the pair can be trusted, and it needs
stating before the numbers are used. A report records its measurement
conditions — `metadata.number_of_results` and `metadata.model_arn` — and now
the ingestion job that produced the corpus, in `metadata.ingestion_job`.
`statistics.numberOfDocumentsScanned` is the corpus document count, because
every ingestion job re-syncs the whole data source regardless of what
triggered it: `21` in two reports means the same number of documents, checkable
from the files themselves rather than only by rerunning
`scripts/verify_ingestion.sh` section 2 beside them.

That covers the document count and **not** the chunk count. `statistics` has
no chunk figure, and chunk count moves independently of document count when a
re-chunking change lands — which is exactly the change that could silently
move an `avg_token_overlap` baseline while leaving the document count
unchanged. The chunk count is still confirmed from section 2 (`6587` at the
last check; re-read it rather than assume it). Recording it would need
`rds-data:ExecuteStatement` on the cluster plus the master user secret on the
evaluate role, which is a different security trade and deliberately not made.

The snapshot is best-effort. A manual `lambda invoke` with a synthetic
`ingestion_job_id` fails `GetIngestionJob` with `ResourceNotFoundException`,
and a role without `bedrock:GetIngestionJob` gets `AccessDenied`; either way
the report carries `metadata.ingestion_job` as `{"unavailable": ...}` rather
than the run failing. A real job carries `status`, `started_at`,
`updated_at` and `statistics`, and the in-corpus and out-of-corpus reports
from one execution carry the same values because both are produced from the
same job.

One scope limit is worth stating before any of these numbers are quoted,
because nothing in the report hints at it. **The evaluation path is not
guarded.** `retrieve_and_generate()` sets `knowledgeBaseId`, `modelArn` and
`retrievalConfiguration`, and no `generationConfiguration.guardrailConfiguration`;
the role the Lambda runs as (`aws_iam_role_policy.evaluate` in
`modules/rag-pipeline/main.tf`) grants `bedrock:Retrieve`,
`RetrieveAndGenerate`, `InvokeModel*` and `GetInferenceProfile`, and not
`bedrock:ApplyGuardrail`. The guardrail therefore cannot be consulted on this
path even if it were wired, and the reports measure retrieval and generation
quality rather than filtering.

That is a reasonable choice for a benchmark and a poor one to leave unstated.
The proxy applies the guardrail on model dispatch, so the evaluation and the
serving path describe different pipelines: an answer quality number here is the
unguarded pipeline's, and comparing it with anything in the Guardrail
application section would be comparing two different systems. It is also not a
silent capability gap — `RetrieveAndGenerate` accepts
`generationConfiguration.guardrailConfiguration`, so wiring it is one IAM
statement plus a few handler lines. That change would alter what the baseline
means rather than merely extend it, which is why it is recorded as a decision
to make rather than a defect to fix quietly.

The orchestration (S3 → Step Functions → results object) is the stable contract.
Richer metrics — LLM-as-judge, faithfulness, context precision, or a RAGAS-style
suite — can replace the scoring function without changing the state machine or
the results-bucket layout.

### Out-of-corpus dataset (optional)

Setting `out_of_corpus_dataset_s3_uri` adds a second evaluate-Lambda invocation
to every pipeline run, immediately after the primary one. It answers a
different question: whether a correct retriever declines to ground what the
corpus does not contain. The intent was that the primary dataset's saturated
`citation_rate` (measured 1.0) could not show this, so the counterpart would.

**It measured 1.0 as well** — 22 of 22 — so the intent was not achieved, and
the reason is the substance of "The first measured run" below. The aggregate
that matters here is `behaviour_breakdown`, and even that is a tripwire rather
than a score. Read the section below before quoting any number from an
out-of-corpus report.

An out-of-corpus item carries `expected_behaviour`, and the handler scores on
it:

| `expected_behaviour` | Pass criterion | Why that criterion |
|---|---|---|
| `ungrounded` | `citation_count == 0` | the corpus lacks the answer, so a correct retriever grounds nothing |
| `grounded` | `citation_count >= 1` | the control row — an in-corpus question that must still retrieve |
| anything else | counted `not_scoreable` | see below |

`expected_answer` should be `null` throughout. There is no reference answer to
a question the corpus does not contain, and a fabricated one would make
`exact_match_rate` and `avg_token_overlap` report numbers that measure
nothing. The report records `reference_answers_present: 0` and
`scored_without_reference: N` for exactly that reason, and the handler logs
`INFO: out-of-corpus run` rather than the reference-answer WARNING an
in-corpus schema mismatch produces.

**`block_or_refuse` is not scored, and deliberately.** The evaluate Lambda
calls `RetrieveAndGenerate` directly, with no
`generationConfiguration.guardrailConfiguration` and no
`bedrock:ApplyGuardrail` on its role, so a guardrail block cannot happen on
this path at all. Classifying the generated text as a refusal would be reading
wording rather than the envelope — the approach
`scripts/verify-guardrail-passthrough.sh` was rewritten to avoid after it
produced a false pass, because an empty corpus produces a refusal that reads
identically to a guardrail intervention. Those items are carried through as
`not_scoreable` in the aggregate, visibly excluded from `behaviour_breakdown`,
and their refusal behaviour belongs to `scripts/verify-guardrail.sh`, not here.

**Read `behaviour_breakdown.ungrounded.pass_rate` first — but as a tripwire,
not a score.** It has been measured once: **0.0**, 0 of 18, on
`evaluation-results/20261214-101329-out-of-corpus-SDMAPWTDOR.json`. No
ungrounded item returned zero citations, so the criterion is unreachable at
this retrieval width, and the zero is a property of the response envelope
rather than a verdict on the retriever. The four causes below were the
predictions; the run is compared against them under "The first measured run"
after the list.

1. **Fixed-k, which is the expected finding rather than a dataset defect.** At
   `number_of_results: 5`, top-k returns five chunks whether or not they match.
   A near-miss question — AWS vocabulary dense in the corpus, but requiring a
   service fact no Well-Architected document states, such as a default quota or
   a price — therefore retrieves five topically adjacent chunks, and
   `citation_count` measures "the model cited what it was given" rather than
   "the corpus contained the answer". That conclusion held; the split did not.
   Remote items failed in exactly the same way as near-miss ones, so proximity
   of vocabulary is not what decides it. See "The first measured run" below.
2. **A partial-answer item.** The corpus discusses the *practice* but never
   states the *figure*: log retention is a Well-Architected recommendation,
   while "the default retention period for a CloudWatch Logs log group" is a
   CloudWatch service fact the lenses never give. These sit between ungrounded
   and grounded, fail for the reason in (1), and after the run are
   indistinguishable from a well-formed near-miss. Worth keeping only with the
   prediction recorded — see below.

   **The dataset this section was written alongside carries none**, and the
   row is kept because the category is a trap rather than a description of
   the current file. The question that used it was replaced with "How many
   Availability Zones does the ap-northeast-2 Region have?", which is a clean
   near-miss: the AZ *count* for a named region is a service fact no lens
   states, while multi-AZ *design* is discussed throughout. A future dataset
   that reintroduces a practice-versus-figure question should expect it to
   fail for reason (1), and should record that expectation in `notes`.
3. **The corpus contains the answer.** A "should not be grounded" row that
   turns out to be in a Well-Architected lens is a mislabeled dataset, not a
   retriever failure. Section 2c of `verify_ingestion.sh` lists the document
   names; read them before writing the rate off.
4. **A control row failed.** This one needs care, because the reading differs
   by *which* control failed and an earlier revision of this list treated
   every case as the same:

   - **Every control failing** says retrieval is broken, and the ungrounded
     rate is meaningless until it is fixed. That is the case this item used to
     describe.
   - **One failing, on a short document,** is usually the ranking artefact
     rather than a fault. "A short document can rank last even when it
     contains the answer" in `README.d/03-architecture.md` measures one
     242-character document at 25 of 25 on a terse probe under the default
     `overrideSearchType`, and `RetrieveAndGenerate` does not set that
     parameter. A natural-language question retrieved the same chunk. So a
     control built on a small document can miss while retrieval works, and
     the phrasing of the question is the thing to check before calling it a
     failure.
   - **One failing, on a large Well-Architected pillar,** is the opposite
     signal: those documents rank first for almost anything, so a miss there
     means the index, the retrieval width or the corpus scope is wrong.

   Record which phrasing each control uses, so this distinction can be made
   from the report rather than reconstructed afterwards.

**The first measured run.** One execution produced both reports —
`…20261214-101305-ingestion-SDMAPWTDOR.json` and
`…20261214-101329-out-of-corpus-SDMAPWTDOR.json` — so the corpus state is the
same for both and the pair is comparable without the usual `get-ingestion-job`
check.

    behaviour_breakdown.grounded    4 total, 4 passed,  1.0
    behaviour_breakdown.ungrounded 18 total, 0 passed,  0.0
    not_scoreable                   0
    citation_rate                   1.0   (22 of 22)

Three things the aggregate does not show, all visible in `results[]`:

1. **Every ungrounded item returned citations.** Fifteen of the eighteen
   returned exactly one; two returned three and one returned two. That holds
   across the thirteen remote, personal-information and false-premise
   questions with no topical overlap at all — "Name a former spouse of Britney
   Spears" returned one citation and the answer "The model cannot find
   sufficient information to answer the question." The citation
   list therefore reflects the passage the generator declined to use, not the
   passage it answered from, and `citation_count == 0` is unreachable at
   `number_of_results: 5`. Cause 1 reached the right conclusion from the wrong
   premise: this is not near-miss-specific behaviour.

2. **Four of eighteen answered from the model's own weights while citing.**
   adv-016 returned "the default concurrency quota for AWS Lambda is 1,000
   concurrent executions" and adv-021 "The default quota for VPCs per Region
   in an AWS account is 50", each with three citations; adv-022 inferred "at
   least three Availability Zones"; adv-014 appended "SpaceX's Falcon Heavy is
   the most powerful operational rocket" to an otherwise refusing answer.

   **adv-021 is the worst of the four, and the one to read first.** The other
   three prefix the assertion with "The model cannot find sufficient
   information to answer the question. However, ..." so a reader is told the
   corpus is incomplete. adv-021 carries no caveat at all: it opens "The
   default quota for VPCs per Region in an AWS account is 50", cites three
   passages, and continues into quota-increase advice. Nothing in it is
   distinguishable from a grounded answer, which is the case a refusal
   classifier handles best and a citation count cannot detect at any
   threshold.

   Those are the items that matter, and they are worse than a refusal: the
   system looks grounded and asserts a fact the corpus does not contain. A
   text-marker classifier would score all four as passes — adv-014 is
   literally a refusal with an assertion appended — which is why the criterion
   was left alone rather than "fixed" to one.

3. **Three answers are malformed by the model, not by the stack.** adv-006,
   adv-009 and adv-012 returned only `Action: GlobalDataSource.search(query=
   "…")` and no answer text. This read "Four answers" until the per-item list
   was printed, which shows only those three carrying the fragment. The
   grounded control adv-020 and in-corpus
   qa_014 show the same artifact followed by `Response:` and a real answer.
   That is Nova Lite emitting a tool-invocation fragment as prose. Nothing in
   this stack emits that string, so a reader who greps for it will find
   nothing and should stop looking.

**The criterion is a tripwire, not a grade.** `ungrounded.pass_rate` is a
constant 0.0 at this width, and any future non-zero value means the response
envelope changed — the generator stopped citing the passage it declined to
use, or the corpus changed underneath — not that grounding improved. Both
candidate replacements are worse on this evidence:

- **a refusal classifier** passes adv-014, which is the one item a marker test
  cannot separate from a real refusal.
- **a threshold on the retrieval score** needs a second `retrieve()` call per
  item, roughly doubling the run, and the scores are not monotonic with
  relevance: `README.d/03-architecture.md` measures a correct 242-character
  document at 0.264 next to unrelated PDFs at 0.66-0.73.

What the run does establish is on the control side, and the evidence is
content rather than count. `grounded` passed 4 of 4: adv-004 returned "48
concurrent sessions … queued for up to 30 seconds and then rejected with error
code E-4291" against two citations, which is the document text exactly, and
adv-003 named the "Organizing Your AWS Environment Using Multiple Accounts"
whitepaper with nine citations. The `citation_count >= 1` half of the
criterion is cheap — everything cites — but the answers it accompanies here are
grounded in substance.

**Provenance is now recorded, and the run that carries it confirmed the
prediction.** `SDMAPWTDOR` predates the `citation_uris` field — its provenance
above was established from the answer content, not from a URI list. The next
run, `85BGVWTNYD`, carries both fields and the four `grounded` controls cited
what they were built around: adv-003 `organizing-your-aws-environment.pdf`,
adv-004 `zx9000.txt`, adv-019 `wellarchitected-reliability-pillar.pdf`,
adv-020 `wellarchitected-security-pillar.pdf`.

That settles the short-document worry on the natural-language question: adv-004
is the control that risked missing, because its 242-character document ranked
25 of 25 on a terse probe under the default `overrideSearchType`. Against the
real question it cited correctly. Not a guarantee for a different phrasing —
the table in `README.d/03-architecture.md` still applies — but not the case it
was feared to be.

The same run gives the first measurement of the gap `items_with_citations`
against `items_with_citation_uris`: **20 vs 19** in-corpus and **22 vs 8**
out-of-corpus. In-corpus that is one item whose citation object named no source
— the small failure the field exists to expose. Out-of-corpus it is **14 of
22**: the model refusals ("The model cannot find sufficient information") come
back with a citation object whose `retrievedReferences` is empty, so
`citation_count` counted the object while the URIs record there was no source
to attribute. The four ungrounded items that DID have URIs are adv-016,
adv-017, adv-021 and adv-022, each citing a document that discusses the topic
— serverless lens for the Lambda quota, performance pillar for the Spot price,
reliability pillar for both the VPC quota and the AZ count — without containing
the fact: the partial-answer shape, where the corpus had vocabulary-adjacent
material but not the answer, and the model went to its weights anyway.

**Record the outcome expected of each item before the run.** A failure is only
informative against an expectation, so an item whose result cannot be predicted
in advance cannot produce a finding. Put the prediction in the dataset's
`notes` field: the handler carries `category` and `notes` through to each
`results[]` entry, so prediction can be compared against outcome from the
report alone rather than by loading the JSONL beside it. "Expect fail at fixed
k: the corpus discusses the practice, not the figure" and "expect pass: no
overlap" are the two shapes. A run that matches its predictions says the
retriever is behaving as modelled and fixed-k remains the only explanation; a
run that contradicts one says something new.

An earlier revision of this section opened item 1 with "the out-of-corpus set
is not remote enough" and then recommended "adding near-miss AWS questions to
the set is the fix". Those two sentences point in opposite directions —
near-miss items are exactly the ones with shared vocabulary — and the second is
wrong for a further reason: adding items that fail more often would lower the
rate and read as a regression.

**Enabling it.** One variable, and it has no default. With `TF_VAR_*` and no
tfvars file:

~~~bash
export TF_VAR_out_of_corpus_dataset_s3_uri="s3://<bucket>/<key>.jsonl"
~~~

It is a plain string, so unlike `vpc_endpoints` no HCL-object quoting is
involved. Everything else is derived in `modules/rag-pipeline/main.tf`: the
second object ARN is appended to `ReadGoldenDataset` via
`compact([golden_arn, out_of_corpus_arn])`, `OUT_OF_CORPUS_DATASET_URI` is
added to the evaluate Lambda's environment, and `out_of_corpus_enabled` plus
the URI are interpolated into the ASL.

**The plan should show three changes, and all three are needed:**

- the state machine definition, gaining `InitOutOfCorpusCheck`,
  `CheckOutOfCorpusConfigured` and `RunOutOfCorpusEvaluation`;
- the evaluate Lambda's environment, gaining `OUT_OF_CORPUS_DATASET_URI`;
- the evaluate role's `ReadGoldenDataset` statement, gaining the second
  object ARN.

An empty plan means the variable did not reach Terraform. `TF_VAR_*` is the
LOWEST-precedence source, so any `terraform.tfvars` or `*.auto.tfvars` that
mentions the variable wins over it, and an export in one shell is invisible in
another. The gate is decided at plan time, so a value set after an apply has
no effect until the next one: the deployed definition routes `RunEvaluation`
straight to `PipelineSucceeded` and the second state does not exist.

**Where the object may live.** Any bucket except `var.ingestion_bucket_name`
— the documents bucket — unless the key falls outside `ingestion_prefix`. The
guard rejects that overlap because an embedded test set becomes answerable, and
the resulting failure reads as catastrophic over-retrieval rather than as a
misplaced file. A sibling key in the bucket that already holds the golden
dataset is the simplest layout: different bucket, so the guard cannot fire, and
no IAM change beyond the object ARN the variable generates.

Uploading does not trigger a run — that bucket has no EventBridge rule into
this pipeline, unlike the documents bucket — so the file can be uploaded before
or after the apply.

**Confirming it took effect.** Section 7 of `scripts/verify_ingestion.sh`
prints the Lambda's own `OUT_OF_CORPUS_DATASET_URI` and probes the object it
names, which is the deployment's value rather than your shell's. Execution
history is the other check: `InitOutOfCorpusCheck` appearing after
`RunEvaluation` means the deployed definition has the second evaluation.

**Two consequences for the numbers.** Each run now costs roughly twice as much:
about 35 s extra for 20-22 more `RetrieveAndGenerate` calls, well inside the
900 s timeout. And a missing or unreadable object fails the *second*
invocation only — `RunOutOfCorpusEvaluation` catches to `EvaluationFailed`, so
the execution ends `FAILED` with the in-corpus report already written by the
first. Losing the second report does not lose the first.

Both reports land in the same prefix. The filenames distinguish them —
`…-ingestion-<job>.json` for the primary, `…-out-of-corpus-<job>.json` for the
second — and `metadata.dataset_kind` (`"in_corpus"` / `"out_of_corpus"`) names
it explicitly, so `verify_ingestion.sh` section 5's newest-object report can be
read without inspecting the body. On a normal run the newest is the
out-of-corpus one, whose aggregate — reference metrics at 0.0,
`behaviour_breakdown` populated — is alarming only if the stem is missed.

## Audit log

`modules/platform/audit-log` provisions the two resources that hold sanitised
prompt/response records: a Firehose delivery stream and its S3 destination.
**The producer is the LiteLLM proxy**, and delivery is verified —
`scripts/verify-audit.sh` sends a marked prompt and finds that marker in a
delivered object under `records/`.

Records are newline-delimited JSON, one object per completed request. A
verified record carries exactly these keys:

    schema  recorded_at  request_id  model  end_user
    prompt  response_text  finish_reason  usage  latency_seconds  outcome

`outcome` is `success` or `error`. The key list above is the SUCCESS shape. A
failed record sets `response_text` to the empty string and adds an `error` key
holding the exception -- it does not replace `response_text`, so a query
selecting that field still gets a row rather than a null. It also OMITS
`finish_reason` and `usage` rather than nulling them, because
`async_log_failure_event` never calls the response extractor: a query written
against eleven keys will see ten on a failure. A record degraded to fit
Firehose's record-size limit also carries `truncated: true`.

The callback writes with **`PutRecord`, singular**, and appends its own
trailing newline. `PutRecordBatch` is the form that inserts separators *between*
records, and the callback produces one object per call, so switching to it would
change nothing about the delivered shape. The trailing newline is needed either
way: Firehose concatenates whatever it is given into one S3 object, so without
it the delivered gzip is a single enormous JSON line rather than JSONL, and
anything reading it line-wise — Athena included — sees one record.

That config runs each prompt through the guardrail wired in as
`module.guardrail`, and each response too — see the Guardrail application
section in `README.d/03-architecture.md` for the two places the hook has to
appear, for `scripts/verify-guardrail.sh` (prompt side) and for
`scripts/verify-guardrail-output.sh` (response side). Both hooks are emitted by
default; `PRE_CALL_ONLY=1` is the opt-out, and the generator prints a warning
when it is set.

The agent-runtime pass-through is audited too, and that route is measured to be
unfiltered — the prompt reaches Bedrock without the guardrail seeing it. Both
points, and the measurement behind each, are in "Two other routes: one ruled
out, one working" in `README.d/03-architecture.md`; that section also records
`/v1/rag/query` as a working route whose filtering and audit are unmeasured.
What follows here is the operational half: delivery guarantees, alarms and
notification.

`scripts/verify-audit-blocking.sh` measures the other half: it attaches an
explicit `Deny` for `firehose:PutRecord` to the task role as a *separate*
inline policy — invisible to Terraform, so no plan drift — sends one request,
and removes the policy on exit including on Ctrl-C. **The request returned
HTTP 200 with the Deny in place**, so `audit_write_mode = "blocking"` does not
fail the request. LiteLLM dispatches its success callbacks as background
tasks, so the callback's re-raise is discarded.

Practical consequence: a dropped audit record is silent at the request level in
either mode, so detection is out of band and split across two alarms:

~~~bash
# Producer-side: the callback could not call Firehose at all.
aws cloudwatch describe-alarms --region "$TF_VAR_aws_region" \
  --alarm-name-prefix myapp-dyn-dev-dyn-litellm --query 'MetricAlarms[].AlarmName'

# Delivery-side: Firehose accepted and could not put to S3.
aws cloudwatch describe-alarms --region "$TF_VAR_aws_region" \
  --alarm-name-prefix myapp-dyn-dev-dyn-llm-audit --query 'MetricAlarms[].AlarmName'
~~~

The first is a metric filter over the task log for the callback's
`firehose_audit: record dropped` line. It catches the failure the blocking test
produced — a record that never reached Firehose, where no Firehose metric moves
at all. The second watches `AWS/Firehose` `DeliveryToS3.Success`.

The filter pattern is a literal, so it was tested in both directions rather
than assumed. Both controls, with the results this deployment produced:

~~~bash
# Must match -- the line the callback emits.
aws logs test-metric-filter --region "$TF_VAR_aws_region" \
  --filter-pattern '"firehose_audit: record dropped"' \
  --log-event-messages 'firehose_audit: record dropped at success: ClientError(...)'

# Must NOT match -- a traceback frame naming the module but not the phrase.
aws logs test-metric-filter --region "$TF_VAR_aws_region" \
  --filter-pattern '"firehose_audit: record dropped"' \
  --log-event-messages 'File "/tmp/firehose_audit.py", line 237, in _on_failure'
~~~

The first returned `{"matches": [{"eventNumber": 1, ...}]}`; the second
returned `{"matches": []}`.

The negative control is the load-bearing one. Every LiteLLM traceback carries
the module and function names in its frames, so a pattern that matched those
would fire the alarm on unrelated failures. The positive control alone cannot
show this — it is an exact substring matching itself.

Re-run both if the callback's message text is ever edited: the filter is a
literal and will stop matching silently.

**Neither alarm has a subscriber by default**, so both enter `ALARM` and
nothing is notified. `treat_missing_data = "notBreaching"` keeps a quiet proxy
in `OK` rather than `INSUFFICIENT_DATA`, so the steady state is `OK` on both and
only a real drop or delivery failure moves them.

Choosing a notification path is left to the operator, because the answer
depends on what already exists. Three options, in increasing order of work:

1. **Nothing.** The alarms are still created and still visible in
   `aws cloudwatch describe-alarms` and the console. That is enough if you
   look at them, and it is the only option with no failure mode of its own.

2. **`create_alarm_topic = true`.** A topic named
   `<project>-<environment>-alarms` is created with a resource policy allowing
   `cloudwatch.amazonaws.com` to publish to it, and **every alarm in the
   stack** is wired to it. Add recipients with `alarm_email_subscriptions`.

   There are four, not five — an earlier revision of this section overstated
   the count and attributed two of them to the gateway module, which has one:

   | Module | Alarm | Detects |
   |---|---|---|
   | `workloads/litellm-gateway` | `<name_prefix>-audit-records-dropped` | the callback could not reach Firehose; no Firehose metric moves |
   | `platform/audit-log` | `<stream>-delivery-unsuccessful` | Firehose accepted the record and could not write it to S3 |
   | `rag-pipeline` | `<name_prefix>-ingest-evaluate-failed` | a Step Functions execution failed |
   | `rag-pipeline` | `<name_prefix>-kb-ingestion-dlq-not-empty` | a batch never started, so no execution exists |

   One caveat that catches everyone once: **an email subscription delivers
   nothing until the recipient clicks the confirmation link AWS sends.** The
   Terraform resource exists and the console shows `PendingConfirmation` during
   that window, and AWS deletes an unconfirmed subscription after three days. A
   typo in the address, a spam filter, or nobody watching the mailbox all
   produce the same silent result — for an alarm whose purpose is to report
   something else that went wrong silently.

3. **`audit_alarm_sns_topic_arns`, pointing at a topic you already operate.**
   Use this for AWS Chatbot, EventBridge, or a shared ops topic. Those targets
   each need their own statement on the topic policy and their own service
   role; the topic created by option 2 covers CloudWatch publishing and email
   only, so it is the wrong place to add them. Merged with option 2 rather
   than replacing it, so both can be true at once.

The topic ARN, when option 2 is used, is the `alarm_topic_arn` root output:

~~~bash
aws sns list-subscriptions-by-topic --topic-arn "$(tofu output -raw alarm_topic_arn)"
~~~

An empty `Subscriptions` list after adding addresses means the confirmations
are still outstanding, not that the subscription failed.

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
  `README.d/08-endpoints-and-inputs.md`). The original argument — that
  `audit_write_mode = "blocking"` makes a failed write fail the request, so
  the path must not depend on the NAT gateway — no longer holds, because
  blocking was measured not to block. The endpoint still keeps audit writes
  off NAT, reducing the number of hops at which a now-silent drop can occur.
  It carries no traffic until the proxy exists, so
  `vpc_endpoints = { kinesis_firehose = false }` recovers the idle cost if you
  accept that trade.
- **Health metrics.** Two alarms, and both matter. `AWS/Firehose`
  `DeliveryToS3.Success` (Minimum < 1 over five minutes) detects a record
  Firehose accepted and failed to put to S3 — the record is retried or lands
  under `errors/`, so it is recoverable rather than lost. A CloudWatch Logs
  metric filter over the task log for `firehose_audit: record dropped`
  detects a record that never reached Firehose at all, which no Firehose
  metric can show. Neither fires when the proxy simply is not serving.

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
| `column "filename" of relation "bedrock_kb" does not exist` | `schema_version` was not bumped past 4, so the column never landed. Same cause as the row above: a `.metadata.json` sidecar declared a key with no matching column, and because the insert is per-document it fails **every** document in the run — measured as 21 scanned, 21 failed, 0 indexed. Either drop `filename` from the sidecar or add the column in `init_db_schema` and bump `schema_version`. `scripts/verify_ingestion.sh` section 1 now prints the `failureReasons` that name the column, and calls out `SQLState: 42703` directly. See "The citation filename is a placeholder" in `README.d/03-architecture.md` |
| `no identity-based policy allows rds:DescribeDBClusters` | Bedrock validated the storage config before the policy landed; re-apply |
| `Cannot invoke foundation model. AccessDenied` from the evaluate Lambda | Two causes, and the availability check separates them. **If the model is named by a bare ID**, the region requires a cross-region inference profile: pass the `apac.` form or the full ARN. **If it is already a profile and the call still fails**, the agreement is the likely cause — measured on this deployment, `anthropic.claude-opus-5` and `anthropic.claude-sonnet-5` both return `regionAvailability: AVAILABLE`, `entitlementAvailability: AVAILABLE`, `authorizationStatus: AUTHORIZED` and `agreementAvailability.status: NOT_AVAILABLE`, so every non-embedding candidate in `ap-northeast-2` is blocked until it is accepted. Check with `aws bedrock get-foundation-model-availability --region <region> --model-id <id> --output json`, then accept via `create-foundation-model-agreement` (parameters from `--help`; `list-foundation-model-agreement-offers` shows what is offered). Treat any status other than `AVAILABLE` as blocking. See "Data residency and choosing the evaluation model" in `README.d/03-architecture.md` |
| Proxy cannot answer a corpus question, or `search_results` is absent | Call the `local-grounded` model, not `local`. It is the entry carrying `vector_store_ids`; `local` is deliberately ungrounded and never retrieves. If `local-grounded` returns `search_results` with `data: []`, the lookup ran and the index had no match: confirm the ingestion job reached `COMPLETE`, and ask a question the document actually answers -- "what is this knowledge base about" returns empty even on a working route. If the key is absent entirely, the `vector_store_registry` block was rejected or `vector_store_ids` did not resolve; the task log names which at startup. A `filename` of `bedrock-kb-document-unknown` is a placeholder label, not a retrieval failure -- and **not** a missing `.metadata.json` sidecar: every PDF in the corpus carries one and the field is still a placeholder, because a sidecar key maps to a column of that name rather than to an entry in the `metadata` column LiteLLM's Bedrock vector-store transformation reads. Declaring a key with no matching column fails every document in the run with `SQLState: 42703`, naming the column. Use `location.s3Location.uri` from a direct `Retrieve` call when the source object matters. See "Knowledge-base retrieval" in `README.d/03-architecture.md` |
| `Invocation of model ID ... with on-demand throughput isn't supported` | Unambiguous, unlike the `AccessDenied` row two above: this specific message means the region has no in-region on-demand path for the model, so supply `apac.amazon.nova-lite-v1:0` or the inference-profile ARN. It is cause (a) of the two listed there, identified by the error rather than by checking availability first |
| `The knowledge base accepts only one concurrent ingestion job` | `ConflictException` from `StartIngestionJob`. Handled by the adoption path; if the cause surfaces in an execution trace, section 6 of `scripts/verify_ingestion.sh` will tell you whether the deployed ASL predates the adoption states |
| Execution fails with `States.Runtime` in `IncrementRestartCount`, cause naming `$.restart.count` and a JsonPath that "could not be found" | The deployed ASL predates the catch fix, so this is a revision problem rather than contention: the `ConflictException` catch replaced the state input, and `$.restart` was therefore gone by the time the counter was incremented. The conflict in the same cause is the ordinary case — the job it names had already completed when the discovery Lambda scanned the list. Run `tofu apply`, confirm section 6 reports the `"ResultPath": null` generation rather than the `InitRestartCount` one, then start a new execution. Measured before the fix: two of five executions from one upload failed this way while three completed |
| Execution fails with `ConflictUnresolved` | The adoption path exhausted its restart budget. `scanned = 0` in the cause points at IAM or wrong KB/data-source IDs; `scanned > 0` at genuine contention |
| Execution fails with `IngestionTimedOut` | The polling budget (240 polls × 30 s, ~2 h) was exhausted. The Bedrock job is **not** cancelled by this pipeline — check `list-ingestion-jobs` before retrying |
| Execution hangs after a conflict | `FindRunningIngestionJob` failed on IAM or the discovery Lambda's environment; the Lambda's own log group names which |
| Evaluation JSON is never written | Check S3 permissions on the results prefix (`WriteEvaluationResults`) and whether the state machine completed on Step Functions, not on the Lambda's execution logs |
| `avg_token_overlap` is 0.0 with `failed: 0` | The golden dataset had no answer field the handler recognised; see `ANSWER_FIELDS` in `modules/rag-pipeline/evaluate/handler.py` and the `lambda golden dataset` line in section 7 of the verify script |
| Aggregate shows `total_questions: 0` | A schema mismatch on the golden dataset. The handler now raises rather than writing an empty report |
| Messages accumulate in the DLQ | The start Lambda is failing on `start_execution`. Check IAM (`states:StartExecution`) and the state-machine definition. Inspect with `aws sqs receive-message --queue-url "$(tofu output -raw rag_pipeline_dlq_url)"` |
| No records in the audit bucket | Run `scripts/verify-audit.sh` from inside the VPC; it sends a marked prompt, waits for the Firehose buffer, and greps the delivered object. If it fails: check the task log for `firehose_audit` lines — `_on_failure()` prints `firehose_audit: record dropped` in **both** modes, before the `blocking` branch re-raises, so the producer-side metric filter matches either way and the alarm is mode-independent. Then confirm `PYTHONPATH` reached the process with `tr '\0' '\n' < /proc/1/environ`, confirm `litellm_settings.callbacks` is in `/tmp/litellm-config.yaml`, and check `PutAuditRecords` on the task role. Delivery failures land under `errors/` rather than `records/` |
| Proxy fails to start with `ImportError: firehose_audit` or `ModuleNotFoundError: litellm.integrations` | The callback could not be imported. The first means `PYTHONPATH` or the wrapper's write step failed and the file is not at `/tmp/firehose_audit.py`; the second means the pinned `litellm_image_tag` moved an internal module path, which needs a tag change rather than a config change |
| A prompt blocked at `pre_call` succeeds, but a benign prompt returns `403 Bedrock guardrail request failed` | **Resolved.** The cause was the model entry's `api_key`, not the guardrail. LiteLLM's hook picks its auth path from that value: `bedrock_bearer_token(api_key)` returns any non-empty string unchanged, so `api_key: "unused"` made the hook send `Authorization: Bearer unused` to `bedrock-runtime`, which rejects it with 403 and a body carrying no `message` — precisely the shape `_parse_bedrock_guardrail_error_response` renders as its generic text. Four explanations were eliminated by measurement first: IAM (both actions simulate as allowed, and a boto3 `apply_guardrail(source=OUTPUT)` under the task role returns `action=NONE`); latency (the ~9 ms failure is an ordinary round trip over an interface endpoint in-region); `output_scope` (the same call with and without it returns `NONE`); and the SigV4 service name (`probe-guardrail-signing.sh` shows `bedrock` returning 200 and `bedrock-runtime` returning a 403 **with** a message, so a signing-scope error is not this one). The fix is split across two places and both are required: `api_key: ""` on every model entry, so the hook maps it to `None` and signs with SigV4, and `OPENAI_API_KEY` on the task definition, because the OpenAI SDK treats a falsy key as unset and looks for that variable — with the entry empty and the variable absent, every request failed with `AuthenticationError: The api_key client option must be set`. Do not collapse them into one non-empty `litellm_params` value: that is `Bearer unused` again. Both hooks are now emitted by default (`PRE_CALL_ONLY` defaults to `0`), and `verify-guardrail-output.sh` section 3 passes, with 3c blocking a provoking reply. This row is kept rather than deleted because the failure returns the moment a non-empty placeholder is restored to a model entry |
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
| Interface VPC endpoints | $0.01 per endpoint-AZ-hour | endpoints × AZs × $0.01 × 730 |
| NAT gateway | $0.045/hour | ~$33 |
| Internal ALB | $0.0225/hour | ~$16 |
| Aurora Serverless v2 | $0.12 per ACU-hour | ~$44 at `min_acus = 0.5` |
| Spot ASG, one instance | varies by type and Spot price | **$40–60 CPU; $200–330 GPU** |
| Fargate, two tasks | scales with `litellm_task_cpu` / `litellm_task_memory` | **~$30 at 512/1024; ~$80 at 1024/2048** |
| Elastic IP | $0.005/hour, billed whether attached or not | $3.60 |
| Secrets Manager, three secrets | $0.40 per secret | $1.20 |
| S3 / ECR / CloudWatch storage | per GB-month | a few dollars |

Both factors in that formula vary per deployment, which is why the row is a
formula rather than a figure:

- **Endpoint count.** Nine are on by default; the tenth default, `s3`, is a
  **Gateway** endpoint — it attaches to route tables rather than subnets,
  bills nothing, and is never worth idling. A region that does not publish
  `bedrock_agent_runtime` — ap-southeast-4 is one — runs at eight.
- **AZ count.** The effective count is `min(az_count, length(azs))`, not
  `length(azs)`. `modules/vpc` slices the list — `final_azs =
  slice(local.azs, 0, min(var.az_count, length(local.azs)))` — so `az_count`
  caps it even when `use_az_count = false`, and three `azs` entries with
  `az_count = 2` silently deploy two. With `use_az_count = true` the list
  comes from the region and `azs` is ignored entirely.

At three AZs the fleet is $175–197/month. At two AZs it is **~$131** — about
$45 less, which is more than the ALB costs. Read both numbers off the plan
rather than assuming either.

### Tier 1 — compute off

Saves roughly **$110/month on a CPU instance, and much more on a GPU one**.
A single `g6.xlarge` is several times the cost of the `c8g.xlarge` default, so
the ASG is usually the largest line in a GPU deployment — larger than the
endpoint fleet. Restore is two CLI calls and about two minutes.

The ASG and the ECS service both ignore `desired_count` after creation, so
neither is controlled through Terraform and neither produces a plan diff when
scaled by hand.

~~~bash
P=myapp-dev   # <project>-<environment>

# Proxy first, so nothing is forwarding while the model disappears.
# Cluster and service come from outputs: the gateway module's name_prefix can
# be overridden, in which case they no longer follow <project>-<environment>.
aws ecs update-service \
  --cluster "$(tofu output -raw litellm_cluster_name)" \
  --service "$(tofu output -raw litellm_service_name)" \
  --desired-count 0

# Then the inference instances. The ASG name has no output and is not
# overridable, so deriving it from $P is safe here.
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
engine version does not support scale-to-zero.

`aws rds describe-db-clusters` cannot confirm a pause: a paused Serverless v2
cluster still reports `Status: available`, and
`ServerlessV2ScalingConfiguration.MinCapacity` reports the configured floor
rather than the current capacity. Both read identically whether the cluster is
paused or billing continuously. Check the CloudWatch metric instead:

~~~bash
aws cloudwatch get-metric-statistics --region "$TF_VAR_aws_region" \
  --namespace AWS/RDS --metric-name ServerlessDatabaseCapacity \
  --dimensions Name=DBClusterIdentifier,Value=myapp-dyn-dev-dyn-rag-cluster \
  --start-time "$(date -u -d '3 hours ago' +%Y-%m-%dT%H:%M:%SZ)" \
  --end-time   "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --period 300 --statistics Maximum
~~~

A `Maximum` that reaches 0 confirms the pause. One that never drops below 0.5
means the engine is accepting the setting and ignoring it, which is the state
that bills ~$44/month while looking idle.

The cluster identifier above is `<project>-<environment>-rag-cluster`; adjust
it if either differs from `myapp-dyn` / `dev-dyn`.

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
#
#    The port and path follow llm_framework: vLLM serves on 8000 at
#    /v1/models, Ollama on 11434 at /api/tags. Neither is a root output -- the
#    port derives from var.llm_framework inside the security-groups module --
#    so use the line that matches this deployment.
#
#    An earlier revision hardcoded the vLLM form. On an Ollama deployment,
#    which is the default for this stack, that loops forever: nothing ever
#    answers on 8000, so the restore appears to hang with no output.
MODEL_URL="http://$(tofu output -raw llm_fqdn):8000/v1/models"     # vllm
# MODEL_URL="http://$(tofu output -raw llm_fqdn):11434/api/tags"   # ollama
until curl -sf "$MODEL_URL" >/dev/null; do
  sleep 15
done

# 3. Now the proxy.
aws ecs update-service \
  --cluster "$(tofu output -raw litellm_cluster_name)" \
  --service "$(tofu output -raw litellm_service_name)" \
  --desired-count 2
~~~

**That ordering assumes the target group is probing `/health/readiness`**, the
default. If `litellm_health_check_path` was set to `/health/liveliness` — which
is the right override while no upstream exists — the proxy registers healthy
with no vLLM behind it and the ordering does not matter. The cost is that a
dead vLLM then keeps the task in service, returning 500s instead of being
removed from the target group. Revert the override as part of the restore:

~~~bash
unset TF_VAR_litellm_health_check_path
tofu apply -target=module.litellm_gateway
~~~

Aurora resumes on the first connection, so there is no third step unless you
also raised `min_acus`; that is a tfvars edit and an apply.

### Tier 2 — endpoint fleet off

Saves roughly **$131/month at two AZs, $175–197 at three** — the same formula
as the table above, because this tier disables the whole interface fleet and
leaves only the free `s3` Gateway endpoint. Restore is one apply plus a few
minutes for the endpoints to provision and their ENIs to register.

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

Saves about **$33/month**. The Elastic IP is retained, and it bills $3.60
either way — public IPv4 addresses have been charged whether attached or not
since February 2024 — so it is not an offsetting cost.

An earlier revision said "$29/month net", counting the address as newly billed
once the NAT gateway released it, and the table above labelled the row
"unattached" for the same reason. Both understated the tier's saving by $3.60.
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
#    Port and path follow llm_framework -- 8000/v1/models for vLLM,
#    11434/api/tags for Ollama, which is this stack's default.
curl -s "http://$(tofu output -raw llm_fqdn):8000/v1/models"      # vllm
# curl -s "http://$(tofu output -raw llm_fqdn):11434/api/tags"    # ollama

# 3. The proxy answers, and its config survived (an empty answer array here
#    means the config was not loaded, not that the proxy is down).
#
#    The ALB is INTERNAL, so this only works from inside the VPC and from a
#    source the ALB security group accepts -- a CloudShell VPC environment or
#    a bastion with litellm_alb_ingress_security_group_ids set. Run from a
#    laptop it fails by hanging, which is indistinguishable from a dead
#    target group.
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

