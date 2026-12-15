#!/usr/bin/env bash
#
# Generate litellm-config.yaml from the TF_VAR_* values already exported for
# `tofu`, so the proxy's upstream and the deployed inference server cannot
# disagree.
#
# Writes two files, both mode 600:
#
#   litellm-config.yaml        the secret value uploaded in the next step
#   litellm-master-key.env     sourceable, for the curl checks afterwards
#
# Override the paths with OUT= and MASTER_KEY_OUT=.
#
# Fails rather than emitting a config with a missing host, model or guardrail:
# an empty api_base produces a proxy that starts, authenticates and then times
# out on every request, and a guardrail that is declared but never referenced
# produces a proxy that serves unsanitised traffic while looking configured.
# Both are harder to diagnose than a refused start.
set -euo pipefail

: "${TF_VAR_zone_name:?TF_VAR_zone_name must be set (the private hosted zone name)}"
: "${TF_VAR_dns_name:?TF_VAR_dns_name must be set (the A record host label)}"
: "${TF_VAR_llm_model:?TF_VAR_llm_model must be set}"

# Both values are validated in variables.tf, so the default only covers an
# environment that never exported the variable at all.
framework="${TF_VAR_llm_framework:-ollama}"

case "$framework" in
  # Ports match modules/workloads/ec2-spot-llm-stack/security-groups, which
  # derives the same number from the same variable.
  vllm)   llm_port=8000;  model="openai/${TF_VAR_llm_model}" ;;
  ollama) llm_port=11434; model="ollama/${TF_VAR_llm_model}" ;;
  *) printf 'unsupported TF_VAR_llm_framework=%s (expected vllm or ollama)\n' "$framework" >&2; exit 1 ;;
esac

api_base="http://${TF_VAR_dns_name}.${TF_VAR_zone_name}:${llm_port}/v1"
master_key="sk-$(openssl rand -hex 32)"

# --- guardrail ---------------------------------------------------------------
#
# The Bedrock guardrail is created by module.guardrail and its id and effective
# version are root outputs. Reading them from `tofu output` rather than from a
# TF_VAR keeps them in step with what was actually deployed -- a TF_VAR would be
# a second copy of a value Terraform already owns, and would drift the moment
# the guardrail version was republished.
#
# Guardrail id is preferred over ARN because ApplyGuardrail takes identifier and
# version as separate parameters; an ARN with the version already on the end is
# rejected.
guardrail_id="${GUARDRAIL_ID:-}"
guardrail_version="${GUARDRAIL_VERSION:-}"

if [ -z "$guardrail_id" ] || [ -z "$guardrail_version" ]; then
  if command -v tofu >/dev/null 2>&1; then
    guardrail_id="${guardrail_id:-$(tofu output -raw guardrail_id 2>/dev/null || true)}"
    guardrail_version="${guardrail_version:-$(tofu output -raw guardrail_effective_version 2>/dev/null || true)}"
  fi
fi

if [ -z "$guardrail_id" ] || [ -z "$guardrail_version" ]; then
  cat >&2 <<'MSG'
error: could not resolve the guardrail id/version.

The proxy's task role grants bedrock:ApplyGuardrail, and the design intent is
that every request is sanitised. A config without the guardrail therefore
proxies unguarded traffic while the grant sits unused, which is worse than
failing here.

Either run this from a directory with Terraform state (so `tofu output -raw
guardrail_id` works), or supply both explicitly:

  GUARDRAIL_ID=<id> GUARDRAIL_VERSION=<version> scripts/write-litellm-config.sh

Find them with:

  tofu output -raw guardrail_id
  tofu output -raw guardrail_effective_version
MSG
  exit 1
fi

