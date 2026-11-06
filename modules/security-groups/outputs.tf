output "sg_alb" {
  value = module.sg_alb
}

output "sg_app" {
  value = module.sg_app
}

output "sg_db" {
  value = module.sg_db
}

output "sg_vpc_endpoints" {
  value = module.sg_vpc_endpoints
}

# Exported so the ALB listener and target group can bind to the same port
# the security groups allow. Set the target group health_check port to
# "traffic-port" so the health check uses this port too.
output "llm_port" {
  description = "Inference server port derived from var.llm_framework (ollama -> 11434, vllm -> 8000)."
  value       = local.llm_port
}
