output "vpc_id" {
  value = module.vpc.vpc_id
}

output "public_subnets" {
  value = module.vpc.public_subnets
}

output "private_app_subnets" {
  value = module.vpc.private_subnets
}

output "inference_caller_security_group_id" {
  description = "Inference-caller security group, formerly alb_security_group_id. Attach to any workload that needs to call the app tier on llm_port: a public ALB, a Fargate proxy, a bastion. Attachment grants the call via sg_app's source rule; the group's own 0.0.0.0/0 ingress on llm_port is a separate grant and is not inherited by a workload whose container listens on another port."
  value       = module.security_groups.sg_inference_caller.security_group_id
}

output "app_security_group_id" {
  value = module.security_groups.sg_app.security_group_id
}

# --- Network ---
# The remaining subnet and route-table IDs, so callers do not have to read
# them out of state for gateway endpoint or diagnostic work.

output "private_db_subnets" {
  description = "Database-tier subnet IDs. The RAG Aurora cluster is deployed here; it must span at least two AZs."
  value       = module.vpc.database_subnets
}

output "private_route_table_ids" {
  description = "Private route table IDs. Gateway VPC endpoints (S3, DynamoDB) attach to these."
  value       = module.vpc.private_route_table_ids
}

# --- Security groups ---

output "vpc_endpoint_security_group_id" {
  description = "Security group attached to every interface VPC endpoint. Workloads must be registered as sources on it, or their traffic will not reach the endpoints."
  value       = module.vpc_endpoints_sg.security_group_id
}

output "rag_db_security_group_id" {
  description = "Security group of the Aurora RAG cluster. Allows 5432 from the app tier only."
  value       = module.aurora_postgres_bedrock_knowledge_base.security_group_id
}

# --- RAG store and Bedrock Knowledge Base ---
# knowledge_base_id and knowledge_base_data_source_id are what start-ingestion-job
# needs; they were previously reachable only via `tofu state show`.

output "rag_cluster_endpoint" {
  description = "Writer endpoint of the Aurora RAG cluster."
  value       = module.aurora_postgres_bedrock_knowledge_base.cluster_endpoint
}

output "rag_cluster_arn" {
  description = "ARN of the Aurora RAG cluster. Needed by rds-data:ExecuteStatement, which takes --resource-arn rather than a cluster identifier -- the reason an ad-hoc SQL check cannot be built from rag_cluster_endpoint alone. scripts/verify_ingestion.sh derives this itself via describe-db-clusters, which is why the gap went unnoticed."
  value       = module.aurora_postgres_bedrock_knowledge_base.cluster_arn
}

output "rag_master_secret_arn" {
  description = "ARN of the RDS-managed master user secret. The ARN is not itself a credential; read the secret with `aws secretsmanager get-secret-value`."
  value       = module.aurora_postgres_bedrock_knowledge_base.secrets_manager_secret_arn
}

output "rag_vector_dimension" {
  description = "Width of bedrock_integration.bedrock_kb.vector, resolved from the embedding model unless var.aurora_postgres_vector_dimension overrides it."
  value       = module.aurora_postgres_bedrock_knowledge_base.vector_dimension
}

output "knowledge_base_id" {
  description = "ID of the Bedrock Knowledge Base. Pass to `aws bedrock-agent start-ingestion-job` and to RetrieveAndGenerate."
  value       = module.aurora_postgres_bedrock_knowledge_base.knowledge_base_id
}

output "knowledge_base_data_source_id" {
  description = "ID of the S3 data source. Null when var.create_data_source is false, which is not the case at the root: it is set to true there."
  value       = module.aurora_postgres_bedrock_knowledge_base.data_source_id
}

output "knowledge_base_generation_model_arn" {
  description = <<-EOT
    ARN of the generation model that RetrieveAndGenerate invokes, resolved from
    knowledge_base_evaluation_model_id into whichever of the three accepted
    forms applied.

    One caller: the evaluate Lambda, which calls RetrieveAndGenerate directly
    and lets Bedrock generate.

    module.litellm_gateway also holds this ARN in model_arns. Its
    `local-grounded` route calls bedrock:Retrieve and then dispatches to the
    self-hosted vLLM, so it never invokes this model and never generates on
    Bedrock. The ARN is listed because enable_model_invocation = true requires
    a non-empty model_arns and the root has no other Bedrock generation model
    to name -- NOT because a knowledge base requires model invocation. An
    earlier revision of this description said that, and the pairing was
    removed as wrong about which call the proxy makes.

    The evaluation baseline therefore describes Bedrock generation only, not
    the proxy's output.

    A cross-region inference profile needs the underlying foundation-model ARN
    as well, which cannot be derived here, so pair this value with
    "arn:aws:bedrock:*::foundation-model/*" when enabling model invocation on
    the proxy.

    An earlier version of this description claimed the proxy invoked this
    model "for generation after retrieving chunks". It does not: retrieval is
    on the knowledge base, generation is on the GPU instance, and nothing in
    this stack calls InvokeModel with this ARN.
  EOT
  value       = module.rag_pipeline.evaluation_model_arn
}

