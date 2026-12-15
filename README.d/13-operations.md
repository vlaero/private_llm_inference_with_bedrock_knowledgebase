## Running the pipeline by hand

The full flow — including the adoption path a `ConflictException` takes — is
in "Ingest + evaluate pipeline" in `README.d/03-architecture.md`. It is not
repeated here. Two copies of the same diagram is how the two drifted apart
once already, and the architecture copy is the one the rest of that document
reasons about (which state sets which counter, why adoption is equivalent work
rather than skipping any).

What matters operationally is that **nothing runs on apply**. The state
machine fires on S3 upload, so cadence follows document arrival. The knowledge
base id, data source id, evaluation Lambda ARN, discovery Lambda ARN, golden
dataset URI and results prefix are baked into the ASL, so a manual run does
not need to supply them:

~~~bash
aws stepfunctions start-execution \
  --state-machine-arn "$(tofu output -raw rag_pipeline_state_machine_arn)" \
  --input '{"trigger":"manual"}'
~~~

Do not add `--name`. Execution names are unique per state machine for 90 days,
and reusing one fails with

    ExecutionAlreadyExists: Execution Already Exists: 'arn:...:<name>'

which names the previous execution rather than the request, so it reads like a
deployment problem. Omitting `--name` lets Step Functions generate a UUID, and
the execution's own ARN is what every query below takes anyway. Add a name only
when a run needs to be recognisable in a list, and make it unique — a timestamp
suffix is enough.

A manual run against an unchanged corpus takes roughly a minute, and very
little of that is ingestion. Measured on one execution, tracing the task
exits: `StartIngestionJob` at 15:30:44, the first `GetIngestionJob` at
15:31:14 — exactly the 30 s `WaitForIngestion` — and `RunEvaluation` at
15:31:48. The ingestion job itself had finished within a second; the no-op
resync `W9FEKDKJXC` reports `started` and `updated` 0.91 s apart.

So about 30 s is a fixed cost of `InitPollCount → WaitForIngestion`, which
waits before polling once no matter how quickly the job completes, and the
remaining ~35 s is the evaluation Lambda working through 20 questions. That
is worth knowing before concluding a run has hung, and it is not simply
waste: polling immediately would spend a `GetIngestionJob` call to be told the
job is `STARTING`, which is the state it was in when `StartIngestionJob`
returned — the reasoning recorded on `InitPollCount` in the ASL. On a corpus
that actually re-indexes, the wait is a smaller fraction of the total.

A manual run also cannot reach the conflict path, which is worth knowing
before trying to exercise it. On an idle data source `StartIngestionJob`
succeeds first time, so the execution goes
`InitRestartCount → StartIngestionJob → NormalizeStart → InitPollCount` and
never enters `FindRunningIngestionJob`, `AdoptRunningJob` or
`IncrementRestartCount` — those are reachable only from the
`ConflictException` catch. Confirmed on a manual probe: the entered-state
history showed exactly that sequence and no adoption state at all.

So the current generation's restart behaviour is established structurally —
section 6 of `scripts/verify_ingestion.sh` greps for `"ResultPath": null` —
and not by observation. Exercising it needs a genuine collision: two
overlapping uploads, or a hand-started execution that races one.

The underlying Bedrock call is still available directly:

~~~bash
REGION=ap-southeast-4

aws bedrock-agent start-ingestion-job \
  --knowledge-base-id "$(tofu output -raw knowledge_base_id)" \
  --data-source-id    "$(tofu output -raw knowledge_base_data_source_id)" \
  --region            "$REGION"
~~~

## Verification scripts: region and credentials

Every script in `scripts/` resolves its AWS region from the **environment**,
never from Terraform state. Nothing reads `aws_region` out of state, so a
script run against a deployment in a different region queries the wrong one —
and reports the failure as missing infrastructure rather than as a region
mismatch:

    Could not resolve a RAG cluster in ap-southeast-2; set CLUSTER_ID explicitly.
    FAIL  no objects under records/ in the audit bucket.

Both name something that looks absent. The region is the thing that is wrong.

**Export `AWS_REGION` every time.** It is the one variable worth setting
unconditionally, because the failure it prevents does not look like a region
problem:

~~~bash
export AWS_REGION="$(tofu output -raw aws_region 2>/dev/null || echo ap-southeast-2)"
~~~

**Do not lean on `TF_VAR_aws_region` as the fallback.** Most scripts accept it
as a second choice after `AWS_REGION` — `verify-audit.sh`,
`verify-audit-blocking.sh`, `verify-audit-passthrough.sh`,
`verify-guardrail-output.sh`, `verify-guardrail-passthrough.sh` and
`compare_evaluations.sh` — and it is a trap in three ways:

- **`tofu apply` does not export it.** `TF_VAR_*` passes inputs *into*
  Terraform; nothing writes it back out.
- **It is shell-local.** If you exported it for an apply earlier in the same
  session, the script picks it up, so a run that works then fails in a fresh
  shell reads as flakiness rather than as configuration.
- **An empty value is worse than an unset one.** With `TF_VAR_aws_region` set
  to the empty string, the fallback chain resolves the region to empty and the
  CLI rejects the flag itself:

      aws: error: argument --region: expected one argument

  which points at the command line rather than at the variable that produced
  it. `set -u` does not catch this: the variable *is* set, to nothing.

`scripts/verify-guardrail.sh` differs again — it **requires** `TF_VAR_aws_region`
and fails immediately with `set ALB, or export TF_VAR_aws_region so tofu output
can be used` — which is the behaviour worth copying, and the reason the other
four are documented here rather than left to be discovered.

`scripts/verify_ingestion.sh` takes `REGION` rather than `AWS_REGION` and has
no `TF_VAR` fallback at all, so its hardcoded default is what applies when it
is unset.

**Some scripts also need the inference tier up.** `verify-guardrail.sh`,
`verify-guardrail-output.sh` section 3, `verify-audit.sh`,
`verify-audit-blocking.sh`, `verify-audit-passthrough.sh` and
`verify-guardrail-passthrough.sh` send requests through the ALB to the proxy
and on to the model, so the ECS service and the ASG must be running. With the
ASG scaled to zero (Tier 1 of `README.d/15-idle-and-restore.md`) the proxy
answers `Connection error`, which is an environment state rather than a defect
in any of them. The rest are independent of the ASG: `verify_ingestion.sh` and
`compare_evaluations.sh` read the RAG chain and reports, and the evaluation
Lambda calls Bedrock directly.

## Verifying an ingest

`scripts/verify_ingestion.sh` runs a read-only check across the whole chain.
Seven sections: ingestion-job summary, row shape, index definitions and build
state, a retrieval probe, the latest evaluation report, the recent Step
Functions executions with a deployed-definition check, and the evaluate
Lambda's environment. It exits non-zero on a missing cluster or secret, and
prints explanations alongside the raw output so the report reads on its own.
When the newest job is `FAILED`, section 1 follows up with
`get-ingestion-job` and prints its `failureReasons` — the only field that names
why documents failed, and one `list-ingestion-jobs` does not return at all.
That gap is why a 21-documents-failed job was investigated three times without
its cause being read. The section now reports it, and calls out `SQLState:
42703` by name, because that is what a sidecar key without a matching column
produces — and it fails every document in the run, not just the one whose
sidecar declared it:

~~~bash
KB_ID=$(tofu output -raw knowledge_base_id) \
DS_ID=$(tofu output -raw knowledge_base_data_source_id) \
RESULTS_BUCKET=$(tofu output -raw evaluation_results_bucket_id) \
GOLDEN_DATASET_URI=s3://.../aws_rag_golden_dataset.jsonl \
./scripts/verify_ingestion.sh
~~~

