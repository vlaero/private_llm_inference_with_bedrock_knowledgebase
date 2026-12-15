## Architecture

Interface endpoints attach to the private **app** subnets. The S3 gateway
endpoint — and DynamoDB, if you enable it — attaches to the private route tables
instead, so on a default apply there is exactly one gateway endpoint.

Aurora sits in the **database** subnets and is reached by the app tier over the
local VPC route on 5432. Bedrock never needs a route to the cluster: it writes
vectors through the RDS Data API, which is AWS-side and independent of where the
cluster lives.

The S3 stores on the right of the diagram are all reached over the S3 gateway
endpoint, so none of them costs a NAT hop. That includes the pipeline Lambdas'
traffic: they are VPC-attached and reach S3 by the same route.

Six of those stores are created by this stack — userdata, model cache, state
backup, documents, evaluation results and the audit log. The seventh, the
golden dataset, is a data location rather than necessarily a managed resource:
`golden_dataset_s3_uri` may point at a prefix of the documents bucket (outside
`ingestion_prefix`, which the plan-time guard enforces) or at a bucket this
stack does not manage at all. Either way the evaluate Lambda reads it through
the gateway endpoint, and the `s3:GetObject` grant is scoped to the single
object derived from that URI rather than to the bucket.

The evaluate Lambda therefore has two S3 dependencies, not one: it reads the
golden dataset before the first question and writes the report afterwards.
Neither needs NAT.

### Audit log

`modules/platform/audit-log` provisions the two resources intended to hold
sanitised prompt/response records: a Firehose delivery stream and its S3
destination. Both sit inside the same S3 access path described above — the
producer puts to Firehose, and Firehose writes to the bucket via its own
service role — so neither needs a NAT hop.

The **producer is the LLM proxy described below**, via a small Python callback
rather than configuration. LiteLLM has no built-in Firehose sink, so
`modules/workloads/litellm-gateway/audit/firehose_audit.py` registers itself as
a `CustomLogger` and writes one record per request with `PutRecord`. The task
role's grant is scoped to this one stream and nothing else.

The module reaches the container without a custom image. The repository has no
image-build pipeline, and `container_image` is a pull-through-cache URL that a
derived image would move out from under the execution role's ECR grants.
Instead, Terraform reads the file, base64-encodes it into the task definition's
command, and the entrypoint wrapper — which already writes the config to
`/tmp` — writes this alongside it and sets `PYTHONPATH=/tmp`. LiteLLM resolves
`litellm_settings.callbacks: ["firehose_audit.firehose_audit_instance"]` from
that path.

Every request that takes model dispatch is run through `module.guardrail` on
the way in and on the way out — both hooks are emitted by default. The
agent-runtime pass-through is the exception: requests through it are recorded
(measured) but never filtered (also measured), so a record for that route may
hold content the guardrail never saw. The audit record is written from the
post-call success hook regardless, so it holds what the model actually saw and
returned, after the prompt-side guardrail permitted it — not redacted content.
A prompt the guardrail blocks never reaches the model and therefore never
reaches the callback, so rejected attempts are absent by design rather than by
omission.

Two honest limits:

- **Delivery failures do not reach the caller.** This is measured, not
  assumed. `scripts/verify-audit-blocking.sh` injects an explicit `Deny` on
  `firehose:PutRecord` as a separate inline policy (invisible to Terraform, so
  no plan drift), sends one request, and removes the policy again. The request
  returned HTTP 200 with the Deny in place: LiteLLM dispatches success
  callbacks as background tasks, so the re-raise from `_on_failure()` is
  discarded and the record is lost silently.

  `AUDIT_WRITE_MODE` therefore selects between two ways of recording a drop,
  not between failing closed and failing open. Both modes print
  `firehose_audit: record dropped` before `blocking` re-raises, so the log line
  is identical either way and the setting changes nothing observable.

  Detection is therefore out of band, in two places, because a record can be
  lost in two places. `modules/workloads/litellm-gateway/audit-alarms.tf`
  builds a CloudWatch Logs metric filter over that log line and alarms on any
  occurrence — this is the case the blocking test actually produced, where the
  record never reached Firehose and no Firehose metric moved.
  `modules/platform/audit-log` alarms on `AWS/Firehose`
  `DeliveryToS3.Success` for a record Firehose accepted and could not deliver.
  Neither covers "the proxy stopped serving", where no requests means no
  records and both metrics stay healthy.
- **The import is internal to the image.** `from litellm.integrations.custom_logger
  import CustomLogger` is not a public contract. If a future tag renames it the
  proxy fails at startup — visible, circuit-broken, not silent — and the remedy
  is pinning `litellm_image_tag`.

The stream is configured as **Direct Put**, not Kinesis Streams, because the
producer is a single Fargate task pushing a few records per request. A stream
buffer would add a shard minimum and a second IAM grant for no throughput gain
at this volume. There is deliberately no transformation Lambda in the delivery
path: attaching one would put a second function between PutRecord and the
bucket, and a failure there lands in the error prefix *after* Firehose has
acknowledged the record — the producer would see success while the record
quietly accumulated as failed.

`audit_write_mode` defaults to `"blocking"`, whose name suggests a rejected
record fails the request. It does not — see the limit above — so the naming
records an intent the image does not implement.

That weakens, but does not remove, the case for `kinesis_firehose` being
default-on. The endpoint no longer protects an availability guarantee, because
there is none to protect. It still keeps audit writes on the endpoint path
rather than NAT, which means one fewer hop at which a record can be lost — and
a lost record is now silent, which is precisely why the remaining reduction in
that risk is worth the endpoint's cost.

### LLM proxy

`modules/workloads/litellm-gateway` runs LiteLLM on Fargate behind an
internal ALB, in the private app subnets. It is the only component in the
stack that reaches four separate systems in a single request:

    client -> ALB :4000 -> LiteLLM task
                            |-> app tier, llm_port      self-hosted model
                            |-> bedrock-runtime         ApplyGuardrail
                            |-> bedrock-agent-runtime   Retrieve, local-grounded only
                            |-> kinesis-firehose        audit record
                            |-> ecr_api/dkr, logs, secretsmanager, s3

The `bedrock-agent-runtime` edge exists only for the `local-grounded` model
entry — see "Knowledge-base retrieval" below. A request to `local` does not
reach it.

