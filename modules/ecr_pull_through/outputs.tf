# Outputs the exact base URL your ASG will need to use
output "dockerhub_repository_url" {
  # Changed .name to .id at the end of the data.aws_region reference
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.id}.amazonaws.com/${var.dockerhub_ecr_repository_prefix}"
  description = "The base ECR URL for pulling cached images"
}
output "github_repository_url" {
  # Changed .name to .id at the end of the data.aws_region reference
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.id}.amazonaws.com/${var.github_ecr_repository_prefix}"
  description = "The base ECR URL for pulling cached images"
}
output "ecr_public_repository_url" {
  # Changed .name to .id at the end of the data.aws_region reference
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.id}.amazonaws.com/${var.ecr_public_ecr_repository_prefix}"
  description = "The base ECR URL for pulling cached images"
}

