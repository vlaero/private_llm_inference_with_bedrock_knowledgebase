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
10. **Userdata ETags are content hashes of the rendered script.** They derive
    from `local.userdata_rendered`, so editing a script produces an in-place
    update on the `aws_s3_object`.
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
    `schema_version` (currently 4) on every SQL change. Version 3 added the
    `document_name` column that Bedrock writes without declaring it in
    `field_mapping`; version 4 added `filename` for the same reason. The rule
    behind both: every key a `.metadata.json` sidecar declares is inserted
    into a **column of that name**, not into the `metadata` column, so a key
    without a column fails the whole sync with `SQLState: 42703` naming the
    missing column — as both `document_name` (before v3) and `filename`
    (before v4) did.
16. **The Bedrock role needs `rds:DescribeDBClusters` and
    `rds:DescribeDBInstances`**, not just Data API writes, or
    `CreateKnowledgeBase` fails validation.
17. **The documents bucket stays outside the Aurora module.** Documents survive
    cluster rebuilds; vectors are recomputable.
18. **The Route 53 IAM policy is conditional.** It is created only when
    `enable_route53_update_policy` is true, which the root derives from
    `zone_name != null` rather than from `zone_arn`, so a replacement of the
    zone does not make the count unknown. With no private zone configured the
    instance has no permission to write a record, which is the correct
    behaviour.
19. **The ASL template ends in `.tftpl`, not `.json`.** `templatefile()` does
    not care about the extension, but JSON linters do — the `${...}`
    interpolation sites are not valid JSON until rendered. Renaming the file
    requires updating the `templatefile()` path in
    `modules/rag-pipeline/main.tf`.
20. **`ingestion_prefix` defaults to empty, not `/`.** S3 object keys never
    begin with a leading slash, so a `/` default would silence the EventBridge
    rule entirely. Supply the prefix as a plain string (`documents/`), not
    `/documents/`.
21. **`ingestion_prefix` governs both the trigger and the data-source scope.**
    A mismatch in either direction is silent: an object inside the synced
    scope but outside the trigger prefix is ingested only when something else
    triggers a run; an object inside the trigger prefix but outside the synced
    scope starts a job that finds nothing. Both derive from the same root
    variable so they cannot drift by configuration alone.
22. **SQS and Step Functions have different failure semantics.** The start
    Lambda fails as a unit on `start_execution` exceptions and SQS redelivers
    the batch up to `maxReceiveCount = 3` before parking messages in the DLQ.
    A malformed record inside the batch is silently skipped (not retried). A
    failure hidden inside the state machine — `StartIngestionJob`,
    `RetrieveAndGenerate`, evaluate Lambda — fails the execution, not the
    queue; look at Step Functions, not the DLQ.
23. **A `ConflictException` is not a failure.** Bedrock permits one
    concurrent ingestion job per data source. The state machine adopts the
    running job and polls it, or re-attempts the start if the lock holder has
    already finished. Do not interpret an adopted execution as a failed one;
    the pass markers are `InitAdoptCount` and `AdoptRunningJob` in the
    execution history, not the absence of `ConflictException`.

    The re-attempt is the part that broke, and it broke silently. The catch
    omitted `ResultPath`, which does not discard the error — it replaces the
    state input — so `$.restart` was gone before `IncrementRestartCount` read
    it and the execution failed with `States.Runtime` naming a missing
    JsonPath. Measured on one upload: two of five executions from a single
    batch took that path and failed, three completed, so a partly-successful
    run is the signature. The catch now sets `"ResultPath": null`; see item 31
    for the general rule.
24. **The adopted job's ID is what `RunEvaluation` records.** On the adoption
    path, `RunEvaluation` receives the adopted job's ID, not this execution's.
    A colliding pair of executions therefore both reach `RunEvaluation` and
    both write a report for the same ingestion job. That is deliberate — the
    report is the only artefact confirming the corpus was evaluated — and the
    two reports differ only by model non-determinism.
25. **The discovery Lambda must be invoked, not read.** `FindRunningIngestionJob`
    expects the `lambda:invoke` wrapper, so every downstream state reads
    `$.running.Payload.*` rather than `$.running.*`. This was verified against
    a live ingest and is why `lambda:InvokeFunction` is scoped to both the
    evaluation and discovery functions on the state-machine role.