# --- Ingest + evaluate pipeline ---
# The state machine, the two queues and the evaluate Lambda are created by the
# rag-pipeline module, so their identifiers are outputs rather than inputs.
# Exposing them at the root is what makes `tofu output -raw ...` sufficient for
# start-execution, lambda invoke, DLQ inspection and message replay, instead of
# a `tofu state show` plus an awk parse.

output "rag_pipeline_state_machine_arn" {
  description = "ARN of the ingest + evaluate Step Functions state machine. Start an execution against this to re-ingest and re-evaluate on demand."
  value       = module.rag_pipeline.state_machine_arn
}

output "evaluation_lambda_arn" {
  description = "ARN of the evaluate Lambda. Use with `aws lambda invoke --function-name` to re-evaluate an existing ingestion job without triggering a new ingest."
  value       = module.rag_pipeline.evaluation_lambda_arn
}

output "evaluation_lambda_name" {
  description = "Name of the evaluate Lambda. Convenient for `aws lambda invoke --function-name` and for locating the function's CloudWatch log group, /aws/lambda/<name>."
  value       = module.rag_pipeline.evaluation_lambda_name
}

output "rag_pipeline_queue_url" {
  description = "URL of the ingestion-events buffer queue, the queue the start Lambda reads. Needed to replay a DLQ message after fixing its cause: `aws sqs send-message --queue-url $(tofu output -raw rag_pipeline_queue_url)`. Also useful for a queue-depth check while an upload is in flight."
  value       = module.rag_pipeline.sqs_queue_url
}

output "rag_pipeline_dlq_url" {
  description = "URL of the ingestion dead-letter queue. Messages arrive here when the start Lambda fails three times on a batch, meaning no execution was ever created for those uploads. Use with `aws sqs receive-message` to inspect and `aws sqs send-message` to replay after fixing the cause."
  value       = module.rag_pipeline.sqs_dlq_url
}

# --- Private DNS ---

output "private_zone_id" {
  description = "ID of the private hosted zone."
  value       = module.dns.zone_id
}

output "private_zone_name" {
  description = "Name of the private hosted zone."
  value       = module.dns.zone_name
}

output "llm_fqdn" {
  description = "Fully-qualified name the instance userdata writes into the private zone. Resolvable only from inside the VPC."
  value       = module.dns.fqdn
}

# --- documents bucket ---

output "documents_bucket_arn" {
  description = "ARN of the documents bucket."
  value       = module.documents_bucket.bucket_arn
}

output "documents_bucket_id" {
  description = "id of the documents bucket."
  value       = module.documents_bucket.bucket_id
}

# --- evaluation-results bucket ---
#
# Exported so that scripts/verify_ingestion.sh's RESULTS_BUCKET can be filled
# in from `tofu output` rather than from `tofu state show` or from reading the
# evaluate Lambda's environment. The bucket name embeds an md5 hash of
# project/environment/region/account (see local.name_hash in
# modules/platform/evaluation-results-bucket/main.tf), so it cannot be
# derived by eye from the other variables.

output "evaluation_results_bucket_id" {
  description = "Name of the evaluation-results bucket. This is what RESULTS_BUCKET expects, and what the evaluate Lambda reads from its own environment."
  value       = module.evaluation_results_bucket.bucket_id
}

output "evaluation_results_bucket_arn" {
  description = "ARN of the evaluation-results bucket. Passed to module.rag_pipeline as results_bucket_arn and to the evaluate IAM policy's write statement."
  value       = module.evaluation_results_bucket.bucket_arn
}