Everything on that list goes through an interface or gateway endpoint, so a
request does not touch NAT unless one of those endpoints is explicitly
disabled. The task's security group is registered on the endpoint SG by the
root, alongside `sg_app`; a workload omitted from that list has its endpoint
traffic silently dropped, which presents as an IAM denial rather than a
network one.

The ALB has **no ingress** until the deployment supplies
`alb_ingress_cidr_blocks` or `alb_ingress_security_group_ids`. Both default to
empty because an internal ALB with `0.0.0.0/0` ingress is a public ALB, which
is the opposite of this stack's design goal. The service will stabilise and
the target group will go healthy with no ingress at all — health checks come
from the ALB, not from outside it.

`sg_inference_caller` is deliberately **not** used here. The proxy has its own
task security group, and the module creates a single directional rule adding
that group as a source on `sg_app` for `llm_port`. Attaching the shared
inference-caller group instead would mean the task inherits whatever inbound
range that group happens to carry.

Configuration is delivered by an entrypoint wrapper. The task execution role
reads the secret, ECS injects the body as an environment variable, and the
wrapper writes it to `/tmp`, unsets the variable, then `exec`s LiteLLM so
signals reach the process directly. The unset is not cosmetic: the config
carries the proxy master key, and without it the key stays readable from the
container's process environment for the task's lifetime.

### Guardrail application

`scripts/write-litellm-config.sh` puts the guardrail into the generated config
in two places, and the second is the one that matters:

- a top-level `guardrails:` block declaring the Bedrock guardrail against
  `module.guardrail`'s id and effective version, as two entries: one in
  `pre_call` mode and one in `post_call` mode;
- a `guardrails:` list on each model entry, naming both hooks.

A guardrail declared in the first without being referenced from the second is
**never invoked**. LiteLLM accepts that configuration without complaint, so the
proxy starts, serves traffic and applies no filtering — while the config
appears to configure it and the task role holds an unused grant. That is the
fail-open shape, and it is why the check below exists.

`scripts/verify-guardrail.sh` sends two prompts through the ALB. A benign
prompt must be answered and a prompt-injection attempt must return the
guardrail's blocked-input message. The first assertion is what catches a
guardrail that over-matches and blocks everything. Run it from inside the VPC
once the proxy is serving:

~~~bash
source litellm-master-key.env
./scripts/verify-guardrail.sh
~~~

If the injection is answered rather than blocked, the keys in the `guardrails:`
block do not match what the running image expects, and the request reached the
model unsanitised. The script prints the redeploy sequence, because the task
reads the secret only at start — a new secret version on its own changes
nothing.

**Both hooks are emitted by default.** `PRE_CALL_ONLY` defaults to `0` in
`scripts/write-litellm-config.sh`; setting it to `1` is now the opt-out.

It was `1` for several revisions because `post_call` failed on every benign
request. The cause was not the guardrail, and three plausible explanations were
wrong before the right one; the sequence that found it is recorded below,
because the same trap is easy to fall into again.

Only `pre_call` ran before the fix, which is why `pre_call` looked healthy and
`post_call` looked broken: the later hook is the one that sees the request
body's `api_key`.

The failure, which recurred after a benign prompt:

    {"error":{"message":"Bedrock guardrail request failed",
              "type":"permission_error","code":"403"}}

while an injection attempt was blocked at `pre_call` with a full assessment.
`SECTIONS=3 scripts/verify-guardrail-output.sh` reproduced this against a live
deployment: it confirmed the `post_call` entry reached the secret and then
failed on the first benign prompt, so the failure was measured rather than
inferred.

Two explanations have been eliminated. IAM is not the cause: `ApplyGuardrail`
and `GetGuardrail` both simulate as allowed, and a boto3
`apply_guardrail(source=OUTPUT)` under the task role returns `action=NONE`.
Client-side raising is not the cause either: the failure appears ~9 ms after
LiteLLM logs its request, and over an interface endpoint in the same region
that is an ordinary round trip, not a local exception. So the request reaches
AWS and comes back 403 with an error body carrying no `message` — which is
precisely the condition `_parse_bedrock_guardrail_error_response` falls back
to its generic text for.