# --- which guardrail hooks to emit ------------------------------------------
#
# PRE_CALL_ONLY now defaults to 0: both hooks are emitted, and response-side
# filtering runs.
#
# The default was 1 for several revisions because post_call failed on every
# benign request. That failure is resolved, and the cause is recorded here so
# the default is not flipped back on a wrong theory:
#
#   benign prompt  -> 403 Bedrock guardrail request failed
#   injection      -> blocked at pre_call, with a full assessment
#
# Four explanations were eliminated by measurement before the real one:
#
#   - IAM. ApplyGuardrail and GetGuardrail both simulate as allowed, and a
#     boto3 apply_guardrail(source=OUTPUT) under the task role returns NONE.
#   - Latency. The ~9 ms failure is an ordinary round trip over an interface
#     endpoint in-region, not a client-side raise.
#   - output_scope. The same boto3 call with and without it returns NONE.
#   - The SigV4 service name. scripts/probe-guardrail-signing.sh shows
#     `bedrock` returning 200 and `bedrock-runtime` returning a 403 *with* a
#     message, so a signing-scope error is not this one.
#
# The cause was the model entry's api_key. LiteLLM's guardrail hook picks its
# auth path from it:
#
#   def bedrock_bearer_token(api_key):
#       token = api_key if api_key is not None else \
#               get_secret_str("AWS_BEARER_TOKEN_BEDROCK")
#       return token or None
#
# Any non-empty string becomes a bearer token, so `api_key: "unused"` made the
# hook send `Authorization: Bearer unused` to bedrock-runtime. Bedrock rejects
# that with 403 and no message body, which is exactly what
# _parse_bedrock_guardrail_error_response renders as its generic text.
#
# It also explains the pre_call / post_call asymmetry: pre_call runs before the
# request body's api_key reaches the hook, so it signed with SigV4 and worked.
#
# The fix is the empty api_key below plus OPENAI_API_KEY on the task
# definition. Do not "simplify" those into one value; see the api_key comment
# in the model_list block.
#
# The post_call block is built with a quoted heredoc and placeholder
# substitution rather than a second unquoted heredoc, because the guardrail
# identifiers are interpolated into YAML that the shell must not re-expand.
if [ "${PRE_CALL_ONLY:-0}" = "1" ]; then
  model_guardrail_list="        - bedrock-content-safety"
  post_call_block="# PRE_CALL_ONLY=1: no response-side guardrail is configured."
else
  model_guardrail_list="        - bedrock-content-safety
        - bedrock-content-safety-output"
  # output_scope is NOT required by Bedrock for source=OUTPUT. Verified on
  # this deployment: a boto3 apply_guardrail(source=OUTPUT) from inside the
  # task returns action=NONE both with and without it. It is set because
  # INTERVENTIONS returns only the assessments that actually fired, which is
  # what the post_call path acts on, where FULL returns every configured
  # filter's assessment whether or not it matched and inflates the response
  # for no benefit.
  #
  # The plumbing, from bedrock_guardrails.py of the running image (v1.112.3):
  #
  #   line 397  outputScope: BedrockGuardrailOutputScope | None = None
  #   line 418  self.outputScope = outputScope
  #   line 1408 if self.outputScope is not None and "outputScope" not in
  #             bedrock_request_data: bedrock_request_data["outputScope"] = ...
  #
  # so an unset value means the key never reaches the request body at all and
  # the service default applies. The enum values are FULL and INTERVENTIONS --
  # not INTERVENTION, which the API rejects with a ValidationException.
  #
  # This was originally added as the suspected cause of a post_call 403
  # ("Bedrock guardrail request failed"). It is not: the failure cleared when
  # the config was regenerated but the scope was never the discriminator.
  # See the troubleshooting row in README.d/13-operations.md.
  post_call_block="$(cat <<'YAML'
  - guardrail_name: bedrock-content-safety-output
    litellm_params:
      guardrail: bedrock
      mode: post_call
      guardrailIdentifier: "__GUARDRAIL_ID__"
      guardrailVersion: "__GUARDRAIL_VERSION__"
      output_scope: INTERVENTIONS
