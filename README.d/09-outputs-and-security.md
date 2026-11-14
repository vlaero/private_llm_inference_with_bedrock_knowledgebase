## Outputs

| Output | Description |
|---|---|
| `vpc_id`, `public_subnets`, `private_app_subnets`, `private_db_subnets` | Network identity |
| `private_route_table_ids` | Gateway endpoint attach targets |
| `alb_security_group_id`, `app_security_group_id`, `vpc_endpoint_security_group_id` | Security groups |
| `rag_db_security_group_id`, `rag_cluster_endpoint`, `rag_master_secret_arn`, `rag_vector_dimension` | Aurora |
| `knowledge_base_id`, `knowledge_base_data_source_id` | Bedrock |
| `private_zone_id`, `private_zone_name`, `llm_fqdn` | DNS; `llm_fqdn` is computed, no record is created by the module |
| `nat_eip`, `nat_eip_allocation_id` | Declared in `eip.tf`, not `outputs.tf` |

## Security groups

~~~text
0.0.0.0/0 --llm_port--> sg_alb --llm_port--> sg_app --> ASG
                                                |
                                                +-> Aurora 5432 (RAG SG source rule)
                                                +-> endpoints (endpoint SG source rule)
~~~

- `sg_alb` allows `0.0.0.0/0` on `llm_port` and is attached to nothing. It
  exists so a caller adding an ALB inherits a working rule set; until something
  is attached, no public ingress exists.
- `sg_app` has exactly one ingress rule, sourced from `sg_alb`. No CIDR
  ingress.
- `sg_app` must be listed in `source_security_group_ids` on the endpoint SG. A
  new workload added without that entry has its endpoint traffic silently
  dropped.
- The Aurora SG is not registered on the endpoint SG; Bedrock reaches the
  cluster AWS-side via the Data API.
- No port 22 ingress exists anywhere. Use Session Manager.
