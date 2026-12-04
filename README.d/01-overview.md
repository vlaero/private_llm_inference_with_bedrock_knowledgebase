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
