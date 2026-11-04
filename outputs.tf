output "vpc_id" {
  value = module.vpc.vpc_id
}

output "public_subnets" {
  value = module.vpc.public_subnets
}

output "private_app_subnets" {
  value = module.vpc.private_subnets
}

output "alb_security_group_id" {
  value = module.security_groups.sg_alb.security_group_id
}

output "app_security_group_id" {
  value = module.security_groups.sg_app.security_group_id
}

output "db_security_group_id" {
  value = module.security_groups.sg_db.security_group_id
}
