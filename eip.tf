# eip.tf - Persistent Elastic IP for NAT Gateway
resource "aws_eip" "nat" {
  count = var.enable_nat_gateway ? 1 : 1 # Always create the EIP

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