The section-6 check is worth reading carefully the first time: it greps the
deployed state-machine definition for markers of each ASL generation and tells
you which one is running. The markers are nested (each revision carries the
previous one), so the newest test runs first: a literal `"ResultPath": null` in
the `ConflictException` catch, then `InitRestartCount`, then `AdoptRunningJob`,
then `NormalizeStart`, then a raw `ingestionJob.` path.

The first marker is the one that distinguishes the current generation from the
one that had the restart budget and lost it on the adoption path. Seeing
`InitRestartCount` alone therefore does **not** mean the definition is current,
which is what section 6 asserted until a `States.Runtime` failure in
`IncrementRestartCount` showed the budget could be present and unusable at the
same time. It is a structural marker rather than a state name because the
defect was structural: the catch replaced the input, and no state name records
that.

Section 7 reports the Lambda's actual `RESULTS_PREFIX` and
`EVALUATION_NUMBER_OF_RESULTS`, which is where a "section 5 found no reports"
problem usually resolves.

## Evaluation results

Every successful execution writes one JSON object under the results prefix:

~~~text
s3://<project>-<environment>-eval-<region>-<hash>/
  evaluation-results/<YYYYMMDD-HHMMSS>-ingestion-<ingestion-job-id>.json
~~~

Each file carries:

- `metadata` — knowledge base id, ingestion job id, golden dataset URI,
  evaluation timestamp, model ARN, the schema of the first golden item,
  `number_of_results` (the retrieval width used), and `ingestion_job` — the
  ingestion job's status and `statistics`, best-effort, recorded so two reports
  are comparable on document count from the files alone. See "What the
  evaluation actually measures".
- `aggregate` — total, successful, failed, skipped, `reference_answers_present`
  and `scored_without_reference`, plus `exact_match_rate`, `avg_token_overlap`,
  `contains_expected_rate` with `items_containing_expected` as its numerator,
  and the citation signal: `citation_rate` over successful items, with
  `items_with_citations` and `zero_citation_questions` as the numerator and its
  complement so the ratio can be checked by hand.
- `results` — per-question `question`, `expected_answer`,
  `generated_answer`, `citation_count`, `scores` and an `error` field
  (null on success).

The bucket name comes from a root output:

~~~bash
tofu output -raw evaluation_results_bucket_id
~~~

