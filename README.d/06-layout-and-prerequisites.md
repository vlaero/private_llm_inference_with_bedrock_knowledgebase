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
