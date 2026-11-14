## Critical constraints

Most of these exist to keep a value plan-time-known. Changing one turns a clear
error into a confusing one.

1. **The NAT EIP is always created.** `count = 1` unconditionally so
   `aws_eip.nat[0]` is always valid, even with the NAT disabled. Making it
   conditional requires guarding `main.tf` with `try()`.
2. **`main.tf` always sets `reuse_nat_ips = true`** and feeds either
   `external_nat_ip_ids` or the managed EIP, so toggling that variable shows a
   NAT change on plan.
3. **`single_nat_gateway` and `one_nat_gateway_per_az` are mutually exclusive**,
   enforced in `variables.tf`.
4. **`external_nat_ip_ids` is validated against `length(var.azs)`**, not the
   truncated AZ list, so it is stricter than the real NAT count when `az_count`
   truncates.
5. **`asg_desired_capacity` is ignored after creation** via `ignore_changes`.
   Scale through the ASG API, not by editing the variable.
6. **`asg_instance_types[0]` selects the userdata script.** Reordering can
   silently switch a vLLM deployment between CUDA and Neuron.
7. **AMI architecture and instance types must agree.** Defaults are Graviton
   with arm64. `inf2` instances are x86_64, so that path needs
   `asg_instance_types`, `ami_architecture` and `ami_name_filter` changed
   together.
8. **`min_size`, `max_size` and `key_name` are not exposed.** The ASG runs 0 to
   2 with no key pair.
9. **IMDS is required with hop limit 2.** Narrowing the hop limit breaks the
   in-container ECR credential path.
10. **Userdata ETags are not content hashes.** They derive from
    `jsonencode(local.userdata_vars)`, so `tofu plan` is the authority after
    editing a script.
11. **Running instances never re-run userdata.** The ASG tracks
    `latest_version`, so changes affect only later launches.
12. **`create_data_source` gates the data source, not the bucket ARN**, because
    a sibling-module bucket ARN is unknown at plan time and `count` rejects
    unknowns. The root passes a literal `true`.
13. **`vector_dimension` must match what the model emits.** Knowledge Bases does
    not pass the `dimensions` parameter, so Titan v2 always ingests at 1024.
    The HNSW index caps the column at 2000.
14. **`engine_version` must stay a string.** The instance reads it from the
    variable, not the computed cluster attribute, to avoid an inconsistent
    final plan.
15. **Editing the `init_db_schema` SQL does not re-run it.** Bump
    `schema_version` (currently 2) on every SQL change.
16. **The Bedrock role needs `rds:DescribeDBClusters` and
    `rds:DescribeDBInstances`**, not just Data API writes, or
    `CreateKnowledgeBase` fails validation.
17. **The documents bucket stays outside the Aurora module.** Documents survive
    cluster rebuilds; vectors are recomputable.
18. **The Route 53 IAM policy is conditional.** It is created only when
    `route53_zone_arn` is non-null, because an IAM resource policy with a null
    `Resource` fails validation. With no private zone configured the instance
    has no permission to write a record, which is the correct behaviour.
