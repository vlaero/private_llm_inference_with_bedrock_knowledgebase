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

## What this deploys

| Layer | Module | Notes |
|---|---|---|
| Network | `modules/vpc` | VPC, public + app + database subnets, IGW, NAT on a persistent EIP, flow logs |
| Egress | `modules/vpc-endpoints`, `modules/platform/vpc-endpoints-sg` | Gateway + interface endpoints from a catalogue; shared endpoint SG |
| Image supply | `modules/ecr_pull_through` | Docker Hub, GHCR and ECR Public caches; credentials in Secrets Manager |
| Compute | `modules/workloads/ec2-spot-llm-stack/asg-spot` | Launch template, ASG, IAM, userdata and model cache buckets |
| Security groups | `modules/workloads/ec2-spot-llm-stack/security-groups` | ALB SG (unattached) and app SG; derives the listening port |
| State | `modules/s3-backup` | Instance state backup bucket |
| RAG store | `modules/aurora-postgres-bedrock-knowledge-base` | Aurora Serverless v2, pgvector, schema bootstrap via RDS Data API |
| Retrieval | `modules/aurora-postgres-bedrock-knowledge-base` | Knowledge Base (RDS backend) plus an S3 data source |
| Documents | `modules/platform/documents-bucket` | Source documents, deliberately outside the cluster |
| Naming | `modules/platform/private-dns-zone` | Private zone only; the A record is written by instance userdata |

There is **no ALB** here. `alb_security_group_id` is exported for a caller that
wants to add one.
