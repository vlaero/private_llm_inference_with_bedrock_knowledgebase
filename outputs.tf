output "vpc_id" {
  value = module.vpc.vpc_id
}

output "public_subnets" {
  value = module.vpc.public_subnets
}

output "private_app_subnets" {
  value = module.vpc.private_subnets
}

output "alb_security_group_id" {
  value = module.security_groups.sg_alb.security_group_id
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