26. **The golden dataset IAM is object-scoped.** `s3:GetObject` is granted on
    the exact object derived from `golden_dataset_s3_uri`; changing the URI
    changes the granted resource. A typo in the bucket part produces a plan
    against the wrong object and an `AccessDenied` at evaluation time.
27. **The golden dataset must lie outside the ingestion scope** when both live
    in the documents bucket. `validate_golden_dataset_separation` in
    `modules/rag-pipeline` rejects the combination at plan time; the reason is
    that embedded reference answers become retrievable and turn the evaluation
    into a self-fulfilling benchmark.
28. **The evaluation model accepts three forms, and `AccessDenied` has two
    causes — not one.** The forms are a bare foundation-model ID, a
    cross-region inference-profile ID prefixed `us.`/`eu.`/`apac.`/`us-gov.`,
    or a full ARN. The IAM policy covers all three, so an `AccessDenied` from
    RetrieveAndGenerate is usually not an IAM problem.

    Which cause it is, is decided by
    `aws bedrock get-foundation-model-availability`, not by trying the forms in
    order:

    **(a) the model is a bare ID and the region has no in-region on-demand
    path for it.** The error says so directly —
    `Invocation of model ID ... with on-demand throughput isn't supported` —
    and the fix is the `apac.` form or the full ARN. `amazon.nova-lite-v1:0` in
    ap-northeast-2 is this case.

    **(b) the model is already a profile and the account has not accepted the
    provider's agreement.** Measured on this deployment:
    `anthropic.claude-opus-5` and `anthropic.claude-sonnet-5` both return
    `regionAvailability: AVAILABLE`, `entitlementAvailability: AVAILABLE`,
    `authorizationStatus: AUTHORIZED` and
    `agreementAvailability.status: NOT_AVAILABLE`. Every non-embedding
    candidate in ap-northeast-2 fails here while looking perfectly available on
    the one field a reader would check. Accept it with
    `create-foundation-model-agreement`; `list-foundation-model-agreement-offers`
    shows what is on offer.

    An earlier revision of this constraint named only (a), which sent a reader
    whose model was already a profile to change a setting that was already
    correct. The full procedure, including the four gates and how to prove the
    deployed choice from the evaluation report, is in "Data residency and
    choosing the evaluation model" in `README.d/03-architecture.md`.

    A third failure is deliberately not in this list, because no API reports
    it: RetrieveAndGenerate accepts a specific subset of models, and a rejected
    one appears as `aggregate.failed` in the evaluation report with the Step
    Functions execution still `SUCCEEDED`.
29. **A `min_acus` of 0 auto-pauses the cluster but is not instantaneous.**
    `MinCapacity: 0` alone is not enough: it needs a supported
    `seconds_until_auto_pause` window (`MinCapacity = 0` is the only case in
    which Aurora accepts the argument) and an engine version AWS supports for
    scale-to-zero. Acceptance at apply is not evidence of pausing, and
    `aws rds describe-db-clusters` cannot supply that evidence: a paused
    Serverless v2 cluster still reports `Status: available`, and
    `ServerlessV2ScalingConfiguration.MinCapacity` reports the configured
    floor rather than the current capacity. Both read identically whether the
    cluster is paused or billing continuously. Only the CloudWatch
    `ServerlessDatabaseCapacity` metric distinguishes them — the query is in
    `README.d/15-idle-and-restore.md`.
30. **The evaluation Lambda timeout is 900 s — the Lambda maximum.** Rough
    budget: ~150 questions at 5 s each including cold start, or ~300 at 3 s
    each. Growing the golden dataset past this needs a batching orchestrator,
    not a longer timeout.
31. **A `Catch` without `ResultPath` replaces the state input; it does not
    discard the error.** The default is `$`, so the caught error object becomes
    the entire input to the next state and every earlier field is gone. The two
    other forms are the ones to use: `"ResultPath": null` discards the error and
    leaves the input intact, and `"ResultPath": "$.error"` keeps both. Both were
    already used elsewhere in `ingest_evaluate.asl.json.tftpl`, which is what
    made one omission hard to see — and it silently stripped `$.restart` from
    the adoption path, so `IncrementRestartCount` raised `States.Runtime`
    instead of counting and the restart budget never bounded anything. Any
    catch whose `Next` state reads a field set before the error needs `null` or
    a path; only a catch that routes straight to a `Fail` state can afford to
    omit it. The structural check in section 6 of `scripts/verify_ingestion.sh`
    greps for `"ResultPath": null` because a state name cannot show that the
    input survived.