YAML
)"
  post_call_block="${post_call_block//__GUARDRAIL_ID__/$guardrail_id}"
  post_call_block="${post_call_block//__GUARDRAIL_VERSION__/$guardrail_version}"
fi

# Say which hooks the generated config carries. Silent degradation is the
# exact failure this section exists to prevent: the proxy serves, the checks
# pass, and a control is missing with nothing announcing it.
if [ "${PRE_CALL_ONLY:-0}" = "1" ]; then
  printf '\nNOTE: PRE_CALL_ONLY=1 was set explicitly.\n' >&2
  printf '      The guardrail is applied to prompts only. Response-side content\n' >&2
  printf '      filters do not run, so a prompt that passes PROMPT_ATTACK can\n' >&2
  printf '      still produce output the HATE or VIOLENCE filters would reject.\n' >&2
  printf '      This is opt-in now, not the default: unset PRE_CALL_ONLY to emit\n' >&2
  printf '      both hooks.\n\n' >&2
fi

# --- knowledge-base retrieval ------------------------------------------------
#
# Grounded generation through /v1/chat/completions, via LiteLLM's vector store
# registry. NOT a Bedrock model entry, and NOT the agent-runtime pass-through.
#
# The mechanism, per the LiteLLM Knowledge Bases docs: declare the knowledge
# base once under `vector_store_registry`, reference it from a model entry with
# `vector_store_ids`, and LiteLLM uses the last message as the retrieval query,
# prepends the returned chunks to the conversation, and then calls the model.
# Retrieval is Bedrock's `Retrieve`; generation stays on whatever model is
# named, so `model: ${model}` keeps generation on the self-hosted vLLM.
#
# This is the route that matters because it runs on model dispatch, which is
# where module.guardrail is attached and where firehose_audit hooks. Verified
# present in this image: proxy/common_request_processing.py defines
# _collect_response_file_search_vector_store_ids and
# _authorize_response_file_search_vector_stores, so file_search is handled in
# the proxy's normal request path rather than in a provider module.
#
# The two alternatives, both measured against this deployment:
#
#   /bedrock/retrieveAndGenerate/   works -- 200 with the native response shape
#                                   {"citations":[],"output":{...},"sessionId"}.
#                                   But it bypasses the guardrail and writes no
#                                   audit record, because both are wired to
#                                   model dispatch. The trailing slash is
#                                   required: the matcher is a substring test
#                                   over constants that end in "/", so without
#                                   it the request falls through to the Bedrock
#                                   model proxy and answers
#                                   400 "'model' keyword not found".
#   /v1/rag/query                   exists in this image and DOES apply the
#                                   guardrail -- it returned
#                                   403 "Bedrock guardrail request failed".
#                                   Which hook raised that was never
#                                   established, and the cause of the post_call
#                                   403 (a non-empty model api_key read as a
#                                   bearer token) is now fixed, so this route
#                                   may work again. It has NOT been re-tested;
#                                   see "Two other routes" in
#                                   README.d/03-architecture.md.
#
# An earlier revision of this file emitted a `model: bedrock/<arn>` entry with
# a knowledgeBaseConfig block. That routed to InvokeModel and Bedrock rejected
# the RAG parameters as extraneous keys; the model then answered from its own
# weights, so /v1/models listed the route and only a corpus-specific question
# exposed that nothing had been retrieved.
#
# THE ENTRY IS ADDITIVE. `local` keeps its current behaviour exactly, so a
# client that does not ask for the grounded model sees no change and the
# existing verification scripts keep testing what they tested before.
#
# NOTHING HERE CAN BE VERIFIED WITHOUT AN INGESTED CORPUS. An empty index
# returns no chunks, and the model then answers from its own weights -- which
# is indistinguishable from working retrieval in the response body. The test
# that distinguishes them is a question answerable only from an uploaded
# document.
kb_route="${GROUNDED_ROUTE:-1}"
kb_id="${KB_ID:-}"

