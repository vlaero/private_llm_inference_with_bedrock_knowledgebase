# Private LLM inference with a RAG knowledge base on AWS

OpenTofu/Terraform stack that stands up a self-contained, private LLM
environment: a Spot-backed GPU (or Inferentia2) Auto Scaling group serving
**vLLM** or **Ollama**, plus an **Aurora PostgreSQL + pgvector** cluster fronted
by an **Amazon Bedrock Knowledge Base** for retrieval-augmented generation.

Everything runs inside a dedicated VPC with no public ingress to the
application tier. Images are pulled through an **ECR pull-through cache**, AWS
service traffic goes over **VPC endpoints**, and the resulting model endpoint is
published in a **private Route 53 zone**.

---

## What this deploys

| Layer | Resources | Module |
|---|---|---|
| Network | VPC, public + private app + database subnets, IGW, NAT (reusing a persistent EIP), flow logs | `modules/vpc` |
| Egress control | Gateway (S3, DynamoDB) and Interface endpoints, driven by a catalogue with per-endpoint overrides | `modules/vpc-endpoints`, `modules/platform/vpc-endpoints-sg` |
| Image supply | ECR pull-through cache rules for Docker Hub, GHCR and ECR Public, credentials in Secrets Manager | `modules/ecr_pull_through` |
| Compute | Spot ASG on a DLAMI, gp3 OS + model volumes, userdata uploaded to S3 and fetched at boot | `modules/workloads/ec2-spot-llm-stack/asg-spot`, `.../security-groups` |
| State | S3 backup bucket for instance state, S3 model cache | `modules/s3-backup`, `asg-spot` |
| RAG store | Aurora PostgreSQL Serverless v2 with `pgvector`, schema/index bootstrap via RDS Data API | `modules/aurora-postgres-bedrock-knowledge-base` |
| Retrieval | Bedrock Knowledge Base (RDS storage backend) + S3 data source | `modules/aurora-postgres-bedrock-knowledge-base` |
| Documents | S3 bucket for source documents, kept separate from the cluster | `modules/platform/documents-bucket` |
| Naming | Private hosted zone; the A record is written by instance userdata | `modules/platform/private-dns-zone` |

> There is **no ALB** in this repository. The ALB security group is defined and
> exported (`alb_security_group_id`) for a caller that wants to front the
> inference server, but nothing creates the load balancer itself.

---

## Architecture