# --- Audit log ---
# The bucket and delivery stream are provisioned here; the producer is
# module.litellm_gateway, which cannot be deployed until its configuration
# secret is populated. Exposing the identifiers so an operator can export the
# audit store before a destroy (see README.d/14-teardown.md) and confirm the
# proxy's firehose:PutRecord grant targets the correct stream.

output "audit_log_bucket_id" {
  description = "Name of the sanitised prompt/response audit-log bucket. Export this before `tofu destroy` if audit records have accumulated."
  value       = module.audit_log.bucket_id
}

output "audit_log_bucket_arn" {
  description = "ARN of the audit-log bucket."
  value       = module.audit_log.bucket_arn
}

output "audit_log_delivery_stream_arn" {
  description = "ARN of the Firehose delivery stream. The producing workload's task role must be granted firehose:PutRecord and firehose:PutRecordBatch on this ARN."
  value       = module.audit_log.delivery_stream_arn
}

output "audit_log_delivery_stream_name" {
  description = "Name of the Firehose delivery stream. Convenient for `aws firehose put-record --delivery-stream-name` and for CloudWatch metric dimensions."
  value       = module.audit_log.delivery_stream_name
}

# --- Content safety ---
# The guardrail is provisioned and versioned. The caller is
# module.litellm_gateway, whose task role grants bedrock:ApplyGuardrail on
# guardrail_arn -- the base ARN, without a version suffix, because the version
# travels as a request parameter and effective_version is the value to pass.

output "guardrail_id" {
  description = "ID of the Bedrock guardrail. Pass alongside guardrail_effective_version to ApplyGuardrail, or to RetrieveAndGenerate's guardrailConfiguration."
  value       = module.guardrail.guardrail_id
}

output "guardrail_arn" {
  description = "ARN of the Bedrock guardrail without a version suffix. This is what a caller's task role policy grants bedrock:ApplyGuardrail on."
  value       = module.guardrail.guardrail_arn
}

output "guardrail_effective_version" {
  description = "Guardrail version a caller should pass as a request parameter: the published version, because publish_version is true. Record it alongside the proxy's own configuration so a change can be audited after the fact."
  value       = module.guardrail.effective_version
}

# --- LiteLLM configuration secret ---
# The container exists so its ARN can be wired into the task definition today.
# It is empty until populated with `aws secretsmanager put-secret-value`; see
# the comment on module.litellm_config_secret in main.tf.

output "litellm_config_secret_arn" {
  description = "ARN of the LiteLLM configuration secret. Pass to module.litellm_gateway as config_secret_arn."
  value       = module.litellm_config_secret.secret_arn
}

output "litellm_config_secret_name" {
  description = "Name of the LiteLLM configuration secret, for `aws secretsmanager put-secret-value` when populating it out of band."
  value       = module.litellm_config_secret.secret_name
}

output "litellm_alb_dns_name" {
  description = "DNS name of the internal ALB fronting the LiteLLM proxy. Resolvable only from inside the VPC. Pair with litellm_alb_zone_id for a Route 53 alias record."
  value       = module.litellm_gateway.alb_dns_name
}

output "litellm_alb_zone_id" {
  description = "Hosted zone id of the internal ALB, for a Route 53 alias record."
  value       = module.litellm_gateway.alb_zone_id
}

output "litellm_service_name" {
  description = "Name of the ECS service. Use with `aws ecs update-service --force-new-deployment` to roll the task after a change Terraform cannot see -- a new secret version, for example, which the task reads at start."
  value       = module.litellm_gateway.service_name
}

output "litellm_cluster_name" {
  description = "Name of the ECS cluster the proxy service runs in. Exported because the idle/restore procedure scales the service by name, and the cluster name does not follow <project>-<environment> if the gateway module's name_prefix is overridden."
  value       = module.litellm_gateway.cluster_name
}

output "litellm_target_group_arn" {
  description = "ARN of the proxy's ALB target group. Pass to `aws elbv2 describe-target-health`, which is what distinguishes an unregistered target from a registered-but-unhealthy one when the ALB returns 503 -- a distinction no other output or log carries."
  value       = module.litellm_gateway.target_group_arn
}

output "litellm_security_group_id" {
  description = "Security group of the proxy tasks. Already registered on the endpoint SG by main.tf."
  value       = module.litellm_gateway.security_group_id
}

output "litellm_alb_security_group_id" {
  description = "Security group of the internal ALB. This is the group to add ingress to when making the proxy reachable."
  value       = module.litellm_gateway.alb_security_group_id
}