if [ "$kb_route" = "1" ] && [ -z "$kb_id" ]; then
  if command -v tofu >/dev/null 2>&1; then
    kb_id="$(tofu output -raw knowledge_base_id 2>/dev/null || true)"
  fi
fi

if [ "$kb_route" = "1" ] && [ -z "$kb_id" ]; then
  printf 'warning: knowledge_base_id unresolved; emitting no grounded route.\n' >&2
  printf '         Set KB_ID=<id>, or GROUNDED_ROUTE=0 to silence this.\n' >&2
  kb_route=0
fi

if [ "$kb_route" = "1" ]; then
  # SINGLE-QUOTED heredocs with placeholder substitution, matching
  # post_call_block above.
  #
  # An UNQUOTED heredoc runs command substitution over its body, so a
  # backtick-quoted word in a comment is executed rather than written. This
  # comment used to read
  #
  #   # Empty for the reason recorded on the `local` entry above
  #
  # which ran `local` as a command and printed
  #
  #   line 262: local: can only be used in a function
  #
  # while replacing both backticks and the word with that command's empty
  # output. The generated config therefore said
  #
  #   # Empty for the reason recorded on the  entry above
  #
  # so the error was loud and the corruption silent -- the worse of the two
  # combinations, and it shipped into the secret until the grep caught it.
  #
  # Single quotes disable substitution entirely. The four values that must
  # expand are substituted afterwards, with placeholder names chosen so they
  # cannot collide with YAML content.
  grounded_model_block="$(cat <<'YAML'

  # Grounded: same upstream as `local`, but LiteLLM retrieves from the
  # knowledge base first and prepends the chunks. Guardrails are attached for
  # the same reason: the prompt is filtered either way, because both entries
  # run model dispatch.
  - model_name: local-grounded
    litellm_params:
      model: __MODEL__
      api_base: __API_BASE__
      # Empty for the reason recorded on the `local` entry above: a non-empty
      # value is read as a Bedrock bearer token by the guardrail hook. Both
      # entries carry the same value so the two models cannot disagree about
      # whether they can be guarded.
      api_key: ""
      vector_store_ids:
        - "__KB_ID__"
      guardrails:
__GUARDRAIL_LIST__
YAML
)"
  grounded_model_block="${grounded_model_block//__MODEL__/$model}"
  grounded_model_block="${grounded_model_block//__API_BASE__/$api_base}"
  grounded_model_block="${grounded_model_block//__KB_ID__/$kb_id}"
  grounded_model_block="${grounded_model_block//__GUARDRAIL_LIST__/$model_guardrail_list}"

  kb_registry_block="$(cat <<'YAML'

vector_store_registry:
  # Declares the Bedrock Knowledge Base so a model entry can reference it by
  # id. custom_llm_provider is what routes retrieval to Bedrock; the region and
  # credentials come from AWS_REGION_NAME and the task role, both already set
  # in the task definition.
  - vector_store_name: bedrock-knowledge-base
    litellm_params:
      vector_store_id: "__KB_ID__"
      custom_llm_provider: "bedrock"
      vector_store_description: "Bedrock Knowledge Base for the RAG corpus"
YAML
)"
  kb_registry_block="${kb_registry_block//__KB_ID__/$kb_id}"
else
  grounded_model_block=""
  kb_registry_block=""
fi

out="${OUT:-litellm-config.yaml}"
key_out="${MASTER_KEY_OUT:-litellm-master-key.env}"

# umask 077 before the first redirect, so neither file is world-readable even
# momentarily between creation and the chmod.
umask 077

