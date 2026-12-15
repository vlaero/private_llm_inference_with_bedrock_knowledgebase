## Idling and restoring

A default deployment runs at roughly **$350/month**, and around three quarters
of that is in two line items that have nothing to do with traffic: the
interface endpoint fleet and the internal ALB. Both bill for existing, not for
being used.

There are three progressively deeper idle states below. Each trades restore
time for cost, and none of them touches the durable artefacts: the documents,
evaluation-results and audit buckets, the Terraform state, and the contents of
Secrets Manager all survive every tier, including the full destroy described in
`README.d/14-teardown.md`.

Read the table, then take the shallowest tier that gets you under the target.

### What costs what

Approximate, at the unit rates shown so the arithmetic can be re-derived
against current pricing for `aws_region`. Prices move, and a decision on the
last few dollars needs a current number rather than this one.

| Resource | Unit rate | Monthly at defaults |
|---|---|---|
| Interface VPC endpoints | $0.01 per endpoint-AZ-hour | endpoints × AZs × $0.01 × 730 |
| NAT gateway | $0.045/hour | ~$33 |
| Internal ALB | $0.0225/hour | ~$16 |
| Aurora Serverless v2 | $0.12 per ACU-hour | ~$44 at `min_acus = 0.5` |
| Spot ASG, one instance | varies by type and Spot price | **$40–60 CPU; $200–330 GPU** |
| Fargate, two tasks | scales with `litellm_task_cpu` / `litellm_task_memory` | **~$30 at 512/1024; ~$80 at 1024/2048** |
| Elastic IP | $0.005/hour, billed whether attached or not | $3.60 |
| Secrets Manager, three secrets | $0.40 per secret | $1.20 |
| S3 / ECR / CloudWatch storage | per GB-month | a few dollars |

Both factors in that formula vary per deployment, which is why the row is a
formula rather than a figure:

- **Endpoint count.** Nine are on by default; the tenth default, `s3`, is a
  **Gateway** endpoint — it attaches to route tables rather than subnets,
  bills nothing, and is never worth idling. A region that does not publish
  `bedrock_agent_runtime` — ap-southeast-4 is one — runs at eight.
- **AZ count.** The effective count is `min(az_count, length(azs))`, not
  `length(azs)`. `modules/vpc` slices the list — `final_azs =
  slice(local.azs, 0, min(var.az_count, length(local.azs)))` — so `az_count`
  caps it even when `use_az_count = false`, and three `azs` entries with
  `az_count = 2` silently deploy two. With `use_az_count = true` the list
  comes from the region and `azs` is ignored entirely.

At three AZs the fleet is $175–197/month. At two AZs it is **~$131** — about
$45 less, which is more than the ALB costs. Read both numbers off the plan
rather than assuming either.

### Tier 1 — compute off

Saves roughly **$110/month on a CPU instance, and much more on a GPU one**.
A single `g6.xlarge` is several times the cost of the `c8g.xlarge` default, so
the ASG is usually the largest line in a GPU deployment — larger than the
endpoint fleet. Restore is two CLI calls and about two minutes.

The ASG and the ECS service both ignore `desired_count` after creation, so
neither is controlled through Terraform and neither produces a plan diff when
scaled by hand.

~~~bash
P=myapp-dev   # <project>-<environment>

# Proxy first, so nothing is forwarding while the model disappears.
# Cluster and service come from outputs: the gateway module's name_prefix can
# be overridden, in which case they no longer follow <project>-<environment>.
aws ecs update-service \
  --cluster "$(tofu output -raw litellm_cluster_name)" \
  --service "$(tofu output -raw litellm_service_name)" \
  --desired-count 0

# Then the inference instances. The ASG name has no output and is not
# overridable, so deriving it from $P is safe here.
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name "$P-spot-asg" \
  --desired-capacity 0

# And the cluster, via tfvars rather than the API: this one is declarative.
#   aurora_postgres_min_acus = 0
tofu apply -var-file=dev.tfvars
~~~

`min_acus = 0` enables auto-pause. The cluster stops billing for compute after
`aurora_postgres_seconds_until_auto_pause` (default 300 s) with no connections
— it does not stop instantly, and the setting is silently not honoured if the
engine version does not support scale-to-zero.

`aws rds describe-db-clusters` cannot confirm a pause: a paused Serverless v2
cluster still reports `Status: available`, and
`ServerlessV2ScalingConfiguration.MinCapacity` reports the configured floor
rather than the current capacity. Both read identically whether the cluster is
paused or billing continuously. Check the CloudWatch metric instead:

