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
  description = "Inference framework running on the app-tier instances. Determines which port the ALB forwards to: 'ollama' (11434), 'vllm' (8000), or 'inf2' (Inferentia2/Neuron vLLM, also 8000)."
  type        = string
  default     = "ollama"

  validation {
    condition     = contains(["ollama", "vllm", "inf2"], lower(var.llm_framework))
    error_message = "llm_framework must be one of 'ollama', 'vllm', or 'inf2'."
  }
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
