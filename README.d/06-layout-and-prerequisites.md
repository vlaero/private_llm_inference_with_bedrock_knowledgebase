## Repository layout



~~text

.

├── main.tf  variables.tf  outputs.tf  versions.tf

├── providers.tf            # AWS provider + default_tags

├── eip.tf                  # persistent NAT EIP

├── README.build.sh         # assembles README.md from README.d/

├── README.d/               # README source parts, .mmd holds Mermaid source

├── docs/diagrams/          # optional D2 sources + render.sh; not used by the build

└── modules/

    ├── vpc/  vpc-endpoints/  ecr_pull_through/  s3-backup/

    ├── aurora-postgres-bedrock-knowledge-base/

    ├── platform/           # documents-bucket, private-dns-zone, vpc-endpoints-sg

    └── workloads/ec2-spot-llm-stack/

                            # asg-spot, security-groups

~~



## Prerequisites



- OpenTofu or Terraform 1.10 or newer; AWS provider `~> 6.28.0`.

- AWS CLI on the machine running apply: `init_db_schema` shells out to

  `aws rds-data execute-statement`. CloudShell satisfies this.

- A Route 53 zone named by `zone_name`; the model record is created in the

  private zone of that name.

- Bedrock model access in `aws_region` for `embedding_model_id`.

- Four registry variables with no defaults: `dockerhub_username`,

  `dockerhub_password`, `github_username`, `github_password`.

- A remote state backend is strongly recommended. The `s3-backup` module backs

  up instance state, not Terraform state.

