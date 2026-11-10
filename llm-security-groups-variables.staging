variable "project" {
  description = "Project name"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID"
  type        = string
}

variable "llm_framework" {
  description = "Inference framework running on the app-tier instances. Determines the port used for both ALB ingress and ALB->app traffic: 'ollama' (11434) or 'vllm' (8000). The Inferentia2/Neuron path uses vLLM and therefore the same port as 'vllm'."
  type        = string
  default     = "ollama"

  validation {
    condition     = contains(["ollama", "vllm"], lower(var.llm_framework))
    error_message = "llm_framework must be either 'ollama' or 'vllm'."
  }
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