~~~bash
aws cloudwatch get-metric-statistics --region "$TF_VAR_aws_region" \
  --namespace AWS/RDS --metric-name ServerlessDatabaseCapacity \
  --dimensions Name=DBClusterIdentifier,Value=myapp-dyn-dev-dyn-rag-cluster \
  --start-time "$(date -u -d '3 hours ago' +%Y-%m-%dT%H:%M:%SZ)" \
  --end-time   "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --period 300 --statistics Maximum
~~~

A `Maximum` that reaches 0 confirms the pause. One that never drops below 0.5
means the engine is accepting the setting and ignoring it, which is the state
that bills ~$44/month while looking idle.

The cluster identifier above is `<project>-<environment>-rag-cluster`; adjust
it if either differs from `myapp-dyn` / `dev-dyn`.

**Restore, in this order:**

~~~bash
P=myapp-dev

# 1. Instances up first. The proxy's readiness probe checks upstream
#    connectivity, so a proxy started first is marked unhealthy by the target
#    group and rolled back by the circuit breaker before vLLM is ready.
aws autoscaling set-desired-capacity \
  --auto-scaling-group-name "$P-spot-asg" \
  --desired-capacity 1

# 2. Wait for the model endpoint, not just the instance.
#
#    The port and path follow llm_framework: vLLM serves on 8000 at
#    /v1/models, Ollama on 11434 at /api/tags. Neither is a root output -- the
#    port derives from var.llm_framework inside the security-groups module --
#    so use the line that matches this deployment.
#
#    An earlier revision hardcoded the vLLM form. On an Ollama deployment,
#    which is the default for this stack, that loops forever: nothing ever
#    answers on 8000, so the restore appears to hang with no output.
MODEL_URL="http://$(tofu output -raw llm_fqdn):8000/v1/models"     # vllm
# MODEL_URL="http://$(tofu output -raw llm_fqdn):11434/api/tags"   # ollama
until curl -sf "$MODEL_URL" >/dev/null; do
  sleep 15
done

# 3. Now the proxy.
aws ecs update-service \
  --cluster "$(tofu output -raw litellm_cluster_name)" \
  --service "$(tofu output -raw litellm_service_name)" \
  --desired-count 2
~~~

**That ordering assumes the target group is probing `/health/readiness`**, the
default. If `litellm_health_check_path` was set to `/health/liveliness` — which
is the right override while no upstream exists — the proxy registers healthy
with no vLLM behind it and the ordering does not matter. The cost is that a
dead vLLM then keeps the task in service, returning 500s instead of being
removed from the target group. Revert the override as part of the restore:

~~~bash
unset TF_VAR_litellm_health_check_path
tofu apply -target=module.litellm_gateway
~~~

Aurora resumes on the first connection, so there is no third step unless you
also raised `min_acus`; that is a tfvars edit and an apply.

### Tier 2 — endpoint fleet off

Saves roughly **$131/month at two AZs, $175–197 at three** — the same formula
as the table above, because this tier disables the whole interface fleet and
leaves only the free `s3` Gateway endpoint. Restore is one apply plus a few
minutes for the endpoints to provision and their ENIs to register.

~~~hcl
# In dev.tfvars, on top of the Tier 1 changes.

# The whole map, not just the changed keys. var.vpc_endpoints is replaced
# wholesale rather than merged, so a partial map silently re-enables everything
# it does not mention. Leaving only s3 (Gateway, free) keeps every S3 read
# working; nothing else is in use while the stack is at rest.
vpc_endpoints = {
  bedrock_agent_runtime = false   # also required in ap-southeast-4 where running
  bedrock_runtime       = false
  ecr_api               = false
  ecr_dkr               = false
  ssm                   = false
  ssmmessages           = false
  logs                  = false
  secretsmanager        = false
  kinesis_firehose      = false
}

# Nothing should be able to wake the pipeline while it is idled. Without this,
# a single upload to the documents bucket starts a Step Functions execution
# that then runs with no endpoints and no `logs` endpoint to record the
# failure.
enable_documents_bucket_s3_trigger = false
~~~

**Before applying**, check nothing is mid-flight:

~~~bash
aws stepfunctions list-executions \
  --state-machine-arn "$(tofu output -raw rag_pipeline_state_machine_arn)" \
  --status-filter RUNNING
~~~

An execution caught by the endpoint removal falls back to NAT and mostly
succeeds, but it is tidier to let it finish.

Two capabilities are lost while idled, both by design: Session Manager cannot
reach an instance (there are none, and `ssm`/`ssmmessages` are off), and any
Lambda invocation goes unlogged because the `logs` endpoint is disabled rather
than merely unused.

**Restore:** the reverse. Endpoints first, because the ASG boot pulls images
through `ecr_api`/`ecr_dkr` and reads userdata from S3; with those endpoints
absent the boot still works but falls back to NAT, which is both slower and
exactly the traffic the endpoints exist to avoid.

