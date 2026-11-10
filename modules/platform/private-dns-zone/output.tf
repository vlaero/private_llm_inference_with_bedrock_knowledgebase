output "zone_arn" {
  value = aws_route53_zone.this.arn
}

output "zone_id" {
  value = aws_route53_zone.this.zone_id
}

output "zone_name" {
  description = "Name of the private hosted zone."
  value       = aws_route53_zone.this.name
}

# Computed, not resource-derived: the record itself is created by workload
# userdata. Returns null when record_name or zone_name is unset.
output "fqdn" {
  description = "Fully-qualified name a workload should create in this zone (computed, no record is created here)."
  value       = local.fqdn
}