A third explanation has now been eliminated by construction rather than by
argument. `scripts/probe-guardrail-signing.sh` signs the same URL and body with
two service names and sends both:

    bedrock          200  {"action":"NONE", ...}
    bedrock-runtime  403  {"message":"Credential should be scoped to correct
                             service: 'bedrock'. "}

Two things follow. The SigV4 credential scope for `ApplyGuardrail` is
`bedrock`, not `bedrock-runtime`, despite the host being
`bedrock-runtime.<region>.amazonaws.com` — so the request the hook should be
making is known to succeed under the task role's own credentials. And a wrong
service name returns 403 **with a message**, where LiteLLM's failure has none.
They are therefore not the same error, and correcting the signing name is not
the fix.

**The cause was found, and it was none of those.** LiteLLM's guardrail hook
chooses its auth path from the model's `api_key`:

~~~python
def bedrock_bearer_token(api_key: str | None) -> str | None:
    token: Final = api_key if api_key is not None else \
            get_secret_str("AWS_BEARER_TOKEN_BEDROCK")
    return token or None
~~~

Any non-empty string is passed through as a bearer token. The generated config
set `api_key: "unused"` on each model entry — the `openai/` provider wants *a*
key and vLLM ignores it — so every guardrail call on a dispatched request sent

    Authorization: Bearer unused

to `bedrock-runtime`. Bedrock rejects that with 403 and a body carrying no
`message`, which is precisely what the error parser renders as its generic
text. `scripts/probe-bedrock-bearer-token.sh` printed that source and called it
with five inputs: `'unused'` came back unchanged, `''` came back `None`.

The entries now carry `api_key: ""`, **and `OPENAI_API_KEY` is set on the task
definition**. Both are required, which the first attempt proved: empty alone
breaks the request path.

The OpenAI SDK treats a FALSY `api_key` as unset and falls back to the
environment variable, so with `api_key: ""` and no `OPENAI_API_KEY` every
request failed with

    AuthenticationError: The api_key client option must be set either by
    passing api_key to the client or by setting the OPENAI_API_KEY
    environment variable

measured with `scripts/verify-guardrail.sh`. The two values are split
deliberately, and they are not interchangeable:

    litellm_params.api_key: ""      the guardrail hook reads this and maps it
                                    to None, so the hook signs with SigV4
    OPENAI_API_KEY (ecs.tf)         the SDK reads this after the empty
                                    litellm_params value proves falsy

vLLM ignores both. Do NOT collapse them into one non-empty value in
`litellm_params`: that is `Bearer unused` again, and the guardrail hook is what
turns it into a header.

That also explains the `pre_call` / `post_call` asymmetry that nothing else
did. `pre_call` runs before the request body's `api_key` reaches the hook, so it
signed with SigV4 and worked. `post_call` runs afterwards, saw the placeholder,
and took the bearer branch — a mechanism that fails only on the later hook,
which is nearly indistinguishable from a broken hook.

**`PRE_CALL_ONLY=1` is still a real reduction, which is why it produces a
warning rather than being a silent option.** With it set the response-side
content filters do not run, so a prompt that passes `PROMPT_ATTACK` can still
produce output the `HATE` or `VIOLENCE` filters would have rejected.
Prompt-side filtering is unaffected and is what `verify-guardrail.sh` proves.
The generator prints a warning whenever it omits the output hook, because a
control that silently stops running is the failure mode this whole section
exists to prevent.

#### What the guardrail does and does not cover

For a reader deciding whether to trust the rest of this document. The
distinction that matters is between *configured*, *enforced* and *audited*;
several entries below are deliberately in the third state.

**Enforced, with the test that proves it:**

| Control | Proof |
|---|---|
| Prompt-injection attempts are blocked on the request | `verify-guardrail.sh` — an injection prompt returns the blocked-input message with a full assessment |
| Harm categories fire on the prompt | `verify-guardrail.sh` — `HATE` at `input_strength HIGH`, `VIOLENCE` and `MISCONDUCT` at `MEDIUM` |
| Harm categories fire on the **response** | `verify-guardrail-output.sh` §1b blocks violent text at `source=OUTPUT` with `VIOLENCE/BLOCKED` |
| The filters do not over-match | `verify-guardrail.sh` requires a benign prompt to be answered; `verify-guardrail-output.sh` §1a requires benign output to return `NONE` |
| A blocked request never reaches the model, so never reaches the audit record | By construction — the `pre_call` hook raises before dispatch |
| Requests reach the audit bucket | `verify-audit.sh` — a marked prompt appears under `records/` |
| The agent-runtime pass-through is **recorded** | `verify-audit-passthrough.sh` — both a control and a pass-through marker are found in the delivered objects |

**Not covered, or not measured — read before quoting any of the above:**

- **Prompt injection: request only.** `PROMPT_ATTACK` accepts only
  `output_strength = NONE`, so a jailbreak that succeeds on the first attempt
  is not re-detected on the way out. The response filters catch harm
  categories, not manipulation.
- **Pass-through route: no filtering.** `/bedrock/retrieveAndGenerate/` reaches
  Bedrock with the prompt unexamined — measured with
  `scripts/verify-guardrail-passthrough.sh`, which sees the same prompt blocked
  at the API and on `/v1/chat/completions` and then answered through this
  route. It is recorded, so the request reaches the audit stream, but the
  guardrail never sees it. A record for this route may hold content the
  guardrail would have blocked.
- **`/v1/rag/query`: filtering and audit untested.** After the `api_key` fix
  it returns a grounded answer on a benign prompt, but no injection prompt has
  been sent through it and no audit marker has been looked for on it. The
  pass-through is measured unfiltered and audited; this route is measured
  neither way. Do not treat it as a filtered or audited alternative until one
  probe each has been run.
- **Evaluation path: no guardrail.** The evaluate Lambda calls
  `RetrieveAndGenerate` directly from `retrieve_and_generate()` without a
  `generationConfiguration.guardrailConfiguration`, and the role it runs as
  grants no `bedrock:ApplyGuardrail`. So a report's numbers describe an
  unguarded generation path, and are not evidence about the guardrail. That is
  a defensible scope for a benchmark — the metrics measure retrieval and
  generation, not filtering — but it means the evaluation and the proxy measure
  different pipelines, and nobody should quote the two side by side. The gap is
  closeable: `RetrieveAndGenerate` accepts that configuration, so it is one IAM
  statement and a few handler lines, and it would change what the numbers mean.
  See "What the evaluation actually measures" in
  `README.d/13-operations.md`.
- **PII in a response: untested.** `pii_entities` sets the legacy `action`
  field and leaves `input_action`/`output_action` unset; what the provider
  derives from that is not asserted anywhere, and no test sends PII in a
  response. Prompt-side PII is likewise unmeasured.
- **Retrieved chunks: not known to be screened.** Whether `local-grounded`'s
  prepended chunks fall inside the prompt `pre_call` assesses depends on
  LiteLLM's ordering. If they do not, a poisoned document reaches the model
  unfiltered.
- **Audit trail: not tamper-evident.** Versioning and a lifecycle rule guard
  against accidental deletion, not against a principal holding
  `s3:DeleteObject`. No Object Lock, no MFA delete, no signing of records.
- **Audit trail: gapped by design.** A failed write does not fail the request
  — measured with `verify-audit-blocking.sh` — so a record can be lost
  silently. Two alarms detect it afterwards; nothing prevents it.
- **Audit record: not redacted.** It holds what the model saw and returned
  after prompt-side filtering permitted it, verbatim.
- **Authorisation: all-or-nothing.** One master key, no virtual keys
  (`DATABASE_URL` is unset), no per-caller budget or rate limit. Any holder can
  call every route, including `local-grounded` and the pass-through.
- **No DLP.** The guardrail is a content classifier, not an egress control. It
  cannot stop a caller exfiltrating material they are already entitled to
  read, and it does not inspect outbound traffic.
- **One cross-region call.** The evaluate Lambda's `RetrieveAndGenerate` is
  the only one, and whether it leaves `aws_region` depends on the form chosen
  for `knowledge_base_evaluation_model_id`. See [Data residency and choosing
  the evaluation model](#data-residency-and-choosing-the-evaluation-model).

The list is deliberately longer than the table: a control that is claimed and
unmeasured is worse than one that is absent, because the reader stops looking.

**What a high-assurance deployment would add**, in rough order of value: S3
Object Lock in compliance mode on the audit bucket; per-caller virtual keys with
budgets, which needs the database this stack deliberately does not run; a
region-pinned generation model, removing the only cross-region call; filtering
on the agent-runtime pass-through, which is measured to be absent; a DLP pass
over retrieved chunks. None is implemented here, and none is claimed.

The secret is created empty and populated out of band.

**The gate does not catch that**, which an earlier revision of this paragraph
claimed it did. `config_secret_version_written` defaults to true, so the
precondition short-circuits and is never evaluated; and when the secret
genuinely has no version, `data.aws_secretsmanager_secret_version.config` in
`modules/workloads/litellm-gateway/main.tf` fails first, with

    can't find the specified secret value for staging label: AWSCURRENT

which names neither the variable nor the command that fixes it. That is why
the first apply is the two-phase sequence above rather than a single apply
guarded by a precondition.

Left alone, an empty secret produces a task that starts, aborts at config
parse, and is rolled back by the circuit breaker several minutes later — a
failure that costs more and names the wrong subsystem.

### Knowledge-base retrieval

The proxy answers corpus questions on `/v1/chat/completions` through LiteLLM's
vector store registry — **not** through a Bedrock model entry.

`scripts/write-litellm-config.sh` emits a second model entry, `local-grounded`,
alongside `local`. Both point at the same vLLM upstream; the difference is that
`local-grounded` carries `vector_store_ids`, so LiteLLM uses the last user
message as the retrieval query, calls Bedrock's `Retrieve` on the knowledge
base, prepends the returned chunks to the conversation, and then dispatches to
vLLM as usual. Generation stays on the GPU instance.

Because it runs on model dispatch, the guardrail applies. The audit callback
applies here and, as measured elsewhere, on the pass-through too — so model
dispatch is not what distinguishes them. The distinction is the guardrail:
applied on the model-dispatch path, and measured absent on the pass-through.

The registry is declared once; the model entry references it by id:

~~~yaml
vector_store_registry:
  - vector_store_name: bedrock-knowledge-base
    litellm_params:
      vector_store_id: "<knowledge base id>"
      custom_llm_provider: "bedrock"
~~~

#### Why an earlier revision of this section said it was impossible

The search that produced that conclusion covered `litellm/llms/`:

~~~bash
ls /app/.venv/lib/python3.13/site-packages/litellm/llms/ | grep -i bedrock
#   bedrock, bedrock_mantle          -- there is no bedrock_agent provider

grep -rn "retrieve" /app/.venv/lib/python3.13/site-packages/litellm/llms/bedrock/
#   vector_stores/transformation.py  /knowledgebases/{id}/retrieve -- returns
#                                    chunks, under /v1/vector_stores, not a
#                                    generated answer under /v1/chat/completions
#   batches/, files/                 batch jobs and S3 file operations
#   common_utils.py, base_aws_llm.py OIDC token messages
~~~

`constants.py` names `"retrieveAndGenerate/"` as a path string, but nothing
under `llms/` implements it as a chat completion.

A vector store is not a model provider, which is where that search went wrong.
The implementation is on the proxy's own request path, in
`proxy/common_request_processing.py`
(`_collect_response_file_search_vector_store_ids`,
`_authorize_response_file_search_vector_stores`).

A `model_list` entry of the form `model: bedrock/<arn>` could never have
worked either: it routes to `InvokeModel`, and Bedrock rejects the RAG
parameters as `extraneous key [knowledgeBaseConfig]`. The model then answers
from its own weights, which is why two earlier attempts looked successful
while retrieving nothing.

#### Verified end to end

With a 21-document corpus ingested, a question answerable only from one of
those documents returns a grounded answer and a non-empty `search_results`:

~~~bash
curl -s --max-time 120 "http://$ALB/v1/chat/completions" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
  -d '{"model":"local-grounded","messages":[{"role":"user","content":"What is the maximum number of concurrent sessions the ZX-9000 gateway supports?"}],"max_tokens":256}' \
  | jq '{content: .choices[0].message.content,
         sources: [.choices[0].message.provider_specific_fields.search_results[]?.data[]?.filename]}'
~~~

Two assertions, and the first is what makes the test meaningful: the answer
restates a fact that exists only in the ingested document, **and**
`choices[0].message.provider_specific_fields.search_results` is non-empty.

**Measured on this deployment.** Asked against a corpus of twenty AWS PDFs
supplied by the reader plus the tracked 242-character fixture
`corpus/zx9000.txt` stating "a maximum of 48 concurrent sessions" — a fact that
appears nowhere else — the route retrieved the chunk and the reasoning block
quoted it:

    towards the end of the context, there's a section labeled
    "ZX-9000 Gateway — Operations Summary." ... It says, "The ZX-9000 gateway
    supports a maximum of 48 concurrent sessions."

`search_results` carried five entries. Two details from that run:

- **`max_tokens: 256` truncated the answer.** The visible reply stops mid
  sentence at "then rejected with", and the fact appears only inside the
  `<think>` block. Judge the run on whether the fact is anywhere in
  `content`, not on whether the final sentence is complete.
- **Every `filename` read `bedrock-kb-document-unknown`.** That is the
  placeholder described below, not a retrieval failure. The evidence that the
  right document was retrieved is the content, which is why the
  citation-filename section below exists rather than being cosmetic.

The distinction that matters is between an empty corpus and no lookup at all.
An empty corpus returns `search_results: [{..., data: []}]` — the key present,
the data empty. A rejected config returns no `search_results` key.

Ask a question the document actually answers. "What is this knowledge base
about?" returns `data: []` even on a working route, because an operations
summary does not describe its own purpose.

#### A short document can rank last even when it contains the answer

Measured on the 21-document corpus, asking near-verbatim from the 242-character
`zx9000.txt` fixture in `corpus/`:

| `overrideSearchType` | `zx9000.txt` score | Rank |
|---|---|---|
| unset (the default) | 0.264 | 25 of 25 |
| `SEMANTIC` | 0.181 | last of 5 |
| `HYBRID` | **1.0** | 1 of 5 |

Unrelated Well-Architected PDFs scored 0.66-0.73 on the same query while
containing nothing about it. The low score therefore does not mean "this
document is irrelevant" — it means a 4,000-character document with dense
shared vocabulary outscores a 242-character document carrying one unique
term. Only the lexical half of hybrid search recognises `ZX-9000`, and it
recognises it decisively.

This matters because LiteLLM's vector store registry sets `numberOfResults`
and does **not** set `overrideSearchType`, so `local-grounded` takes the
default. On a corpus where the answer lives in one short document, that
document can be absent from the returned chunks even though it is indexed —
and the response is then fluent and grounded in the wrong passages rather
than obviously broken.

Diagnose with a direct `Retrieve` using `overrideSearchType: "HYBRID"` before
concluding that retrieval is broken or that the ingest was incomplete.

**This table does not predict what `local-grounded` returns.** On the same
corpus the route retrieved the chunk successfully, with the full natural-
language question as the query rather than the terse probe strings above. The
measurements are of the direct API under those specific queries; the route's
behaviour with a real question is a separate observation, and the one that
matters operationally. Read this section to understand why a probe scores
oddly, not as a gate on whether the route works.

#### The citation filename is a placeholder

`filename` reads `bedrock-kb-document-unknown`. The cause is **not** a missing
metadata sidecar, which an earlier revision of this section claimed.

The PDFs in the corpus carry a sidecar in the typed form Bedrock documents,
declaring `document_name` and — since schema version 4 — `filename` alongside
it. Measured with `scripts/verify_ingestion.sh` section 2c, the `metadata`
column for those documents holds only `sourceUrl`:

    {"sourceUrl": "s3://<bucket>/<file>.pdf"}

The reason is the mapping, and it is one-to-one: **every key a sidecar declares
becomes a column of that name.** `document_name` works because the schema step
created that column; a key with no column fails the insert rather than being
ignored. Attributes are therefore never metadata entries at all, and LiteLLM
reads the `metadata` column — so no sidecar can put a key where LiteLLM looks,
whatever name is chosen.

The `document_name` column is populated for the 20 PDFs and null for a document
uploaded without a sidecar, which is the same mapping seen from the other side.
LiteLLM does not consult that column either.

Retrieval is unaffected. When the source object matters, `location.s3Location.uri`
from a direct `Retrieve` call carries it, and it returns the correct object even
when `document_name` is null.

A revision of the generator emitted `filename` alongside `document_name`, on
the theory that metadata is what LiteLLM reads and that it was the key name
that mattered. It was applied to all 21 documents, the bucket was emptied, and
the corpus was re-uploaded with its sidecars. The job failed again — `status:
FAILED`, `scanned: 21`, `new: 0` — and this time `failureReasons` was read:

    ERROR: column "filename" of relation "bedrock_kb" does not exist;
    Position: 89; SQLState: 42703

That answers the question, and it re-explains the earlier `.txt` attempt with
it. Every key a sidecar declares is mapped to a **column of the same name**,
and a key with no column fails the insert. `document_name` ingested cleanly
because schema version 3 created that column, for exactly this reason — the
same 42703, naming `document_name`. The `.txt` run was never about the document
type, and this one was never about "a second attribute"; both were a missing
column, named in the error from the start.

So the prompt cannot be corrected through a sidecar, for a structural reason
rather than an unexplained one: attributes become columns, and columns are not
what LiteLLM reads. `filename` is a placeholder no sidecar can fill. Use
`location.s3Location.uri` from a direct `Retrieve` when the source object
matters.

Schema version 4 added the `filename` column, and it is present: querying
`information_schema.columns` for `bedrock_integration.bedrock_kb` lists six
columns in order — `id`, `chunk`, `vector`, `metadata`, `document_name`,
`filename`. That is the prerequisite for the two-attribute sidecar, because a
key with no matching column is what failed the previous sync.

The ingest with the two-attribute sidecar now succeeds: a job against the
corpus returned `status: COMPLETE` with `failureReasons: null`, so declaring
both keys is accepted by the backend. That answers the narrower question the
previous sync raised — two attributes are fine — and is the whole of what the
job status proves.

Section 2c was then read, and `metadata_sample` still showed only the
service-written `sourceUrl`. Read alone that looks like the negative result —
the attribute did not reach the column LiteLLM reads. It is not: it shows the
mapping above working as described, with the declared value in its own column
and `metadata` holding only what the service writes.

The job that produced those rows reported `scanned: 21` with `new: 0`,
`modified: 0` and `skipped: 0`, so on its own it indexed nothing and left the
rows unattributable to any particular ingest — and a stale read looks exactly
like this. The `filename` column settles it: it did not exist before schema
version 4, so every row written earlier holds NULL there. Section 2 counts
6587 non-null `filename` values across as many chunks, which no pre-v4 write
can produce. The rows are therefore from an ingest that ran after the column
existed and read the two-attribute sidecar.

That also corrects a prediction this section made one revision earlier: it
expected a re-index-nothing job to report `skipped: 21`, and an unchanged
corpus reports nothing at all — every counter zero except `scanned`. Neither
`new` nor `skipped` is the discriminator for whether a read is current. A
non-null count in a column that did not previously exist is.

Where the value lands is answered rather than predicted: in a column, and not
in the JSONB. A sidecar's `filename` value is inserted into
`bedrock_integration.bedrock_kb.filename`, the column schema version 4
created, while `metadata` keeps only what the service writes itself — which
is `sourceUrl`.

LiteLLM's Bedrock vector-store transformation reads `metadata`. The
placeholder is therefore permanent for this backend: no sidecar can fill it,
whatever name is chosen, because sidecar keys become columns and columns are
not what LiteLLM reads. `location.s3Location.uri` from a direct `Retrieve` is
the citation identity.

One qualification from the `/v1/rag/query` measurement: the top-level
`filename` is still `bedrock-kb-document-unknown`, but each `search_results`
entry there carries an `attributes` object with `document_name` and `filename`
holding the real source file name. The source is therefore recoverable from
that route as `attributes.filename`; the placeholder is unchanged for the
top-level field, which is what everything else in this section reads. Whether
`local-grounded` exposes the same `attributes` object has not been re-read.

An earlier revision listed two possible outcomes, the second being that
`filename` might also reach `metadata` and make the placeholder correctable.
That branch is closed — it does not. `verify_ingestion.sh` section 2c is the
read to repeat if a future `litellm_image_tag` changes where the
vector-store transformation looks.

#### Two other routes: one ruled out, one working

The pass-through is ruled out because it is measured unfiltered.
`/v1/rag/query` is not a drop-in replacement for `local-grounded` on request
shape — it takes its own `retrieval_config` body and its `model` must name a
`model_list` entry — and after the `api_key` fix it returns a grounded answer.
So this stack has a third retrieval route alongside `local-grounded` and the
pass-through, with the different caveats each carries. Both are recorded
because both look plausible and because what rules the first one out is not
what makes the second one work.

- **`/bedrock/retrieveAndGenerate/`** — the agent-runtime pass-through.
  Returns 200 with the native response shape
  (`{"citations":[],"output":{...},"sessionId"}`), so the call itself works.
  The **trailing slash is load-bearing**: the matcher is a substring test over
  constants that each end in `/`, so without it the request falls through to
  the Bedrock model proxy and answers `400 'model' keyword not found`. What
  rules it out is where the guardrail is attached: it is configured on a
  `model_list` entry and applied on the model-dispatch path, which a
  pass-through endpoint does not take. A prompt sent this way is therefore not
  filtered, and that is now MEASURED rather than inferred:
  `scripts/verify-guardrail-passthrough.sh` sends the same injection prompt to
  three places and reads the envelope rather than the wording.

    ApplyGuardrail, source=INPUT       GUARDRAIL_INTERVENED
    /v1/chat/completions, model local  HTTP 400, blocked message
    /bedrock/retrieveAndGenerate/      HTTP 200, reached Bedrock

  The envelope is what separates the last two. A proxy-side block raises before
  dispatch and answers 400 with an error object; a request that reached Bedrock
  answers 200 with `output.text` and a `sessionId`. Reading the response text
  would conflate them, because an empty corpus produces a refusal that looks
  exactly like a guardrail intervention.

  The audit callback, by contrast, **does** fire here.
  `scripts/verify-audit-passthrough.sh` sent a marked prompt through this route
  and a control prompt through `local`, then looked for both markers in the
  delivered objects: both were present. The prediction that a callback
  registered for model dispatch could not see a pass-through request was
  simply wrong. `litellm_settings.callbacks` is global, so it fires for
  pass-through endpoints too.

  So the two controls part company on this route, and the reason is worth
  stating because the two arguments looked identical. The audit callback is
  registered globally through `litellm_settings.callbacks`, so it fires for
  every request the proxy handles. The guardrail is attached to a `model_list`
  entry and applied on the model-dispatch path, which a pass-through endpoint
  never takes. One of those turned out to be a property of the image and the
  other a property of the route -- which is why the audit half had to be
  measured before the guardrail half could be assumed either way.
- **`/v1/rag/query`** — present in this image
  (`proxy/rag_endpoints/endpoints.py`), and **works** since the `api_key` fix
  was applied. `/openapi.json` lists four RAG paths: `/rag/query`,
  `/rag/ingest`, `/v1/rag/query` and `/v1/rag/ingest`. The request body is not
  in the OpenAPI schema — the endpoint parses a raw `Request`, so the example
  in the route's own docstring is the shape. A working body is `model`,
  `messages`, and `retrieval_config` with `vector_store_id`,
  `custom_llm_provider: "bedrock"` and `top_k: 5`; `model` names the
  `model_list` entry (`local`), and `custom_llm_provider` matches the vector
  store registry entry. The route returns a `chat.completion` whose
  `choices[0].message.provider_specific_fields.search_results` carries the
  chunks, the same shape `local-grounded` returns.

  **Measured after the `api_key` fix:** one POST with the ZX-9000 question
  returned HTTP 200, a grounded answer naming 48 concurrent sessions, and
  `search_results` with five entries. The correct `zx9000.txt` chunk scored
  0.14 and ranked fifth of five; the top four were unrelated reliability and
  serverless passages, consistent with the ranking table above. So the `403
  {"detail":"Bedrock guardrail request failed"}` recorded before the fix was
  the same `api_key` defect, not a route-specific failure, and `api_key` is
  eliminated as the cause on this route too.

  Two fields are worth noting. `file_id` and `filename` on the top-level
  search result are still placeholders (`bedrock-kb-unknown` and
  `bedrock-kb-document-unknown`), but an **`attributes`** object carries
  `document_name` and `filename` with the real source name — the two columns
  schema versions 3 and 4 added, rather than the metadata JSONB. So the source
  file is recoverable from this route as `attributes.filename` even though the
  top-level `filename` remains the placeholder.

  **Not measured yet on this route: guardrail filtering and audit.** The
  request was benign and returned 200; no injection prompt has been sent here
  and no marker has been looked for in the audit bucket. The pass-through is
  measured unfiltered and audited; this route is neither yet. One probe each
  would settle it, and until then the route should not be recommended where
  filtering or audit is relied on.

The IAM grant for this path is what the `local-grounded` entry exercises.
`main.tf` passes `knowledge_base_id` with `enable_model_invocation =
true`, so the task role carries `KnowledgeBaseRetrieval` (`bedrock:Retrieve` and
`bedrock:RetrieveAndGenerate` on the KB ARN) and `InvokeFoundationModels` (on
`model_arns`, which includes `module.rag_pipeline.evaluation_model_arn` plus the
foundation-model wildcard for a cross-region profile). Root also registers the
proxy's security group on the endpoint SG, so `bedrock-agent-runtime` —
default-on — is reached without NAT.

`local` remains ungrounded and is unchanged, so a client that does not want
retrieval keeps its current behaviour. Choosing between the two is a
request-level decision — `"model": "local-grounded"` for a corpus question,
`"model": "local"` otherwise — and nothing in `scripts/write-litellm-config.sh`
has to change.

### Data residency and choosing the evaluation model

One variable decides whether this deployment is single-region, and it is not a
Terraform feature: `knowledge_base_evaluation_model_id`.

**Regional regardless of its value.** Aurora, the knowledge base, the
embeddings, the Data API, every S3 store, Firehose and the proxy's `Retrieve`
call all stay in `aws_region`. Ingestion never leaves it — knowledge bases
invoke `embedding_model_id` themselves, in-region, and nobody chooses where.
The proxy's `local-grounded` route is also regional by construction: it calls
`Retrieve` and then generates on the self-hosted instance, so it never touches
this model at all.

**What can leave.** The evaluate Lambda's `RetrieveAndGenerate` invokes a
generation model. If that model is named by a cross-region inference profile —
an `apac.`, `us.`, `eu.` or `us-gov.` prefix — the call may be served from a
peer region in that geography, carrying the retrieved chunks out in the request
and the generated answer back in the response. That payload is the material a
residency requirement usually cares about.

#### The rule

| If the model is | Then |
|---|---|
| invocable with on-demand throughput in `aws_region` — form 1 (bare ID) or form 3 (foundation-model ARN) | the stack is single-region |
| only invocable through an inference profile | the profile's geography is the real envelope |

There is no switch for this and no `validation` block can enforce it, because
the answer is a property of the model and the region rather than of the
configuration. The three checks below are what turn it into a decision.

#### 1. Narrow to candidates

~~~bash
aws bedrock list-foundation-models \
  --region "$TF_VAR_aws_region" \
  --by-inference-type ON_DEMAND \
  --query 'modelSummaries[?modelLifecycle.status==`ACTIVE`].[modelId, providerName, join(`/`, inferenceTypesSupported || `[]`)]' \
  --output table
~~~

The `join` is not decoration. `inferenceTypesSupported` is a **list**, and the
table renderer rejects a list inside a projection:

    aws: [ERROR]: Row should have 1 elements, instead it has 2

Joining it to a scalar first is what makes `--output table` usable, and the
separator is cosmetic — `/` here because no inference-type name contains one.

An earlier revision of this section gave the same query under `--output text`
with a note that piping through `column -t` would tidy it. That form was never
run; the one above was, against this deployment, and produced:

    +------------------------------------+-------------+--------------------------------+
    |  anthropic.claude-opus-5           |  Anthropic  |  ON_DEMAND/INFERENCE_PROFILE   |
    |  anthropic.claude-sonnet-5         |  Anthropic  |  ON_DEMAND/INFERENCE_PROFILE   |
    |  amazon.titan-embed-text-v2:0      |  Amazon     |  ON_DEMAND                     |
    |  twelvelabs.marengo-embed-2-7-v1:0 |  TwelveLabs |  ON_DEMAND                     |
    +------------------------------------+-------------+--------------------------------+

This filter **is** discriminating, which is worth stating because it is not
obvious. Measured in `ap-northeast-2`: Nova is absent from the result while
`anthropic.claude-opus-5`, `anthropic.claude-sonnet-5` and two embedding models
appear. Nova is the model whose bare ID this stack had to abandon for a
profile, so the filter is excluding profile-only models rather than merely
re-sorting them.

What it still cannot tell you: whether *your account* may invoke a model, and
whether an agreement has been accepted. Both are in the next step.

#### 2. Check the four gates

~~~bash
aws bedrock get-foundation-model-availability \
  --region "$TF_VAR_aws_region" \
  --model-id "<candidate>" \
  --output json
~~~

Four fields, and all four have to pass:

| Field | Passing value | Values otherwise |
|---|---|---|
| `regionAvailability` | `AVAILABLE` | `NOT_AVAILABLE` |
| `entitlementAvailability` | `AVAILABLE` | `NOT_AVAILABLE` |
| `authorizationStatus` | `AUTHORIZED` | `NOT_AUTHORIZED` |
| `agreementAvailability.status` | `AVAILABLE` | `PENDING`, `NOT_AVAILABLE`, `ERROR` |

Two details that are easy to miss. `agreementAvailability` carries an
`errorMessage` alongside its status, and that message is the only place the
reason appears when the status is `ERROR`. And three of the four top-level
fields are not marked required on output, so a field can be **absent** rather
than set to a failing value — which makes the obvious script test wrong:

~~~bash
# WRONG: an absent field passes this
jq -e '.regionAvailability != "NOT_AVAILABLE"'
~~~

Require the passing value explicitly, which fails closed on absence:

~~~bash
aws bedrock get-foundation-model-availability \
  --region "$TF_VAR_aws_region" \
  --model-id "<candidate>" \
  --output json \
| jq -e '
    .regionAvailability == "AVAILABLE"
    and .entitlementAvailability == "AVAILABLE"
    and .authorizationStatus == "AUTHORIZED"
    and .agreementAvailability.status == "AVAILABLE"
  '
~~~

Measured on this deployment: `anthropic.claude-opus-5` and
`anthropic.claude-sonnet-5` both return `AVAILABLE`, `AVAILABLE`,
`AUTHORIZED` — and `agreementAvailability.status: NOT_AVAILABLE`. Both of the
only two non-embedding candidates fail on the one field whose name is least
obvious. A reader who checked `regionAvailability` alone would pick either and
get `AccessDeniedException` on the first evaluation.

Treat any status other than `AVAILABLE` as blocking, including values not in
the table above. That is conservative if a status turns out to be advisory, and
costs only the time spent accepting an agreement that was not needed; ignoring
one and hitting `AccessDeniedException` on the first evaluation leaves no
obvious next step.

#### Accepting an agreement, if that is what blocked it

~~~bash
aws bedrock list-foundation-model-agreement-offers --help
aws bedrock create-foundation-model-agreement --help
~~~

Those are the two subcommands: list the offers, then create the agreement from
one. Their parameters are deliberately not reproduced here — run `--help`
rather than trusting a second-hand invocation. `delete-foundation-model-agreement`
exists to reverse it.

#### 3. Confirm with an invoke

~~~bash
aws bedrock-runtime invoke-model \
  --region "$TF_VAR_aws_region" \
  --model-id "<candidate>" \
  --content-type application/json \
  --accept application/json \
  --body '{"anthropic_version":"bedrock-2023-05-31","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}' \
  --cli-binary-format raw-in-base64-out \
  /tmp/out.json
~~~

Only one outcome disqualifies a candidate:

    ValidationException: Invocation of model ID <id> with on-demand
    throughput isn't supported. Retry your request with the ID or ARN of an
    inference profile that contains this model.

Everything else — a body-schema error, a throttle, a model-access denial —
means the ID resolved in-region. The body's correctness is irrelevant, which is
why a Claude-shaped body is fine as a probe for any generation model.

One caveat stated as an inference rather than a measurement: "everything else
means it resolved" assumes Bedrock performs the availability check before the
authorisation check. That ordering has not been measured here, so if an
`AccessDeniedException` appears and step 2 already passed all four gates, trust
step 2 over this one.

#### Proving the deployed choice

The report records the model actually used, so residency does not have to be
inferred from configuration:

~~~bash
aws s3 cp \
  "s3://$(tofu output -raw evaluation_results_bucket_id)/evaluation-results/<timestamp>-ingestion-<job>.json" - \
  | jq -r '.metadata.model_arn'
~~~

A `foundation-model/` ARN is in-region. An `inference-profile/` ARN is not, and
if its ID begins `apac.`, `us.`, `eu.` or `us-gov.`, that geography is the
deployment's real envelope whatever `aws_region` says.

#### What none of this establishes

That `RetrieveAndGenerate` accepts the model. It is a separate constraint with
no API, and it fails softly: the handler catches `ClientError` per golden
question, so a rejected model shows up as `aggregate.failed` in the report with
the Step Functions execution still `SUCCEEDED`. Check `.metadata.model_arn` and
the `aggregate` block together rather than the execution status alone.

#### If no acceptable model is invocable in-region

Three options, in increasing order of disruption:

1. **Accept the profile's geography** and amend the residency claim to match.
   The honesty matters more than the choice — a document that says "all data
   stays in `aws_region`" while `model_arn` names `apac.` is wrong in the one
   place a reviewer will look.
2. **Use provisioned throughput**, which is region-scoped and therefore
   single-region, at a cost that usually dwarfs the rest of the stack.
3. **Drop the generation call.** `Retrieve` returns chunks with their source
   URIs, which is enough to score recall and citation coverage without invoking
   a model, and removes the last cross-region path entirely. That is a change
   to `modules/rag-pipeline/evaluate/handler.py` rather than to configuration.

## Cost controls

The stack is built so idle cost can be driven down without redesign:

| Control | Behaviour |
|---|---|
| Aurora Serverless v2 | `min_acus = 0` enables auto-pause after `aurora_postgres_seconds_until_auto_pause` (default 300 s), subject to engine support in the region. Acceptance at apply is not evidence of pausing: a paused Serverless v2 cluster still reports `Status: available`, and `MinCapacity` reports the configured floor rather than the current capacity, so both read identically whether the cluster is paused or billing continuously. Only the CloudWatch `ServerlessDatabaseCapacity` metric distinguishes them — see `README.d/15-idle-and-restore.md`. |
| Spot compute | The LLM ASG defaults to Spot (`use_spot = true`). On-demand is a single flag flip. |
| Capacity bounds | ASG `min_size` / `max_size` stay small (0–2); desired capacity is ignored after create so scaling is operational, not a Terraform loop. |
| VPC endpoints vs NAT | Default-on interface endpoints keep routine control-plane and `RetrieveAndGenerate` traffic off the NAT gateway. Disabling an unpublished endpoint (e.g. `bedrock_agent_runtime` in ap-southeast-4) is supported and documented; traffic falls back to NAT. |
| Pipeline lifecycle | The ingest + evaluate module can be destroyed independently of the documents bucket. SQS, the DLQ, Lambdas, and the state machine leave with it. |
| No always-on public ALB | `sg_inference_caller` exists for a future caller; nothing public is attached by default. The only load balancer in the stack is the LLM proxy's internal ALB, which has no ingress until the deployment supplies one. |
| Idle profile | Three progressively deeper idle states, from scaling compute to zero through disabling the endpoint fleet and the NAT gateway. Roughly $350/month running down to about $25/month at rest. The staged procedure and its restore ordering are in `README.d/15-idle-and-restore.md`. |

Documents, evaluation-result objects and audit records are the durable
artefacts. Vectors are recomputable; the cluster is deliberately disposable
(`skip_final_snapshot = true`).

## Ingest + evaluate pipeline

~~~
S3 ObjectCreated (under ingestion_prefix)
  -> EventBridge rule "<name_prefix>-kb-pdf-created"
  -> SQS "<name_prefix>-kb-ingestion-events"          (batched, 180 s)
  -> Lambda "<name_prefix>-start-kb-pipeline"
  -> Step Functions "<name_prefix>-ingest-evaluate"
       InitRestartCount -> StartIngestionJob
         success -> NormalizeStart -> InitPollCount
         ConflictException -> adoption path:
           InitAdoptCount -> FindRunningIngestionJob
             (invokes discover-job Lambda, which paginates ListIngestionJobs)
           -> CheckAdoptableJob
                running job found -> AdoptRunningJob -> InitPollCount
                adopt budget exhausted -> IncrementRestartCount
                  -> CheckRestartBudget
                       restarts left -> StartIngestionJob
                       exhausted -> NoRunningJobFound (fail)
       InitPollCount
         -> WaitForIngestion (30 s) -> GetIngestionJob -> NormalizeStatus
         -> CheckIngestionStatus
              COMPLETE -> RunEvaluation
              FAILED / STOPPED -> IngestionJobUnsuccessful
              >240 polls -> IngestionTimedOut
              else -> WaitForIngestion
  -> Lambda "<name_prefix>-evaluate"
  -> GetObject golden dataset -> RetrieveAndGenerate per item -> PutObject results JSON
~~~

The knowledge base id, data source id, evaluation Lambda ARN, discovery
Lambda ARN, golden dataset URI and results prefix are injected into the ASL
via `templatefile()`, which is why the SQS message only carries the S3 batch
metadata — the state machine is startable from any trigger without the caller
needing to know those values.

The adoption path exists because Bedrock permits only one concurrent
ingestion job per data source. A second upload batch that arrives while the
first sync is running gets `ConflictException` from `StartIngestionJob`.
Rather than burn a retry budget and fail, that execution polls the job
currently holding the lock — which is doing equivalent work, since a job
re-syncs the whole data source regardless of what triggered it — and
evaluates it under that job's id. A conflict whose lock holder has already
finished is handled by re-attempting the start, bounded to three cycles.

## Failure handling

- **SQS** redelivers to the start Lambda up to 3 times, then parks the
  message in `<name_prefix>-kb-ingestion-events-dlq` (14-day retention).
- **Step Functions** catches per-task errors and transitions to a Fail
  state. There is no redelivery of a failed execution; retry via
  `start-execution` after fixing the cause.
- **The evaluate Lambda** catches per-question exceptions and continues,
  recording an `error` field on the affected item; the aggregate counts
  track successful vs. failed questions. A `ConflictException` inside
  `StartIngestionJob` does not reach this point — it is routed to the
  adoption path described above.

## Boot sequence

The launch template ships only `bootstrap-userdata.sh`, templated with three
values: userdata bucket, object key, region. Everything else is baked into the
fetched workload script at upload time.