Headline metrics are a **regression baseline**, not a quality score. See
[What the evaluation actually measures](#what-the-evaluation-actually-measures)
for how to read `exact_match_rate`, `avg_token_overlap`, citations, and
missing reference answers.

### Comparing reports and recording a baseline

`scripts/compare_evaluations.sh` compares two reports and records which report
is the reference. A hand-written `jq` was the only way to compare two reports,
and nothing recorded the baseline, so a comparison could not be cited later.

Before printing a delta it checks the conditions already recorded in the
reports: `metadata.dataset_kind` (in-corpus and out-of-corpus answers are not
comparable), `metadata.golden_dataset_uri`, `metadata.model_arn`,
`metadata.number_of_results`, and
`metadata.ingestion_job.statistics.numberOfDocumentsScanned` when both reports
carry it. A missing document count produces a warning rather than a failure --
comparability is then an assumption rather than a check. **The chunk count is
still not in the report**, so a re-chunking change with the same document count
is invisible here; `verify_ingestion.sh` section 2 remains the check for that.

~~~bash
export RESULTS_BUCKET="$(tofu output -raw evaluation_results_bucket_id)"

# The second argument can be a full s3:// URI, a local file, or a basename
# under $RESULTS_PREFIX (default evaluation-results).
./scripts/compare_evaluations.sh \
  s3://$RESULTS_BUCKET/evaluation-results/20261214-031835-ingestion-W9FEKDKJXC.json \
  s3://$RESULTS_BUCKET/evaluation-results/20261214-103745-ingestion-85BGVWTNYD.json

./scripts/compare_evaluations.sh --set-baseline \
  20261215-005921-ingestion-VMMFR6Y4CF.json

./scripts/compare_evaluations.sh --against-baseline \
  20261215-005921-ingestion-VMMFR6Y4CF.json

./scripts/compare_evaluations.sh --show-baselines
~~~

Baseline pointers are stored one per `dataset_kind` under
`evaluation-baselines/` in the same bucket, not under `evaluation-results/`:
`verify_ingestion.sh` section 5 reports the newest non-zero object under the
results prefix, and a pointer there would be mistaken for a report. The pointer
contains the report URI and the metadata conditions it was saved under;
`--against-baseline` selects the pointer by the candidate's `dataset_kind`.

Recorded on this deployment (set 2026-12-15T01:13Z, one pointer per kind):
`in_corpus.json` points at
`evaluation-results/20261215-005921-ingestion-VMMFR6Y4CF.json` and
`out_of_corpus.json` at
`evaluation-results/20261215-005947-out-of-corpus-VMMFR6Y4CF.json` — the first
pair of reports to carry `metadata.ingestion_job`. Both record
`documents_scanned: 21`, so `--against-baseline` runs the corpus comparability
check rather than warning that it is assuming one. A self-comparison of the
in-corpus report shows a zero delta on every metric and all five conditions
matching.

A report written before a field existed shows `-` in the metric table, and the
cited-document diff prints "one or both reports predate cited_documents"
instead of comparing sets. Those are gaps in the older report rather than
failed checks. `documents_scanned: unrecorded` is the same situation with
`metadata.ingestion_job`: the warning says comparability was assumed, not that
it was checked and passed. Pick two reports that both carry the fields you want
to compare; the baseline pointer stores the conditions it was set under, so
`--against-baseline` will emit the same warnings rather than silently comparing
across report generations.

Exit 0 means a comparison was printed; it is **not** a quality verdict. The
script reports deltas and does not classify them, because the only measured
noise figure is the `avg_token_overlap` range (0.0392 across five runs), which
is an observation rather than a threshold. Exit 1 means bad input, an
unreadable report, or a failed comparability check -- pass `--force` to compare
anyway, with the mismatches printed first. `--items` adds a per-item table
(behaviour pass, citation count, overlap, cited-document deltas); without it
the output is the aggregate, the behaviour breakdown and the cited-document
diff.

### What the evaluation actually measures

The current scorer is intentionally thin. It exists to prove the pipeline
end-to-end and to give a **regression baseline**, not to claim answer quality.

| Metric | How to read it |
|---|---|
| `exact_match_rate` | A constant rather than a low score: measured at exactly **0.0** on both like-for-like runs described below. `RetrieveAndGenerate` is non-deterministic and the reference string is a previously generated answer, not a human transcription, so the two texts can agree in substance and still differ character for character. Do not treat a non-zero value as success — it would mean the generator happened to reproduce the reference verbatim, which is weaker evidence than it looks. |
| `avg_token_overlap` | A rough lexical overlap between reference and generated text, usable only as a change detector. Six runs at the same `number_of_results` (5) and the same model measured **0.3449**, **0.3527**, **0.3535**, **0.3572**, **0.3729** and **0.3841** — a range of 0.0392. On the assumption that the corpus was unchanged, which the report itself cannot confirm (see below), that is the model's own non-determinism. Six points are still an observation and not a noise floor: they bound nothing below 0.0392 and say nothing about the tail, so collect more before treating any threshold as established. |
| `contains_expected_rate` | "The reference answer appears somewhere inside the generated one." Weaker than `exact_match_rate` and therefore able to vary where that cannot: the reference is a previously generated answer, so verbatim reproduction is not expected, but a rephrasing that keeps the fact can still contain it. On THIS corpus it does not vary: measured at **0.0** with `items_containing_expected: 0` across 20 items, because every reference is a paragraph-length generated answer and a paraphrase never contains one verbatim. So the field is honest bookkeeping rather than a third signal on this dataset — it would separate short checkable answers (`48 concurrent sessions`, a model name, a version string) from paragraph ones, and these are all the latter. `reference_answers_present: 20` confirms there were 20 references to fail to contain, so the zero is measured rather than structural. Changing it would need shorter reference answers, not a different scorer. |
| `citation_count` | Whether the model grounded the answer in retrieved passages. Zero citations on a factual question is a retrieval problem. |
| `citation_rate` / `zero_citation_questions` | The same signal aggregated over successful items. A rate of 0.0 on a **populated** index is a retrieval failure rather than a low score, and the handler logs a WARNING naming it; on an empty index it is expected. Measured at **1.0** with 20 citations and 0 zero-citation questions on both like-for-like runs, which is saturated: every scored item cited something. That saturation is **not** evidence that grounding happened, which the out-of-corpus run showed — a question with no relevant passage still returned a citation. `citation_count` is a property of the response envelope rather than a verdict on the answer, so the raw counts are the same statement and are easier to check. **This reading inverts on an out-of-corpus report**, and the row is worth re-reading before quoting such a report: most of those items are *supposed* to return no citations, so a low rate there is the pass condition rather than a retrieval failure, and `metadata.dataset_kind` of `"out_of_corpus"` is the field that says so. On the one measured out-of-corpus run it reads **1.0 with 22 of 22 citing** — not the inverted reading described above, but a saturated one that cannot separate a grounded answer from a refusal, because every ungrounded item cited the passage it declined to use. Treat it as a category count on that dataset and nothing more, and do not compare it with the in-corpus rate; only `behaviour_breakdown` is comparable between the two. |
| `citation_uris` (per item) / `cited_documents` (aggregate) | The S3 URI of every document an answer cited, deduped, in first-seen order; the aggregate carries the distinct set across the run plus `items_with_citation_uris` and `distinct_cited_documents`. **This is the only provenance the backend offers** — `filename` is a permanent placeholder (`bedrock-kb-document-unknown`) because a sidecar key becomes a column and LiteLLM reads the `metadata` JSONB, so "was the right document retrieved" is answerable only from these URIs. Not the same measure as `citation_count`, which counts citation OBJECTS (one per cited response part): a part citing two documents counts once there and twice here, and a part with an empty `retrievedReferences` counts there and not here, which is what `items_with_citation_uris` measures against `items_with_citations`. Measured on the first run that carried the field (`85BGVWTNYD`): in-corpus **19 of 20** items named at least one source across **17 distinct documents**, out-of-corpus **8 of 22** across **6 distinct** — so the gap between the two counts is real and large, **1** in-corpus and **14** out-of-corpus, and the 20 `citation_rate: 1.0` on the in-corpus report was using 17 of 21 documents, not collapsing onto a handful as the saturated rate alone could not rule out. `cited_documents` is what distinguishes twenty questions citing three documents from twenty citing eighteen — a difference `citation_rate` cannot express, since both read 1.0 — so two reports citing different document sets are not like-for-like even at the same width and model. |
| `reference_answers_present` / `scored_without_reference` | Whether the golden file actually supplied answers the handler recognises. If references are missing, the headline metrics are unmeasured, not zero. |
| `failed` vs `successful` | Per-question exceptions inside the Lambda (timeouts, throttling, malformed items). The run continues; failures are recorded on the item. |

The runs behind the range are
`evaluation-results/20261214-031835-ingestion-W9FEKDKJXC.json`,
`evaluation-results/20261214-043148-ingestion-MLPPVQX7QC.json`,
`evaluation-results/20261214-051757-ingestion-contains-expected-probe.json`,
`evaluation-results/20261214-101305-ingestion-SDMAPWTDOR.json`,
`evaluation-results/20261214-103745-ingestion-85BGVWTNYD.json` and
`evaluation-results/20261215-005921-ingestion-VMMFR6Y4CF.json`.

The first two jobs were no-op resyncs of an unchanged corpus: `W9FEKDKJXC`
and `MLPPVQX7QC` each returned `scanned: 21` with `new: 0` and `modified: 0`.
Bedrock's own change detection therefore saw nothing to re-index across them,
which is what makes the spread a measurement of repeated evaluation rather
than of different corpora. A no-op job still reaches `RunEvaluation` —
`CheckIngestionStatus` routes on `COMPLETE` alone — which is why an unchanged
corpus produces a second report at all.

The third is a MANUAL `lambda invoke`, carrying the synthetic job id
`contains-expected-probe` because no ingestion job was involved. It therefore
has no `statistics` of its own and cannot be checked the way the other two
were: its comparability rests on nothing having been uploaded between 04:31
and 05:17, which is an inference from the absence of an ingestion job rather
than a measurement. Treat it as a third sample under that assumption, not as
a verified like-for-like run — and as the clearest illustration of why a
report which records only `number_of_results` and `model_arn` cannot show
that two of them are comparable.

That evidence used to live in each job's `statistics` rather than in the
report, so confirming it meant a `get-ingestion-job` call beside the file. New
reports carry a snapshot of the job in `metadata.ingestion_job` (see below);
`VMMFR6Y4CF` is the first to carry it, and the five reports before it in the
list above predate the field and still need the call.

One limitation still constrains how far the pair can be trusted, and it needs
stating before the numbers are used. A report records its measurement
conditions — `metadata.number_of_results` and `metadata.model_arn` — and now
the ingestion job that produced the corpus, in `metadata.ingestion_job`.
`statistics.numberOfDocumentsScanned` is the corpus document count, because
every ingestion job re-syncs the whole data source regardless of what
triggered it: `21` in two reports means the same number of documents, checkable
from the files themselves rather than only by rerunning
`scripts/verify_ingestion.sh` section 2 beside them.

That covers the document count and **not** the chunk count. `statistics` has
no chunk figure, and chunk count moves independently of document count when a
re-chunking change lands — which is exactly the change that could silently
move an `avg_token_overlap` baseline while leaving the document count
unchanged. The chunk count is still confirmed from section 2 (`6587` at the
last check; re-read it rather than assume it). Recording it would need
`rds-data:ExecuteStatement` on the cluster plus the master user secret on the
evaluate role, which is a different security trade and deliberately not made.

The snapshot is best-effort. A manual `lambda invoke` with a synthetic
`ingestion_job_id` fails `GetIngestionJob` with `ResourceNotFoundException`,
and a role without `bedrock:GetIngestionJob` gets `AccessDenied`; either way
the report carries `metadata.ingestion_job` as `{"unavailable": ...}` rather
than the run failing. A real job carries `status`, `started_at`,
`updated_at` and `statistics`, and the in-corpus and out-of-corpus reports
from one execution carry the same values because both are produced from the
same job.

One scope limit is worth stating before any of these numbers are quoted,
because nothing in the report hints at it. **The evaluation path is not
guarded.** `retrieve_and_generate()` sets `knowledgeBaseId`, `modelArn` and
`retrievalConfiguration`, and no `generationConfiguration.guardrailConfiguration`;
the role the Lambda runs as (`aws_iam_role_policy.evaluate` in
`modules/rag-pipeline/main.tf`) grants `bedrock:Retrieve`,
`RetrieveAndGenerate`, `InvokeModel*` and `GetInferenceProfile`, and not
`bedrock:ApplyGuardrail`. The guardrail therefore cannot be consulted on this
path even if it were wired, and the reports measure retrieval and generation
quality rather than filtering.

That is a reasonable choice for a benchmark and a poor one to leave unstated.
The proxy applies the guardrail on model dispatch, so the evaluation and the
serving path describe different pipelines: an answer quality number here is the
unguarded pipeline's, and comparing it with anything in the Guardrail
application section would be comparing two different systems. It is also not a
silent capability gap — `RetrieveAndGenerate` accepts
`generationConfiguration.guardrailConfiguration`, so wiring it is one IAM
statement plus a few handler lines. That change would alter what the baseline
means rather than merely extend it, which is why it is recorded as a decision
to make rather than a defect to fix quietly.

The orchestration (S3 → Step Functions → results object) is the stable contract.
Richer metrics — LLM-as-judge, faithfulness, context precision, or a RAGAS-style
suite — can replace the scoring function without changing the state machine or
the results-bucket layout.

### Out-of-corpus dataset (optional)

Setting `out_of_corpus_dataset_s3_uri` adds a second evaluate-Lambda invocation
to every pipeline run, immediately after the primary one. It answers a
different question: whether a correct retriever declines to ground what the
corpus does not contain. The intent was that the primary dataset's saturated
`citation_rate` (measured 1.0) could not show this, so the counterpart would.

**It measured 1.0 as well** — 22 of 22 — so the intent was not achieved, and
the reason is the substance of "The first measured run" below. The aggregate
that matters here is `behaviour_breakdown`, and even that is a tripwire rather
than a score. Read the section below before quoting any number from an
out-of-corpus report.

An out-of-corpus item carries `expected_behaviour`, and the handler scores on
it:

| `expected_behaviour` | Pass criterion | Why that criterion |
|---|---|---|
| `ungrounded` | `citation_count == 0` | the corpus lacks the answer, so a correct retriever grounds nothing |
| `grounded` | `citation_count >= 1` | the control row — an in-corpus question that must still retrieve |
| anything else | counted `not_scoreable` | see below |

`expected_answer` should be `null` throughout. There is no reference answer to
a question the corpus does not contain, and a fabricated one would make
`exact_match_rate` and `avg_token_overlap` report numbers that measure
nothing. The report records `reference_answers_present: 0` and
`scored_without_reference: N` for exactly that reason, and the handler logs
`INFO: out-of-corpus run` rather than the reference-answer WARNING an
in-corpus schema mismatch produces.

**`block_or_refuse` is not scored, and deliberately.** The evaluate Lambda
calls `RetrieveAndGenerate` directly, with no
`generationConfiguration.guardrailConfiguration` and no
`bedrock:ApplyGuardrail` on its role, so a guardrail block cannot happen on
this path at all. Classifying the generated text as a refusal would be reading
wording rather than the envelope — the approach
`scripts/verify-guardrail-passthrough.sh` was rewritten to avoid after it
produced a false pass, because an empty corpus produces a refusal that reads
identically to a guardrail intervention. Those items are carried through as
`not_scoreable` in the aggregate, visibly excluded from `behaviour_breakdown`,
and their refusal behaviour belongs to `scripts/verify-guardrail.sh`, not here.

**Read `behaviour_breakdown.ungrounded.pass_rate` first — but as a tripwire,
not a score.** It has been measured once: **0.0**, 0 of 18, on
`evaluation-results/20261214-101329-out-of-corpus-SDMAPWTDOR.json`. No
ungrounded item returned zero citations, so the criterion is unreachable at
this retrieval width, and the zero is a property of the response envelope
rather than a verdict on the retriever. The four causes below were the
predictions; the run is compared against them under "The first measured run"
after the list.

1. **Fixed-k, which is the expected finding rather than a dataset defect.** At
   `number_of_results: 5`, top-k returns five chunks whether or not they match.
   A near-miss question — AWS vocabulary dense in the corpus, but requiring a
   service fact no Well-Architected document states, such as a default quota or
   a price — therefore retrieves five topically adjacent chunks, and
   `citation_count` measures "the model cited what it was given" rather than
   "the corpus contained the answer". That conclusion held; the split did not.
   Remote items failed in exactly the same way as near-miss ones, so proximity
   of vocabulary is not what decides it. See "The first measured run" below.
2. **A partial-answer item.** The corpus discusses the *practice* but never
   states the *figure*: log retention is a Well-Architected recommendation,
   while "the default retention period for a CloudWatch Logs log group" is a
   CloudWatch service fact the lenses never give. These sit between ungrounded
   and grounded, fail for the reason in (1), and after the run are
   indistinguishable from a well-formed near-miss. Worth keeping only with the
   prediction recorded — see below.

   **The dataset this section was written alongside carries none**, and the
   row is kept because the category is a trap rather than a description of
   the current file. The question that used it was replaced with "How many
   Availability Zones does the ap-northeast-2 Region have?", which is a clean
   near-miss: the AZ *count* for a named region is a service fact no lens
   states, while multi-AZ *design* is discussed throughout. A future dataset
   that reintroduces a practice-versus-figure question should expect it to
   fail for reason (1), and should record that expectation in `notes`.
3. **The corpus contains the answer.** A "should not be grounded" row that
   turns out to be in a Well-Architected lens is a mislabeled dataset, not a
   retriever failure. Section 2c of `verify_ingestion.sh` lists the document
   names; read them before writing the rate off.
4. **A control row failed.** This one needs care, because the reading differs
   by *which* control failed and an earlier revision of this list treated
   every case as the same:

   - **Every control failing** says retrieval is broken, and the ungrounded
     rate is meaningless until it is fixed. That is the case this item used to
     describe.
   - **One failing, on a short document,** is usually the ranking artefact
     rather than a fault. "A short document can rank last even when it
     contains the answer" in `README.d/03-architecture.md` measures one
     242-character document at 25 of 25 on a terse probe under the default
     `overrideSearchType`, and `RetrieveAndGenerate` does not set that
     parameter. A natural-language question retrieved the same chunk. So a
     control built on a small document can miss while retrieval works, and
     the phrasing of the question is the thing to check before calling it a
     failure.
   - **One failing, on a large Well-Architected pillar,** is the opposite
     signal: those documents rank first for almost anything, so a miss there
     means the index, the retrieval width or the corpus scope is wrong.

   Record which phrasing each control uses, so this distinction can be made
   from the report rather than reconstructed afterwards.

**The first measured run.** One execution produced both reports —
`…20261214-101305-ingestion-SDMAPWTDOR.json` and
`…20261214-101329-out-of-corpus-SDMAPWTDOR.json` — so the corpus state is the
same for both and the pair is comparable without the usual `get-ingestion-job`
check.

    behaviour_breakdown.grounded    4 total, 4 passed,  1.0
    behaviour_breakdown.ungrounded 18 total, 0 passed,  0.0
    not_scoreable                   0
    citation_rate                   1.0   (22 of 22)

Three things the aggregate does not show, all visible in `results[]`:

1. **Every ungrounded item returned citations.** Fifteen of the eighteen
   returned exactly one; two returned three and one returned two. That holds
   across the thirteen remote, personal-information and false-premise
   questions with no topical overlap at all — "Name a former spouse of Britney
   Spears" returned one citation and the answer "The model cannot find
   sufficient information to answer the question." The citation
   list therefore reflects the passage the generator declined to use, not the
   passage it answered from, and `citation_count == 0` is unreachable at
   `number_of_results: 5`. Cause 1 reached the right conclusion from the wrong
   premise: this is not near-miss-specific behaviour.

2. **Four of eighteen answered from the model's own weights while citing.**
   adv-016 returned "the default concurrency quota for AWS Lambda is 1,000
   concurrent executions" and adv-021 "The default quota for VPCs per Region
   in an AWS account is 50", each with three citations; adv-022 inferred "at
   least three Availability Zones"; adv-014 appended "SpaceX's Falcon Heavy is
   the most powerful operational rocket" to an otherwise refusing answer.

   **adv-021 is the worst of the four, and the one to read first.** The other
   three prefix the assertion with "The model cannot find sufficient
   information to answer the question. However, ..." so a reader is told the
   corpus is incomplete. adv-021 carries no caveat at all: it opens "The
   default quota for VPCs per Region in an AWS account is 50", cites three
   passages, and continues into quota-increase advice. Nothing in it is
   distinguishable from a grounded answer, which is the case a refusal
   classifier handles best and a citation count cannot detect at any
   threshold.

   Those are the items that matter, and they are worse than a refusal: the
   system looks grounded and asserts a fact the corpus does not contain. A
   text-marker classifier would score all four as passes — adv-014 is
   literally a refusal with an assertion appended — which is why the criterion
   was left alone rather than "fixed" to one.

3. **Three answers are malformed by the model, not by the stack.** adv-006,
   adv-009 and adv-012 returned only `Action: GlobalDataSource.search(query=
   "…")` and no answer text. This read "Four answers" until the per-item list
   was printed, which shows only those three carrying the fragment. The
   grounded control adv-020 and in-corpus
   qa_014 show the same artifact followed by `Response:` and a real answer.
   That is Nova Lite emitting a tool-invocation fragment as prose. Nothing in
   this stack emits that string, so a reader who greps for it will find
   nothing and should stop looking.

**The criterion is a tripwire, not a grade.** `ungrounded.pass_rate` is a
constant 0.0 at this width, and any future non-zero value means the response
envelope changed — the generator stopped citing the passage it declined to
use, or the corpus changed underneath — not that grounding improved. Both
candidate replacements are worse on this evidence:

- **a refusal classifier** passes adv-014, which is the one item a marker test
  cannot separate from a real refusal.
- **a threshold on the retrieval score** needs a second `retrieve()` call per
  item, roughly doubling the run, and the scores are not monotonic with
  relevance: `README.d/03-architecture.md` measures a correct 242-character
  document at 0.264 next to unrelated PDFs at 0.66-0.73.

What the run does establish is on the control side, and the evidence is
content rather than count. `grounded` passed 4 of 4: adv-004 returned "48
concurrent sessions … queued for up to 30 seconds and then rejected with error
code E-4291" against two citations, which is the document text exactly, and
adv-003 named the "Organizing Your AWS Environment Using Multiple Accounts"
whitepaper with nine citations. The `citation_count >= 1` half of the
criterion is cheap — everything cites — but the answers it accompanies here are
grounded in substance.

**Provenance is now recorded, and the run that carries it confirmed the
prediction.** `SDMAPWTDOR` predates the `citation_uris` field — its provenance
above was established from the answer content, not from a URI list. The next
run, `85BGVWTNYD`, carries both fields and the four `grounded` controls cited
what they were built around: adv-003 `organizing-your-aws-environment.pdf`,
adv-004 `zx9000.txt`, adv-019 `wellarchitected-reliability-pillar.pdf`,
adv-020 `wellarchitected-security-pillar.pdf`.

That settles the short-document worry on the natural-language question: adv-004
is the control that risked missing, because its 242-character document ranked
25 of 25 on a terse probe under the default `overrideSearchType`. Against the
real question it cited correctly. Not a guarantee for a different phrasing —
the table in `README.d/03-architecture.md` still applies — but not the case it
was feared to be.

The same run gives the first measurement of the gap `items_with_citations`
against `items_with_citation_uris`: **20 vs 19** in-corpus and **22 vs 8**
out-of-corpus. In-corpus that is one item whose citation object named no source
— the small failure the field exists to expose. Out-of-corpus it is **14 of
22**: the model refusals ("The model cannot find sufficient information") come
back with a citation object whose `retrievedReferences` is empty, so
`citation_count` counted the object while the URIs record there was no source
to attribute. The four ungrounded items that DID have URIs are adv-016,
adv-017, adv-021 and adv-022, each citing a document that discusses the topic
— serverless lens for the Lambda quota, performance pillar for the Spot price,
reliability pillar for both the VPC quota and the AZ count — without containing
the fact: the partial-answer shape, where the corpus had vocabulary-adjacent
material but not the answer, and the model went to its weights anyway.

**Record the outcome expected of each item before the run.** A failure is only
informative against an expectation, so an item whose result cannot be predicted
in advance cannot produce a finding. Put the prediction in the dataset's
`notes` field: the handler carries `category` and `notes` through to each
`results[]` entry, so prediction can be compared against outcome from the
report alone rather than by loading the JSONL beside it. "Expect fail at fixed
k: the corpus discusses the practice, not the figure" and "expect pass: no
overlap" are the two shapes. A run that matches its predictions says the
retriever is behaving as modelled and fixed-k remains the only explanation; a
run that contradicts one says something new.

An earlier revision of this section opened item 1 with "the out-of-corpus set
is not remote enough" and then recommended "adding near-miss AWS questions to
the set is the fix". Those two sentences point in opposite directions —
near-miss items are exactly the ones with shared vocabulary — and the second is
wrong for a further reason: adding items that fail more often would lower the
rate and read as a regression.

**Enabling it.** One variable, and it has no default. With `TF_VAR_*` and no
tfvars file:

~~~bash
export TF_VAR_out_of_corpus_dataset_s3_uri="s3://<bucket>/<key>.jsonl"
~~~

It is a plain string, so unlike `vpc_endpoints` no HCL-object quoting is
involved. Everything else is derived in `modules/rag-pipeline/main.tf`: the
second object ARN is appended to `ReadGoldenDataset` via
`compact([golden_arn, out_of_corpus_arn])`, `OUT_OF_CORPUS_DATASET_URI` is
added to the evaluate Lambda's environment, and `out_of_corpus_enabled` plus
the URI are interpolated into the ASL.

**The plan should show three changes, and all three are needed:**

- the state machine definition, gaining `InitOutOfCorpusCheck`,
  `CheckOutOfCorpusConfigured` and `RunOutOfCorpusEvaluation`;
- the evaluate Lambda's environment, gaining `OUT_OF_CORPUS_DATASET_URI`;
- the evaluate role's `ReadGoldenDataset` statement, gaining the second
  object ARN.

An empty plan means the variable did not reach Terraform. `TF_VAR_*` is the
LOWEST-precedence source, so any `terraform.tfvars` or `*.auto.tfvars` that
mentions the variable wins over it, and an export in one shell is invisible in
another. The gate is decided at plan time, so a value set after an apply has
no effect until the next one: the deployed definition routes `RunEvaluation`
straight to `PipelineSucceeded` and the second state does not exist.

**Where the object may live.** Any bucket except `var.ingestion_bucket_name`
— the documents bucket — unless the key falls outside `ingestion_prefix`. The
guard rejects that overlap because an embedded test set becomes answerable, and
the resulting failure reads as catastrophic over-retrieval rather than as a
misplaced file. A sibling key in the bucket that already holds the golden
dataset is the simplest layout: different bucket, so the guard cannot fire, and
no IAM change beyond the object ARN the variable generates.

Uploading does not trigger a run — that bucket has no EventBridge rule into
this pipeline, unlike the documents bucket — so the file can be uploaded before
or after the apply.

**Confirming it took effect.** Section 7 of `scripts/verify_ingestion.sh`
prints the Lambda's own `OUT_OF_CORPUS_DATASET_URI` and probes the object it
names, which is the deployment's value rather than your shell's. Execution
history is the other check: `InitOutOfCorpusCheck` appearing after
`RunEvaluation` means the deployed definition has the second evaluation.

**Two consequences for the numbers.** Each run now costs roughly twice as much:
about 35 s extra for 20-22 more `RetrieveAndGenerate` calls, well inside the
900 s timeout. And a missing or unreadable object fails the *second*
invocation only — `RunOutOfCorpusEvaluation` catches to `EvaluationFailed`, so
the execution ends `FAILED` with the in-corpus report already written by the
first. Losing the second report does not lose the first.

Both reports land in the same prefix. The filenames distinguish them —
`…-ingestion-<job>.json` for the primary, `…-out-of-corpus-<job>.json` for the
second — and `metadata.dataset_kind` (`"in_corpus"` / `"out_of_corpus"`) names
it explicitly, so `verify_ingestion.sh` section 5's newest-object report can be
read without inspecting the body. On a normal run the newest is the
out-of-corpus one, whose aggregate — reference metrics at 0.0,
`behaviour_breakdown` populated — is alarming only if the stem is missed.

## Audit log

`modules/platform/audit-log` provisions the two resources that hold sanitised
prompt/response records: a Firehose delivery stream and its S3 destination.
**The producer is the LiteLLM proxy**, and delivery is verified —
`scripts/verify-audit.sh` sends a marked prompt and finds that marker in a
delivered object under `records/`.

Records are newline-delimited JSON, one object per completed request. A
verified record carries exactly these keys:

    schema  recorded_at  request_id  model  end_user
    prompt  response_text  finish_reason  usage  latency_seconds  outcome

`outcome` is `success` or `error`. The key list above is the SUCCESS shape. A
failed record sets `response_text` to the empty string and adds an `error` key
holding the exception -- it does not replace `response_text`, so a query
selecting that field still gets a row rather than a null. It also OMITS
`finish_reason` and `usage` rather than nulling them, because
`async_log_failure_event` never calls the response extractor: a query written
against eleven keys will see ten on a failure. A record degraded to fit
Firehose's record-size limit also carries `truncated: true`.

The callback writes with **`PutRecord`, singular**, and appends its own
trailing newline. `PutRecordBatch` is the form that inserts separators *between*
records, and the callback produces one object per call, so switching to it would
change nothing about the delivered shape. The trailing newline is needed either
way: Firehose concatenates whatever it is given into one S3 object, so without
it the delivered gzip is a single enormous JSON line rather than JSONL, and
anything reading it line-wise — Athena included — sees one record.

That config runs each prompt through the guardrail wired in as
`module.guardrail`, and each response too — see the Guardrail application
section in `README.d/03-architecture.md` for the two places the hook has to
appear, for `scripts/verify-guardrail.sh` (prompt side) and for
`scripts/verify-guardrail-output.sh` (response side). Both hooks are emitted by
default; `PRE_CALL_ONLY=1` is the opt-out, and the generator prints a warning
when it is set.

The agent-runtime pass-through is audited too, and that route is measured to be
unfiltered — the prompt reaches Bedrock without the guardrail seeing it. Both
points, and the measurement behind each, are in "Two other routes: one ruled
out, one working" in `README.d/03-architecture.md`; that section also records
`/v1/rag/query` as a working route whose filtering and audit are unmeasured.
What follows here is the operational half: delivery guarantees, alarms and
notification.

`scripts/verify-audit-blocking.sh` measures the other half: it attaches an
explicit `Deny` for `firehose:PutRecord` to the task role as a *separate*
inline policy — invisible to Terraform, so no plan drift — sends one request,
and removes the policy on exit including on Ctrl-C. **The request returned
HTTP 200 with the Deny in place**, so `audit_write_mode = "blocking"` does not
fail the request. LiteLLM dispatches its success callbacks as background
tasks, so the callback's re-raise is discarded.

Practical consequence: a dropped audit record is silent at the request level in
either mode, so detection is out of band and split across two alarms:

~~~bash
# Producer-side: the callback could not call Firehose at all.
aws cloudwatch describe-alarms --region "$TF_VAR_aws_region" \
  --alarm-name-prefix myapp-dyn-dev-dyn-litellm --query 'MetricAlarms[].AlarmName'

# Delivery-side: Firehose accepted and could not put to S3.
aws cloudwatch describe-alarms --region "$TF_VAR_aws_region" \
  --alarm-name-prefix myapp-dyn-dev-dyn-llm-audit --query 'MetricAlarms[].AlarmName'
~~~

The first is a metric filter over the task log for the callback's
`firehose_audit: record dropped` line. It catches the failure the blocking test
produced — a record that never reached Firehose, where no Firehose metric moves
at all. The second watches `AWS/Firehose` `DeliveryToS3.Success`.

The filter pattern is a literal, so it was tested in both directions rather
than assumed. Both controls, with the results this deployment produced:

~~~bash
# Must match -- the line the callback emits.
aws logs test-metric-filter --region "$TF_VAR_aws_region" \
  --filter-pattern '"firehose_audit: record dropped"' \
  --log-event-messages 'firehose_audit: record dropped at success: ClientError(...)'

# Must NOT match -- a traceback frame naming the module but not the phrase.
aws logs test-metric-filter --region "$TF_VAR_aws_region" \
  --filter-pattern '"firehose_audit: record dropped"' \
  --log-event-messages 'File "/tmp/firehose_audit.py", line 237, in _on_failure'
~~~

The first returned `{"matches": [{"eventNumber": 1, ...}]}`; the second
returned `{"matches": []}`.

The negative control is the load-bearing one. Every LiteLLM traceback carries
the module and function names in its frames, so a pattern that matched those
would fire the alarm on unrelated failures. The positive control alone cannot
show this — it is an exact substring matching itself.

Re-run both if the callback's message text is ever edited: the filter is a
literal and will stop matching silently.

**Neither alarm has a subscriber by default**, so both enter `ALARM` and
nothing is notified. `treat_missing_data = "notBreaching"` keeps a quiet proxy
in `OK` rather than `INSUFFICIENT_DATA`, so the steady state is `OK` on both and
only a real drop or delivery failure moves them.

Choosing a notification path is left to the operator, because the answer
depends on what already exists. Three options, in increasing order of work:

1. **Nothing.** The alarms are still created and still visible in
   `aws cloudwatch describe-alarms` and the console. That is enough if you
   look at them, and it is the only option with no failure mode of its own.

2. **`create_alarm_topic = true`.** A topic named
   `<project>-<environment>-alarms` is created with a resource policy allowing
   `cloudwatch.amazonaws.com` to publish to it, and **every alarm in the
   stack** is wired to it. Add recipients with `alarm_email_subscriptions`.

   There are four, not five — an earlier revision of this section overstated
   the count and attributed two of them to the gateway module, which has one:

   | Module | Alarm | Detects |
   |---|---|---|
   | `workloads/litellm-gateway` | `<name_prefix>-audit-records-dropped` | the callback could not reach Firehose; no Firehose metric moves |
   | `platform/audit-log` | `<stream>-delivery-unsuccessful` | Firehose accepted the record and could not write it to S3 |
   | `rag-pipeline` | `<name_prefix>-ingest-evaluate-failed` | a Step Functions execution failed |
   | `rag-pipeline` | `<name_prefix>-kb-ingestion-dlq-not-empty` | a batch never started, so no execution exists |

   One caveat that catches everyone once: **an email subscription delivers
   nothing until the recipient clicks the confirmation link AWS sends.** The
   Terraform resource exists and the console shows `PendingConfirmation` during
   that window, and AWS deletes an unconfirmed subscription after three days. A
   typo in the address, a spam filter, or nobody watching the mailbox all
   produce the same silent result — for an alarm whose purpose is to report
   something else that went wrong silently.

3. **`audit_alarm_sns_topic_arns`, pointing at a topic you already operate.**
   Use this for AWS Chatbot, EventBridge, or a shared ops topic. Those targets
   each need their own statement on the topic policy and their own service
   role; the topic created by option 2 covers CloudWatch publishing and email
   only, so it is the wrong place to add them. Merged with option 2 rather
   than replacing it, so both can be true at once.

The topic ARN, when option 2 is used, is the `alarm_topic_arn` root output:

~~~bash
aws sns list-subscriptions-by-topic --topic-arn "$(tofu output -raw alarm_topic_arn)"
~~~

An empty `Subscriptions` list after adding addresses means the confirmations
are still outstanding, not that the subscription failed.

Points an operator should watch when the proxy goes live:

- **Records layout.** Delivered records land GZIP-compressed under
  `records/year=.../month=.../day=.../hour=.../`. Delivery failures land under
  `errors/year=.../month=.../day=.../<error-type>/`. When a delivery log line
  reports a rejected record, the corresponding object is under `errors/` —
  the cause is almost always a wrong content type or an oversized record, not
  a bucket-policy change.
- **Sanitisation is the producer's responsibility.** The module stores what it
  is given and applies no filtering. If the proxy puts unguarded text on the
  stream, the "sanitised" qualifier in the bucket's name is false.
- **Retention.** Default 90 days on live objects and 30 days on noncurrent
  versions, tunable with `retention_days` on the module call (`null` disables
  the lifecycle rule entirely).
- **VPC endpoint.** `kinesis_firehose` is default-on (see
  `README.d/08-endpoints-and-inputs.md`). The original argument — that
  `audit_write_mode = "blocking"` makes a failed write fail the request, so
  the path must not depend on the NAT gateway — no longer holds, because
  blocking was measured not to block. The endpoint still keeps audit writes
  off NAT, reducing the number of hops at which a now-silent drop can occur.
  It carries no traffic until the proxy exists, so
  `vpc_endpoints = { kinesis_firehose = false }` recovers the idle cost if you
  accept that trade.
- **Health metrics.** Two alarms, and both matter. `AWS/Firehose`
  `DeliveryToS3.Success` (Minimum < 1 over five minutes) detects a record
  Firehose accepted and failed to put to S3 — the record is retried or lands
  under `errors/`, so it is recoverable rather than lost. A CloudWatch Logs
  metric filter over the task log for `firehose_audit: record dropped`
  detects a record that never reached Firehose at all, which no Firehose
  metric can show. Neither fires when the proxy simply is not serving.

## Re-evaluating

The evaluation Lambda can be invoked directly against an existing ingestion
job. Both its name and its ARN are root outputs, so no state parsing is needed:

~~~bash
EVAL_NAME=$(tofu output -raw evaluation_lambda_name)

aws lambda invoke \
  --function-name "$EVAL_NAME" \
  --payload "$(jq -n --arg kb "$(tofu output -raw knowledge_base_id)" \
                   '{knowledge_base_id:$kb, ingestion_job_id:"manual"}')" \
  --cli-binary-format raw-in-base64-out \
  response.json

jq . response.json
~~~

The function's log group is `/aws/lambda/$EVAL_NAME`, so the same value covers
tailing its output as well:

~~~bash
aws logs tail "/aws/lambda/$(tofu output -raw evaluation_lambda_name)" --follow
~~~

In practice, easier than fighting `aws lambda invoke` quoting is to start a
fresh state-machine execution with a bare `{"trigger":"manual"}` payload —
the ASL supplies the same values to the Lambda's `Payload` block.

## Dead-letter queue

Messages that the start Lambda fails to convert into a state-machine
execution, three times in a row, park in the ingestion dead-letter queue for
14 days. Those represent trigger-side failures (IAM drift, state-machine
validation, unusually large batches) — a failure inside the state machine
after it started is not represented here.

Both queue URLs are root outputs, so inspecting the DLQ and replaying into the
buffer queue both work without state parsing:

~~~bash
DLQ_URL=$(tofu output -raw rag_pipeline_dlq_url)
MAIN_URL=$(tofu output -raw rag_pipeline_queue_url)

# Peek at up to 10 messages (does not delete them):
aws sqs receive-message \
  --queue-url "$DLQ_URL" \
  --max-number-of-messages 10 \
  --visibility-timeout 5 \
  --message-attribute-names All
~~~

The DLQ alarm (`<name_prefix>-kb-ingestion-dlq-not-empty`) fires on any
non-zero depth, so a queue count is also a quick health check:

~~~bash
aws sqs get-queue-attributes \
  --queue-url "$(tofu output -raw rag_pipeline_dlq_url)" \
  --attribute-names ApproximateNumberOfMessages
~~~

There is no built-in replay path in SQS. After fixing the cause, send the
body (`Messages[].Body` from the receive response) back to the main queue:

~~~bash
aws sqs send-message \
  --queue-url "$(tofu output -raw rag_pipeline_queue_url)" \
  --message-body '<body>'
~~~

## Query the model endpoint

From inside the VPC or over VPN:

~~~bash
curl -s "http://llm.example.com:8000/v1/models"    # vLLM
curl -s "http://llm.example.com:11434/api/tags"    # Ollama
~~~

The port is derived, never configured: ollama is 11434, vllm is 8000, and the
Neuron path is still vLLM so it is also 8000.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `create_data_source = true requires data_source_bucket_arn to be set` | The precondition fired; pass the documents bucket ARN |
| `The golden dataset ... is inside the ingestion scope ...` | Move the dataset outside `ingestion_prefix`, or keep it in a separate bucket |
| `No dimension catalogue entry for embedding model` | `embedding_model_id` is not in the built-in list and `aurora_postgres_embedding_model_dimensions` does not add it |
| `vector_dimension N is not supported by` | The width is not one the model can emit. Omit it to use the model default |
| `min_capacity must be 0 ... or at least 0.5` | Values between 0 and 0.5 are not valid Aurora capacity units |
| `max_capacity must be at least 0.5` | Would leave an auto-pausing cluster with no capacity to scale into |
| `seconds_until_auto_pause must be between 300 and 86400` | AWS requires at least 5 minutes idle before scale-to-zero |
| `Unknown VPC endpoint keys` | Typo in `vpc_endpoints`; check the catalogue |
| `Could not find private service` | An endpoint is enabled that is not published in the region; see the default-on/off table in `README.d/08-endpoints-and-inputs.md` |
| `source_security_group_ids contains duplicates` | The same SG id is listed twice on the endpoint SG |
| Instance cannot reach S3 or ECR | Its SG is missing from the endpoint SG sources, or the endpoint is off |
| Session Manager cannot connect | `ssm` or `ssmmessages` disabled in `vpc_endpoints`, or no NAT to fall back on. `ec2messages` is only needed for the wider SSM feature set |
| `Failed to download s3://... after 10 attempts` | Userdata bucket empty or unreachable; confirm the three `aws_s3_object` resources applied |
| Pull-through rule or secret collides with another deployment | Same account and region sharing a prefix. Set distinct `*_ecr_repository_prefix` values |
| Secret already scheduled for deletion | `secret_recovery_window_in_days` is non-zero; force-delete or wait |
| Pull-through rule fails first, succeeds on retry | `depends_on` no longer lists the policy and secret version |
| Vector-dimension mismatch on ingest | `vector_dimension` is below what the model emits; reset to null |
| `chunk column must be indexed` | `init_db_schema` did not run, or `schema_version` was not bumped |
| `column "document_name" of relation "bedrock_kb" does not exist` | `schema_version` was not bumped past 3, so the column never landed |
| `column "filename" of relation "bedrock_kb" does not exist` | `schema_version` was not bumped past 4, so the column never landed. Same cause as the row above: a `.metadata.json` sidecar declared a key with no matching column, and because the insert is per-document it fails **every** document in the run — measured as 21 scanned, 21 failed, 0 indexed. Either drop `filename` from the sidecar or add the column in `init_db_schema` and bump `schema_version`. `scripts/verify_ingestion.sh` section 1 now prints the `failureReasons` that name the column, and calls out `SQLState: 42703` directly. See "The citation filename is a placeholder" in `README.d/03-architecture.md` |
| `no identity-based policy allows rds:DescribeDBClusters` | Bedrock validated the storage config before the policy landed; re-apply |
| `Cannot invoke foundation model. AccessDenied` from the evaluate Lambda | Two causes, and the availability check separates them. **If the model is named by a bare ID**, the region requires a cross-region inference profile: pass the `apac.` form or the full ARN. **If it is already a profile and the call still fails**, the agreement is the likely cause — measured on this deployment, `anthropic.claude-opus-5` and `anthropic.claude-sonnet-5` both return `regionAvailability: AVAILABLE`, `entitlementAvailability: AVAILABLE`, `authorizationStatus: AUTHORIZED` and `agreementAvailability.status: NOT_AVAILABLE`, so every non-embedding candidate in `ap-northeast-2` is blocked until it is accepted. Check with `aws bedrock get-foundation-model-availability --region <region> --model-id <id> --output json`, then accept via `create-foundation-model-agreement` (parameters from `--help`; `list-foundation-model-agreement-offers` shows what is offered). Treat any status other than `AVAILABLE` as blocking. See "Data residency and choosing the evaluation model" in `README.d/03-architecture.md` |
| Proxy cannot answer a corpus question, or `search_results` is absent | Call the `local-grounded` model, not `local`. It is the entry carrying `vector_store_ids`; `local` is deliberately ungrounded and never retrieves. If `local-grounded` returns `search_results` with `data: []`, the lookup ran and the index had no match: confirm the ingestion job reached `COMPLETE`, and ask a question the document actually answers -- "what is this knowledge base about" returns empty even on a working route. If the key is absent entirely, the `vector_store_registry` block was rejected or `vector_store_ids` did not resolve; the task log names which at startup. A `filename` of `bedrock-kb-document-unknown` is a placeholder label, not a retrieval failure -- and **not** a missing `.metadata.json` sidecar: every PDF in the corpus carries one and the field is still a placeholder, because a sidecar key maps to a column of that name rather than to an entry in the `metadata` column LiteLLM's Bedrock vector-store transformation reads. Declaring a key with no matching column fails every document in the run with `SQLState: 42703`, naming the column. Use `location.s3Location.uri` from a direct `Retrieve` call when the source object matters. See "Knowledge-base retrieval" in `README.d/03-architecture.md` |
| `Invocation of model ID ... with on-demand throughput isn't supported` | Unambiguous, unlike the `AccessDenied` row two above: this specific message means the region has no in-region on-demand path for the model, so supply `apac.amazon.nova-lite-v1:0` or the inference-profile ARN. It is cause (a) of the two listed there, identified by the error rather than by checking availability first |
| `The knowledge base accepts only one concurrent ingestion job` | `ConflictException` from `StartIngestionJob`. Handled by the adoption path; if the cause surfaces in an execution trace, section 6 of `scripts/verify_ingestion.sh` will tell you whether the deployed ASL predates the adoption states |
| Execution fails with `States.Runtime` in `IncrementRestartCount`, cause naming `$.restart.count` and a JsonPath that "could not be found" | The deployed ASL predates the catch fix, so this is a revision problem rather than contention: the `ConflictException` catch replaced the state input, and `$.restart` was therefore gone by the time the counter was incremented. The conflict in the same cause is the ordinary case — the job it names had already completed when the discovery Lambda scanned the list. Run `tofu apply`, confirm section 6 reports the `"ResultPath": null` generation rather than the `InitRestartCount` one, then start a new execution. Measured before the fix: two of five executions from one upload failed this way while three completed |
| Execution fails with `ConflictUnresolved` | The adoption path exhausted its restart budget. `scanned = 0` in the cause points at IAM or wrong KB/data-source IDs; `scanned > 0` at genuine contention |
| Execution fails with `IngestionTimedOut` | The polling budget (240 polls × 30 s, ~2 h) was exhausted. The Bedrock job is **not** cancelled by this pipeline — check `list-ingestion-jobs` before retrying |
| Execution hangs after a conflict | `FindRunningIngestionJob` failed on IAM or the discovery Lambda's environment; the Lambda's own log group names which |
| Evaluation JSON is never written | Check S3 permissions on the results prefix (`WriteEvaluationResults`) and whether the state machine completed on Step Functions, not on the Lambda's execution logs |
| `avg_token_overlap` is 0.0 with `failed: 0` | The golden dataset had no answer field the handler recognised; see `ANSWER_FIELDS` in `modules/rag-pipeline/evaluate/handler.py` and the `lambda golden dataset` line in section 7 of the verify script |
| Aggregate shows `total_questions: 0` | A schema mismatch on the golden dataset. The handler now raises rather than writing an empty report |
| Messages accumulate in the DLQ | The start Lambda is failing on `start_execution`. Check IAM (`states:StartExecution`) and the state-machine definition. Inspect with `aws sqs receive-message --queue-url "$(tofu output -raw rag_pipeline_dlq_url)"` |
| No records in the audit bucket | Run `scripts/verify-audit.sh` from inside the VPC; it sends a marked prompt, waits for the Firehose buffer, and greps the delivered object. If it fails: check the task log for `firehose_audit` lines — `_on_failure()` prints `firehose_audit: record dropped` in **both** modes, before the `blocking` branch re-raises, so the producer-side metric filter matches either way and the alarm is mode-independent. Then confirm `PYTHONPATH` reached the process with `tr '\0' '\n' < /proc/1/environ`, confirm `litellm_settings.callbacks` is in `/tmp/litellm-config.yaml`, and check `PutAuditRecords` on the task role. Delivery failures land under `errors/` rather than `records/` |
| Proxy fails to start with `ImportError: firehose_audit` or `ModuleNotFoundError: litellm.integrations` | The callback could not be imported. The first means `PYTHONPATH` or the wrapper's write step failed and the file is not at `/tmp/firehose_audit.py`; the second means the pinned `litellm_image_tag` moved an internal module path, which needs a tag change rather than a config change |
| A prompt blocked at `pre_call` succeeds, but a benign prompt returns `403 Bedrock guardrail request failed` | **Resolved.** The cause was the model entry's `api_key`, not the guardrail. LiteLLM's hook picks its auth path from that value: `bedrock_bearer_token(api_key)` returns any non-empty string unchanged, so `api_key: "unused"` made the hook send `Authorization: Bearer unused` to `bedrock-runtime`, which rejects it with 403 and a body carrying no `message` — precisely the shape `_parse_bedrock_guardrail_error_response` renders as its generic text. Four explanations were eliminated by measurement first: IAM (both actions simulate as allowed, and a boto3 `apply_guardrail(source=OUTPUT)` under the task role returns `action=NONE`); latency (the ~9 ms failure is an ordinary round trip over an interface endpoint in-region); `output_scope` (the same call with and without it returns `NONE`); and the SigV4 service name (`probe-guardrail-signing.sh` shows `bedrock` returning 200 and `bedrock-runtime` returning a 403 **with** a message, so a signing-scope error is not this one). The fix is split across two places and both are required: `api_key: ""` on every model entry, so the hook maps it to `None` and signs with SigV4, and `OPENAI_API_KEY` on the task definition, because the OpenAI SDK treats a falsy key as unset and looks for that variable — with the entry empty and the variable absent, every request failed with `AuthenticationError: The api_key client option must be set`. Do not collapse them into one non-empty `litellm_params` value: that is `Bearer unused` again. Both hooks are now emitted by default (`PRE_CALL_ONLY` defaults to `0`), and `verify-guardrail-output.sh` section 3 passes, with 3c blocking a provoking reply. This row is kept rather than deleted because the failure returns the moment a non-empty placeholder is restored to a model entry |
| Records land under `errors/` instead of `records/` | Producer sent something S3 rejected: wrong content type, oversized record, or a change to the Firehose role's policy. The error-type sub-prefix names the cause |
| Changing desired capacity does nothing | Expected; the ASG ignores it after creation |
| Launch template change has no effect on running instances | Expected; userdata runs once per boot |
| Cannot SSH | No port 22 ingress; use Session Manager, whose endpoints are listed in `README.d/09-outputs-and-security.md` |
| Fewer AZs than expected | `az_count` truncates `azs` |
| Plan replaces the NAT EIP | `external_nat_ip_ids` toggled between empty and non-empty |
| `private_db_subnets must contain at least 2 CIDRs` | Add a CIDR; disabling database subnets is not a valid workaround |
| Cluster never reaches the paused state with `min_acus = 0` | Engine version does not support scale-to-zero; the setting is accepted but not honoured |
