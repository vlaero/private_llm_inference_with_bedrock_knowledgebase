## Plan-time validators

Five `terraform_data` resources turn configuration mistakes into preconditions
rather than apply-time failures. Their messages are the fastest way to identify
what you got wrong:

| Resource | Enforces |
|---|---|
| `validate_db_subnets` (`modules/vpc`) | At least 2 AZs and 2 `private_db_subnets` when database subnets are enabled |
| `validate_vpc_endpoints` (`modules/vpc-endpoints`) | Known override keys, gateway endpoints have route tables, interface endpoints have subnets, no `private_dns` on a gateway, valid type |
| `validate_vpc_endpoints_sg` (`modules/platform/vpc-endpoints-sg`) | No duplicate source SG ids; port in 1-65535 |
| `validate_vector_dimension` (Aurora) | Model present in the dimension catalogue; chosen width is one the model can emit; width within 1-2000 |
| `validate_data_source_config` (Aurora) | `create_data_source = true` implies `data_source_bucket_arn` is set |
