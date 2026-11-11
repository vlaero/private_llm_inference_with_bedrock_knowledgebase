output "cluster_arn" {
  description = "ARN of the Aurora PostgreSQL Cluster"
  value       = aws_rds_cluster.rag_db.arn
}

output "cluster_endpoint" {
  description = "Writer endpoint for the Aurora cluster"
  value       = aws_rds_cluster.rag_db.endpoint
}

output "secrets_manager_secret_arn" {
  description = "ARN of the RDS-managed master user secret"
  value       = aws_rds_cluster.rag_db.master_user_secret[0].secret_arn
}

output "knowledge_base_id" {
  description = "ID of the provisioned Bedrock Knowledge Base"
  value       = aws_bedrockagent_knowledge_base.rag_kb.id
}

output "security_group_id" {
  description = "ID of the database security group"
  value       = aws_security_group.rag_db_sg.id
}

output "vector_dimension" {
  description = "Width of the bedrock_integration.bedrock_kb.vector column, resolved from var.vector_dimension or the embedding model's default. Any ingest job must send vectors of exactly this many dimensions."
  value       = local.vector_dimension
}
