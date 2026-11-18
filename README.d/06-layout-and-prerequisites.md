## Repository layout

~~text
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
    ├── rag-pipeline/       # ingest + evaluate (SQS + Lambdas + Step Functions)
    │                       # evaluate/handler.py, templates/*.tftpl
    ├── platform/           # documents-bucket, evaluation-results-bucket,
    │                       # private-dns-zone, vpc-endpoints-sg
    └── workloads/ec2-spot-llm-stack/
                            # asg-spot, security-groups
~~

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
- `python3.14` Lambda runtime published in `aws_region`. If your region
  lags behind, overriding `runtime = "python3.12"` on both Lambda resources
  in `modules/rag-pipeline/main.tf` is safe — the handler code is clean on
  either runtime.
- Six variables with no defaults: `dockerhub_username`,
  `dockerhub_password`, `github_username`, `github_password`,
  `knowledge_base_evaluation_model_id`, `golden_dataset_s3_uri`.
  `terraform.tfvars.example` documents each of them.
- A remote state backend is strongly recommended. The `s3-backup` module
  backs up instance state, not Terraform state.