~~~hcl
vpc_endpoints = { bedrock_agent_runtime = false }   # ap-southeast-4
enable_documents_bucket_s3_trigger = true
~~~

~~~bash
tofu apply -var-file=dev.tfvars
# then the Tier 1 restore sequence
~~~

### Tier 3 — NAT off

Saves about **$33/month**. The Elastic IP is retained, and it bills $3.60
either way — public IPv4 addresses have been charged whether attached or not
since February 2024 — so it is not an offsetting cost.

An earlier revision said "$29/month net", counting the address as newly billed
once the NAT gateway released it, and the table above labelled the row
"unattached" for the same reason. Both understated the tier's saving by $3.60.
Restore is one apply.

~~~hcl
enable_nat_gateway = false
~~~

The Elastic IP survives on purpose — `eip.tf` creates it unconditionally and
`main.tf` keeps `reuse_nat_ips = true` — because a changing egress address is
the one thing this stack is built to avoid. An unattached EIP bills a little;
that is the price of a stable address.

At this point nothing in the VPC has any egress at all: no NAT, no interface
endpoints. That is fine at rest and deliberate, but it means an instance is
unreachable for debugging without re-enabling NAT or the SSM endpoints first.

### What is left, and why

At Tier 3 the floor is about **$25/month**: the ALB, the EIP, the secrets and
the stored objects.

**There is no way to pause the ALB.** It bills for existing, and the only way
to stop paying is to destroy it. That means destroying
`module.litellm_gateway` — but that module's security group is referenced by
`module.vpc_endpoints_sg`, so a targeted destroy has to name both plus
`module.vpc_endpoints`, and the endpoint SG ends up holding rules that point at
a group that no longer exists. For $16/month it is not worth the state surgery
unless the deployment is dormant for months; below that threshold, leave it.

The same reasoning applies to the other near-zero items. The configuration
secret costs $0.40/month and holds the only copy of the proxy's master key; the
guardrail versions cost nothing and deleting them would break any caller pinned
to a version. Neither is worth touching.

### Verifying a restore

~~~bash
P=myapp-dev

# 1. The ASG has an instance and it reached InService.
aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names "$P-spot-asg" \
  --query 'AutoScalingGroups[0].Instances[].[InstanceId,LifecycleState,HealthStatus]' \
  --output table

# 2. The model endpoint answers. This is the dependency the proxy waits on.
#    Port and path follow llm_framework -- 8000/v1/models for vLLM,
#    11434/api/tags for Ollama, which is this stack's default.
curl -s "http://$(tofu output -raw llm_fqdn):8000/v1/models"      # vllm
# curl -s "http://$(tofu output -raw llm_fqdn):11434/api/tags"    # ollama

# 3. The proxy answers, and its config survived (an empty answer array here
#    means the config was not loaded, not that the proxy is down).
#
#    The ALB is INTERNAL, so this only works from inside the VPC and from a
#    source the ALB security group accepts -- a CloudShell VPC environment or
#    a bastion with litellm_alb_ingress_security_group_ids set. Run from a
#    laptop it fails by hanging, which is indistinguishable from a dead
#    target group.
curl -s "http://$(tofu output -raw litellm_alb_dns_name)/v1/models" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY"

# 4. The pipeline still works end to end.
KB_ID=$(tofu output -raw knowledge_base_id) \
DS_ID=$(tofu output -raw knowledge_base_data_source_id) \
RESULTS_BUCKET=$(tofu output -raw evaluation_results_bucket_id) \
GOLDEN_DATASET_URI=s3://.../aws_rag_golden_dataset.jsonl \
./scripts/verify_ingestion.sh
~~~

### Pitfalls worth knowing

- **`tofu plan` should be empty at each tier once applied.** A non-empty plan
  after scaling the ASG by hand is expected if `asg_desired_capacity` in tfvars
  disagrees with reality — but it is ignored, so a diff there means something
  else changed.
- **Queued messages outlive the idle.** With the trigger disabled no new
  messages arrive, and the event source mapping is disabled, so anything
  already in `ingestion_events` simply sits until restore. It is polled only
  when the mapping is re-enabled, and the main queue retains for 24 hours.
- **Auto-pause is not guaranteed by the setting.** It depends on the engine
  version. An engine without scale-to-zero accepts `min_acus = 0` and never
  pauses, which reads as "idle but still billing $44".
- **Spot capacity is not reserved.** A Tier 1 restore re-acquires Spot, and the
  requested types may be unavailable in the AZs offered at that moment. The ASG
  retries, but a restore can take longer than two minutes for reasons that have
  nothing to do with this stack.
- **Tier 2 disables the endpoint that logs failures.** If you are idling to
  investigate a problem, fix it first or keep `logs = true`.
