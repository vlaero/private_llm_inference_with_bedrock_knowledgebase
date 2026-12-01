output "sg_inference_caller" {
  description = "Inference-caller security group (formerly sg_alb). The full terraform-aws-modules/security-group/aws module object; use .security_group_id for the id."
  value       = module.sg_inference_caller
}

output "sg_app" {
  value = module.sg_app
}

# The single port the app-tier security groups allow, derived from
# var.llm_framework. Exported so whatever fronts the instance — an ALB
# listener/target group, or DNS pointed straight at the instance IP — agrees
# with the security groups on one port. An ALB target group should also set
# health_check port = "traffic-port" so the health check uses this port.
output "llm_port" {
  description = "Inference server port derived from var.llm_framework (ollama -> 11434, vllm -> 8000)."
  value       = local.llm_port
}