cat > "$out" <<YAML
model_list:
  - model_name: local
    litellm_params:
      model: ${model}
      api_base: ${api_base}
      # DELIBERATELY EMPTY, AND THE EMPTINESS IS LOAD-BEARING.
      #
      # This was "unused" until a guardrail failure was traced to it. LiteLLM's
      # Bedrock guardrail hook picks its auth path from this value:
      #
      #   def bedrock_bearer_token(api_key):
      #       token = api_key if api_key is not None else
      #               get_secret_str("AWS_BEARER_TOKEN_BEDROCK")
      #       return token or None
      #
      # No trailing backslash on the else line, and no backticks around the
      # word either.
      #
      # The backslash: this comment sits inside an UNQUOTED heredoc, where a
      # trailing backslash is a bash line continuation and silently joins the
      # next line into this one. The generated config then read
      #
      #   #       token = api_key if api_key is not None else       #               get_secret_str(...)
      #
      # which still parses as YAML -- it is a comment either way -- but
      # misrepresents the code it quotes, in the one file an operator reads
      # while debugging this exact hook.
      #
      # The backticks: an earlier revision of the sentence above wrapped the
      # word else in them, and bash ran that as a command substitution because
      # this heredoc is unquoted. The reported error was a syntax error near
      # unexpected token, pointing at the else a few lines further down --
      # which reads as a fault in the shell logic rather than in the prose. It
      # is the same hazard as the "local" note below, reintroduced by the very
      # comment warning about it. No backticks anywhere in this heredoc.
      #
      # so ANY non-empty string is passed through as a bearer token, and
      # _prepare_request then sends
      #
      #   Authorization: Bearer unused
      #
      # to bedrock-runtime. Bedrock rejects that with 403 and a body carrying
      # no message, which is exactly the shape
      # _parse_bedrock_guardrail_error_response renders as its generic
      # "Bedrock guardrail request failed" text.
      #
      # An empty string is NOT sufficient on its own.
      #
      #   bedrock_bearer_token("")  -> None  -> the guardrail hook signs with
      #                                         SigV4 under the task role  OK
      #   the OpenAI SDK            -> treats a FALSY key as unset and falls
      #                                back to OPENAI_API_KEY. With no such
      #                                variable the client raises
      #
      #                                  AuthenticationError: The api_key
      #                                  client option must be set either by
      #                                  passing api_key to the client or by
      #                                  setting the OPENAI_API_KEY
      #                                  environment variable
      #
      #                                so every request fails, measured on
      #                                this deployment with
      #                                scripts/verify-guardrail.sh.
      #
      # The two requirements are therefore met in two places, deliberately:
      #
      #   here, empty        shadows OPENAI_API_KEY so the guardrail hook sees
      #                      None and cannot take the bearer branch
      #   ecs.tf, the env    supplies the value the OpenAI SDK reads after this
      #                      one proves falsy
      #
      # Do not put a placeholder back here. "unused", "dummy" and every other
      # non-empty string are passed straight through as a Bedrock bearer token
      # and break post_call again. scripts/probe-bedrock-bearer-token.sh
      # prints the function and calls it with both values, so the claim is
      # reproducible rather than folklore.
      api_key: ""
      # Attached per-model rather than through a global default. This list is
      # the difference between "guardrails are configured" and "guardrails
      # run": an entry declared in the block below but not named here is never
      # invoked, and LiteLLM accepts that without a warning.
      guardrails:
${model_guardrail_list}

${grounded_model_block}

# The pre_call entry is always emitted. The post_call entry is emitted only
# when PRE_CALL_ONLY=0.
#
# This comment used to describe both entries unconditionally, so a
# PRE_CALL_ONLY=1 config claimed two hooks while listing one -- and then said
# so in the next line. The generated file is uploaded as the secret and read
# during an incident, so it has to describe what it contains.
#
# guardrailIdentifier is the bare id, not the ARN and not the version-scoped
# ARN: ApplyGuardrail takes identifier and version as separate parameters.
guardrails:
  - guardrail_name: bedrock-content-safety
    litellm_params:
      guardrail: bedrock
      mode: pre_call
      guardrailIdentifier: "${guardrail_id}"
      guardrailVersion: "${guardrail_version}"

${post_call_block}

