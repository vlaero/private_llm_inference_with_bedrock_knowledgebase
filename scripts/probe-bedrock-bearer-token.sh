#!/usr/bin/env bash
#
# Print bedrock_bearer_token's source and behaviour, using the image's own
# interpreter.
#
# WHY THIS RUNS IN A CONTAINER RATHER THAN ON THE HOST
#
# The obvious form was tried first, on the workstation:
#
#   python3 -c "from litellm.llms.bedrock.base_aws_llm import \
#     bedrock_bearer_token as b; print(repr(b('unused')))"
#
# and it failed with
#
#   ImportError: cannot import name 'bedrock_bearer_token' from
#   'litellm.llms.bedrock.base_aws_llm'
#   (/venv/lib/python3.12/site-packages/litellm/llms/bedrock/base_aws_llm.py)
#
# That path is the whole story. The running image installs to /app/.venv under
# python3.13, and its bedrock_guardrails.py imports the symbol explicitly:
#
#   59  from litellm.llms.bedrock.base_aws_llm import (
#         BaseAWSLLM, bedrock_bearer_token, run_aws_signing)
#
# So the symbol exists in the image and does not exist in the workstation venv,
# which is python3.12 and a different build. The probe was asking the wrong
# installation a question about the image, and the ImportError says nothing
# about the deployment.
#
# Anything inspecting litellm internals has to run against the image's own
# interpreter. This script does, and it prints the version and install path
# FIRST so a mismatch is visible before any result is read.
#
# WHAT THE RESULT DECIDES
#
# The observation that started this: the DEBUG log showed
#
#   Authorization: Be****ed
#
# LiteLLM masks a header value as first-2 + "****" + last-2. "Bearer unused"
# masks to exactly that; "AWS4-HMAC-SHA256 ..." would mask as "AW****xx". The
# generated config sets api_key: "unused" on every model entry, and the
# guardrail hook reads request_data["api_key"], so the leading hypothesis is
# that a model's vLLM api_key is being sent to Bedrock as a bearer token.
#
# _prepare_request branches on it:
#
#   aws_bearer_token = bedrock_bearer_token(api_key)
#   if aws_bearer_token is not None:
#       headers["Authorization"] = f"Bearer {aws_bearer_token}"
#       ... no SigV4Auth call at all ...
#
# WHAT IT ACCEPTED, AND THE FIX IT IMPLIES
#
#   def bedrock_bearer_token(api_key):
#       token = api_key if api_key is not None else \
#               get_secret_str("AWS_BEARER_TOKEN_BEDROCK")
#       return token or None
#
# Any non-empty string is a bearer token; only '' and None are not. 'unused'
# came back 'unused' and '' came back None, which is the whole bug: the
# generated config carried api_key: "unused" because the openai/ provider wants
# a key and vLLM ignores it, and the guardrail hook therefore sent
#
#   Authorization: Bearer unused
#
# to bedrock-runtime on every post_call.
#
# The model entries now carry api_key: "", AND OPENAI_API_KEY is set on the
# task definition. Both are required, which the first attempt proved.
#
# Empty alone is not enough: the OpenAI SDK treats a FALSY api_key as unset and
# falls back to that environment variable, so with api_key: "" and no
# OPENAI_API_KEY every request failed with
#
#   AuthenticationError: The api_key client option must be set either by
#   passing api_key to the client or by setting the OPENAI_API_KEY environment
#   variable
#
# measured with scripts/verify-guardrail.sh. The split is deliberate:
# litellm_params.api_key is read by the guardrail hook (which needs it falsy),
# OPENAI_API_KEY is read by the SDK (which needs it truthy).
#
# Re-run this after any change to the model entries. 'unused' -> 'unused' means
# the placeholder has been restored and post_call will fail again.
#
# WHERE TO RUN IT
#
# Anywhere with podman or docker. It pulls nothing new if the image is already
# present locally.
#
# ENVIRONMENT
#
#   LITELLM_IMAGE   image reference. Default ghcr.io/berriai/litellm:main-stable,
#                   which matches the litellm_image_tag root default. Set it to
#                   whatever the deployed task is actually running if that has
#                   been pinned -- the answer is a property of the build.
set -euo pipefail

