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
