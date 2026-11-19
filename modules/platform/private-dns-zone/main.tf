# platform/private-dns-zone/main.tf
#
# Private hosted zone only. Individual records are owned by the workloads
# that need them — the ec2-spot-llm-stack userdata registers its own A
# record at boot — so this module never manages record lifecycle.
#
# The fqdn output is the name a workload should create. It is computed from
# record_name and zone_name; no record resource is created.
#
# The previous modules/private-dns module also created an
# aws_route53_record.server placeholder pointing at 127.0.0.1 with
# ignore_changes = [records]. That resource has moved to workload userdata;
# if it still exists in state, hand ownership over with:
#   terraform state rm 'module.dns.aws_route53_record.server'

locals {
  # Accept either a bare label ("llm") or a name that already ends with the
  # zone name ("llm.internal.example"). Returns null when either input is
  # unset, so the output can stay optional.
  fqdn = (
    var.record_name == null || var.zone_name == null ? null :
    endswith(var.record_name, ".${var.zone_name}") ? var.record_name :
    "${var.record_name}.${var.zone_name}"
  )
}

resource "aws_route53_zone" "this" {
  name = var.zone_name

  vpc {
    vpc_id = var.vpc_id
  }

  tags = var.tags
}
