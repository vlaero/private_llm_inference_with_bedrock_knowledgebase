variable "zone_name" {
  description = "Name of the private hosted zone, e.g. 'internal.example'."
  type        = string
  default     = null

  validation {
    condition     = var.zone_name == null || length(trimspace(var.zone_name)) > 0
    error_message = "zone_name, when set, must be a non-empty DNS zone name."
  }
}

variable "vpc_id" {
  description = "VPC ID the private zone is associated with."
  type        = string
}

variable "record_name" {
  description = <<-EOT
    Label (or full name) of the record a workload will create in this zone.
    Used only to compute the fqdn output — this module does not create
    records. Leave null if no workload needs a pre-computed name.
  EOT
  type        = string
  default     = null
}

variable "tags" {
  description = "Common tags"
  type        = map(string)
  default     = {}
}
