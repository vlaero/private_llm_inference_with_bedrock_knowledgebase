variable "record_name" {
   description = "host name for the DNS record"
   type        = string
   default     = null
}

variable "zone_name" {
   description = "zone name for the llm endpoint"
   type        = string
   default     = null
}

variable "vpc_id" {
   description = "VPC ID"
   type        = string
}

variable "tags" {
   description = "Common tags"
   type        = map(string)
   default     = {}
}
