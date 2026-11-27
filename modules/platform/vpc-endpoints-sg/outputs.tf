output "security_group_id" {
  description = "ID of the VPC endpoint security group. Pass to modules/vpc-endpoints as sg_endpoint_id."
  value       = module.sg_vpc_endpoints.security_group_id
}

output "security_group_arn" {
  description = "ARN of the VPC endpoint security group."
  value       = module.sg_vpc_endpoints.security_group_arn
}
