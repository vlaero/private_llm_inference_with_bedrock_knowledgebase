resource "aws_route53_zone" "this" {
  name = var.zone_name

  vpc {
    vpc_id = var.vpc_id
  }

  tags = var.tags
}

resource "aws_route53_record" "server" {
  zone_id = aws_route53_zone.this.zone_id
  name    = var.record_name
  type    = "A"
  ttl     = 30

  records = ["127.0.0.1"]

  lifecycle {
    ignore_changes = [records]
  }
}