image="${LITELLM_IMAGE:-ghcr.io/berriai/litellm:main-stable}"

if command -v podman >/dev/null 2>&1; then
  runtime=podman
elif command -v docker >/dev/null 2>&1; then
  runtime=docker
else
  printf 'error: neither podman nor docker is on PATH.\n' >&2
  exit 1
fi

printf 'image:  %s\n' "$image"
printf 'runtime: %s\n\n' "$runtime"

# -i is required: the heredoc is the interpreter's stdin. Without it podman
# does not attach stdin and python3 - reads EOF and exits silently, which
# looks like "the probe printed nothing" rather than "stdin was not attached".
#
# The venv interpreter is used explicitly. `--entrypoint python3` would resolve
# through PATH and can land on a system python that does not have litellm on
# sys.path.
exec "$runtime" run --rm -i --entrypoint sh "$image" -c '
PYTHON=/app/.venv/bin/python3
if [ ! -x "$PYTHON" ]; then
  PYTHON=$(command -v python3) || {
    echo "no python3 found in this image" >&2
    exit 1
  }
fi
exec "$PYTHON" -
' <<'PY'
import inspect
import os

try:
    import litellm
except Exception as exc:  # noqa: BLE001 - any failure here is the finding
    raise SystemExit(f"cannot import litellm in this image: {exc!r}")

print("litellm version:", getattr(litellm, "__version__", "unknown"))
print("litellm path:   ", os.path.dirname(litellm.__file__))
print("python:         ", os.sys.version.split()[0])
print()

try:
    from litellm.llms.bedrock.base_aws_llm import bedrock_bearer_token
except ImportError as exc:
    raise SystemExit(
        "bedrock_bearer_token is not importable from "
        "litellm.llms.bedrock.base_aws_llm in THIS image either:\n"
        f"  {exc}\n\n"
        "Then the import at line 59 of bedrock_guardrails.py cannot resolve,\n"
        "and the proxy could not have started. Check that LITELLM_IMAGE is\n"
        "the build the task is actually running."
    )

print("=== bedrock_bearer_token source ===")
print(inspect.getsource(bedrock_bearer_token))

print("=== behaviour ===")
cases = (
    ("model-entry api_key", "unused"),
    ("empty string", ""),
    ("whitespace only", "   "),
    ("None", None),
    ("AWS API-key shape", "ABSKQmVkcm9ja0FQSUtleS16cHp6aWRkaTlwd2c="),
)
for label, value in cases:
    try:
        result = bedrock_bearer_token(value)
    except Exception as exc:  # noqa: BLE001 - report, do not mask
        result = f"raised {exc!r}"
    print(f"  {label:20} {value!r:52} -> {result!r}")

print()
print("=== reading ===")
unused = None
try:
    unused = bedrock_bearer_token("unused")
except Exception:
    pass
if unused == "unused":
    print(
        "  'unused' passed through unchanged, so every guardrail call on a\n"
        "  model entry carrying api_key is sent as 'Authorization: Bearer\n"
        "  unused'. Bedrock rejects that with 403 and no message, which is\n"
        "  the shape _parse_bedrock_guardrail_error_response cannot render."
    )
elif unused is None:
    print(
        "  'unused' was rejected, so the bearer branch was NOT taken for it.\n"
        "  The Be****ed header is then something else, and the api_key theory\n"
        "  is wrong. Print the empty-string result above: if that is also\n"
        "  None, the function validates shape and the search restarts."
    )
else:
    print(
        "  'unused' produced a token that is neither the input nor None.\n"
        "  Read the source above before drawing any conclusion."
    )
PY