litellm_settings:
  # The Firehose audit sink. LiteLLM resolves each entry as
  # <module>.<attribute>, so this names the module the task definition's
  # entrypoint wrapper writes to /tmp, and the logger instance it creates at
  # module scope.
  #
  # Emitted unconditionally, not behind a flag. The wrapper always writes the
  # module and the callback no-ops when AUDIT_DELIVERY_STREAM is empty, so the
  # only failure mode a flag would prevent is a config naming a module that is
  # not on PYTHONPATH -- which is a startup ImportError, visible and caught by
  # the circuit breaker rather than silent.
  #
  # If this image ever stops providing litellm.integrations.custom_logger the
  # proxy will not start at all. That is the intended direction: a proxy that
  # silently stops auditing is worse than one that refuses to run.
  callbacks:
    - firehose_audit.firehose_audit_instance

general_settings:
  master_key: ${master_key}
${kb_registry_block}
YAML

# Refuse to leave an invalid config behind.
#
# Twice now a malformed file has been uploaded to Secrets Manager and reached
# the proxy, where it fails at startup and is rolled back by the circuit
# breaker minutes later. Both times the fault was visible locally in one
# command, and both times that command was run by hand afterwards. Parsing here
# makes it structural instead: a config that cannot be parsed is a config that
# was never written, so anything the operator uploads has already been proven
# readable by the same parser the proxy uses.
#
# PyYAML specifically, not a generic YAML tool. LiteLLM's own load path is
# yaml.safe_load, so "parses here" means "parses there" rather than "parses
# under a different implementation that happens to accept different syntax".
#
# Skipped rather than fatal when PyYAML is absent: refusing to write a config
# on a machine without it would be a new failure mode of its own.
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
  if ! python3 - "$out" <<'PY'
import sys

import yaml

path = sys.argv[1]

try:
    with open(path) as fh:
        doc = yaml.safe_load(fh)
except Exception as exc:  # noqa: BLE001 - any parse failure is the finding
    sys.stderr.write(f"error: {path} is not valid YAML: {exc}\n")
    sys.exit(1)

if not isinstance(doc, dict):
    sys.stderr.write(f"error: {path} parsed to {type(doc).__name__}, not a mapping\n")
    sys.exit(1)

missing = [k for k in ("model_list", "guardrails", "litellm_settings", "general_settings") if k not in doc]
if missing:
    sys.stderr.write(f"error: {path} parsed but is missing {missing}\n")
    sys.exit(1)

names = [m.get("model_name") for m in doc["model_list"]]
if "local" not in names:
    sys.stderr.write(f"error: {path} has no 'local' model entry (found {names})\n")
    sys.exit(1)

# A stray edit marker is the specific corruption that reached the proxy: an
# assistant response pasted into the generator rather than into its target
# file. It parses as a comment-free line at column 0 and breaks the mapping,
# but checking for it directly names the cause rather than the symptom.
with open(path) as fh:
    for lineno, line in enumerate(fh, 1):
        if line.startswith(("</source>", "<source>", "<<<<<<<", "=======", ">>>>>>>")):
            sys.stderr.write(
                f"error: {path} line {lineno} contains an edit marker: {line.rstrip()!r}\n"
            )
            sys.exit(1)

print(f"ok: {path} parses; models {names}")
PY
  then
    exit 1
  fi
fi

printf 'export LITELLM_MASTER_KEY=%s\n' "$master_key" > "$key_out"

printf 'wrote %s\n  model:     %s\n  api_base:  %s\n  guardrail: %s v%s\n' \
  "$out" "$model" "$api_base" "$guardrail_id" "$guardrail_version"

if [ "$kb_route" = "1" ]; then
  printf '  grounded:  local-grounded -> kb %s\n' "$kb_id"
else
  printf '  grounded:  omitted (GROUNDED_ROUTE=0, or no kb id)\n'
fi

printf 'wrote %s\n' "$key_out"
