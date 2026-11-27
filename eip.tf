# eip.tf - Persistent Elastic IP for NAT Gateway
resource "aws_eip" "nat" {
  # Always created, even when the NAT gateway is disabled, so that
  # aws_eip.nat[0] in main.tf is always a valid reference. Toggling this to
  # conditional count requires guarding the reference in main.tf with try().
  count = 1

  domain = "vpc"

  tags = merge(var.tags, {
    Name = "${var.project}-${var.environment}-nat-eip"
  })
}

output "nat_eip" {
  value = aws_eip.nat[0].public_ip
}

output "nat_eip_allocation_id" {
  value = aws_eip.nat[0].allocation_id
}
