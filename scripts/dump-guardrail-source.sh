#!/usr/bin/env bash
#
# Dump the running image's guardrail request-building and error-parsing code.
#
# WHY THIS EXISTS
#
# The post_call hook fails with a 403 that LiteLLM renders as the generic
# "Bedrock guardrail request failed". Three explanations have been eliminated
# by measurement:
#
#   IAM            a boto3 apply_guardrail(source=OUTPUT) under the task role
#                  returns action=NONE.
#   output_scope   the same call with and without it returns NONE; the service
#                  does not require it.
#   signing scope  scripts/probe-guardrail-signing.sh sends the same URL and
#                  body under both service names: `bedrock` gives 200,
#                  `bedrock-runtime` gives 403 WITH an explicit message.
#                  LiteLLM's 403 carries no message, so those are different
#                  errors and the signing name is not the cause.
#
# That last result is what makes reading the source the next step rather than
# optional. A fourth guess from outside has already cost several rounds; one
# sed inside the container costs a command.
#
# WHAT IT PRINTS
#
#   - every candidate module path, so the line numbers can be checked against
#     the file actually shipped in the image
#   - every line that touches auth or transport, which is where the hand-rolled
#     SigV4 and the client call live
#   - source windows around every line that mentions the request send, the
#     credential/header construction, or the generic error string
#
# Those windows are computed from the needles rather than hardcoded. An
# earlier version pinned two fixed ranges, guessed from an older image, and
# both landed on the wrong code: one on the chunking/retry layer, the other on
# InvokeGuardrailChecks. Line numbers move between releases; the identifiers
# do not.
#
# WHAT THE FIRST RUN ESTABLISHED
#
#   line 1071   SigV4Auth(credentials, "bedrock", aws_region_name)
#               -- the service name is already correct. scripts/
#               probe-guardrail-signing.sh tested for `bedrock-runtime` here
#               and that is NOT what this image does.
#   line 1057   headers["Authorization"] = f"Bearer {aws_bearer_token}"
#               -- an api-key path exists immediately above the SigV4 one, so
#               the two are alternatives. The observed DEBUG header masked as
#               `Be****ed`, which fits `Bearer ...` and does not fit
#               `AWS4-HMAC-SHA256` (that masks as `AW****xx`).
#
# So the question is no longer "is the signature wrong" but "which branch ran,
# and why did it take the bearer path". That is answered by the code around
# 1020-1100, which is what the enlarged window below prints.
#
# WHAT THE SECOND RUN SHOWED, AND THE HYPOTHESIS IT LEAVES
#
# _prepare_request branches on bedrock_bearer_token:
#
#   aws_bearer_token = bedrock_bearer_token(api_key)
#   if aws_bearer_token is not None:
#       headers["Authorization"] = f"Bearer {aws_bearer_token}"
#       ... AWSRequest, and NO SigV4Auth call at all ...
#   else:
#       SigV4Auth(credentials, "bedrock", aws_region_name).add_auth(request)
#
# The observed masked header was `Be****ed`. "Bearer unused" masks to exactly
# that under LiteLLM's first-2 / last-2 masking: "Be", then "ed" from
# "unused". The generated config sets `api_key: "unused"` on each model entry,
# because the openai/ provider path requires some value and vLLM ignores it.
#
# That makes the leading hypothesis concrete rather than speculative: the
# post_call hook is handed the deployment's api_key, passes it to
# bedrock_bearer_token, and sends `Authorization: Bearer unused` to Bedrock,
# which rejects it with 403 and no message body -- the exact shape
# _parse_bedrock_guardrail_error_response cannot render.
#
# It would also explain the pre_call asymmetry, which nothing else has so far.
# pre_call runs before the deployment's api_key is attached to the request, so
# it takes the SigV4 branch and succeeds. post_call runs after the response, by
# which point api_key is in optional_params, so it takes the bearer branch and
# fails. That is a hypothesis about ordering, not a measurement.
#
# WHAT THE THIRD RUN CONFIRMED
#
# The masking arithmetic settles the "which branch ran" question. LiteLLM masks
# a header VALUE as first-2 + "****" + last-2, so `Be****ed` is not "unused"
# masked (that would be `un****ed`) -- it is the whole header value
#
#   "Bearer unused"
#    ^^         ^^
#
# masked. So the Authorization header sent to Bedrock was literally
#
#   Authorization: Bearer unused
#
# where "unused" is the api_key from the generated config's model entries:
#
#   litellm_params:
#     api_key: "unused"     # required by the openai/ provider, ignored by vLLM
#
# And the third run shows where that value reaches the signer:
#
#   1157  api_key: str | None = None            <- make_bedrock_api_request
#   1167  if request_data.get("api_key") is not None:
#   1168      api_key = request_data["api_key"] <- pulled from the request data
#   1208  credentials, aws_region_name = await run_aws_signing(
#             self._load_credentials, api_key=api_key)
#
# so the deployment's api_key is threaded from request_data through the guardrail
# hook and into _prepare_request, where line 1050 turns any non-None value into
# a bearer token and line 1053 sends it. Bedrock rejects `Bearer unused` with
# 403 and an empty body -- precisely the shape
# _parse_bedrock_guardrail_error_response cannot render, which is why the
# message has never named anything.
#
# THE FOURTH RUN: WHERE api_key COMES FROM
#
# `grep -n 'bedrock_bearer_token'` locates the calls but not the definition:
#
#   59    from litellm.llms.bedrock.base_aws_llm import (
#           BaseAWSLLM, bedrock_bearer_token, run_aws_signing)
#   1006  _load_credentials tests it before resolving credentials
#   1050  _prepare_request tests it to choose the branch
#
# So it lives in base_aws_llm, not here, and its acceptance rules are still
# unseen -- that is the one open question below.
#
# `sed -n '1150,1215p'` shows where the value enters make_bedrock_api_request:
#
#   api_key: str | None = None
#   if request_data:
#       ...
#       if request_data.get("api_key") is not None:
#           api_key = request_data["api_key"]
#
# request_data is the proxy request body, and its own parameter comment reads
# "mutable-ok: proxy request body dict, mutated by the logging helper". That
# comment is the likely explanation for the asymmetry: the dict is mutated
# during the call, so pre_call reads it before the deployment's litellm_params
# are merged in and post_call reads it after. pre_call sees api_key=None and
# signs with SigV4; post_call sees "unused" and sends `Bearer unused`.
#
# Still an inference. Three earlier ones in this file died the same way, and
# "the helper mutates the dict" is a claim made by a type annotation comment
# rather than observed.
#
# `sed -n '2145,2175p'` is a DIFFERENT endpoint -- the resource-less,
# detect-only InvokeGuardrailChecks, reached only when `checks` is configured.
# It reads request_data["api_key"] the same way, so it carries the same defect,
# but it is not the path this deployment takes.
#
# THE QUESTION THAT DECIDED THE FIX, ANSWERED
#
# scripts/probe-bedrock-bearer-token.sh printed the function and called it with
# five inputs:
#
#   def bedrock_bearer_token(api_key):
#       token = api_key if api_key is not None else \
#               get_secret_str("AWS_BEARER_TOKEN_BEDROCK")
#       return token or None
#
# Any non-empty string is returned unchanged; only '' and None are not.
# 'unused' came back 'unused', '' came back None. So this was the "anything
# truthy" branch rather than the AWS API-key shape, and the analysis above was
# correct.
#
# THE FIFTH RUN: THE PROBE WAS RUN IN THE WRONG PLACE
#
# The command above was tried on the workstation and failed with
#
#   ImportError: cannot import name 'bedrock_bearer_token' from
#   'litellm.llms.bedrock.base_aws_llm'
#   (/venv/lib/python3.12/site-packages/litellm/llms/bedrock/base_aws_llm.py)
#
# The path is the giveaway. The running image is /app/.venv under python3.13
# and its bedrock_guardrails.py imports the symbol at line 59, so the symbol
# exists THERE. The workstation venv is python3.12 with a different, older
# litellm, so the probe asked the wrong installation a question about the
# image and the ImportError says nothing about the deployment.
#
# scripts/probe-bedrock-bearer-token.sh replaces it. That script runs
# --entrypoint against the image itself, prints the version and install path
# before any result so a mismatch is obvious, then prints
# inspect.getsource(bedrock_bearer_token) and calls it with five inputs.
#
# b('unused') == 'unused' and b('') is None is the result that confirms the
# first branch and makes the fix below the right shape. Anything else
# invalidates the analysis and the search restarts.
#
# THE FIX, APPLIED
#
# The model entries carry `api_key: ""` and the task definition sets
# OPENAI_API_KEY. Both are required, which the first attempt proved the hard
# way: empty alone broke every request with
#
#   AuthenticationError: The api_key client option must be set either by
#   passing api_key to the client or by setting the OPENAI_API_KEY
#   environment variable
#
# because the OpenAI SDK treats a falsy api_key as unset and falls back to that
# variable. The split is deliberate -- litellm_params.api_key is read by the
# guardrail hook (needs falsy), OPENAI_API_KEY by the SDK (needs truthy) -- and
# collapsing them back into one non-empty value is `Bearer unused` again.
#
# Verified in the two stages this note originally proposed, in that order:
# verify-guardrail.sh for the request path, then PRE_CALL_ONLY=0 with
# verify-guardrail-output.sh SECTIONS=13 for the response path. Both pass.
#
# Kept rather than trimmed because this header is the record of how a wrong
# answer survived four rounds of elimination, which is worth more than a tidy
# file.
#
# WHERE TO RUN IT
#
# The module exists only inside the image. Two ways to reach it, and both have
# a trap worth knowing.
#
# 1. Inside the running task via ECS Exec. This is the copy that matters: the
#    deployed task IS the image that is failing, whereas a locally pulled tag
#    may have moved.
#
#      /tmp/dump-guardrail-source.sh
#
# 2. Extracted from a local image with podman or docker. Convenient, but do
#    not guess the interpreter version and do not trust the exit status of a
#    redirect:
#
#      podman run --rm --entrypoint sh <image> -c \
#        'D=$(python3 -c "import litellm,os;print(os.path.dirname(litellm.__file__))");
#         cat "$(find "$D" -name bedrock_guardrails.py | head -1)"' \
#        > /tmp/bedrock_guardrails.py
#
#    The earlier instructions ran `podman run ... > file` with 2>/dev/null.
#    The shell creates the redirect target BEFORE the command runs, so a
#    failing `cat` still produced a 0-byte file; this script then reported
#    "lines: 0" and exited 0, which reads as "the module has no content"
#    rather than "the extraction failed". It now refuses an empty file and
#    says why, and discovery walks the site-packages parents rather than
#    naming python3.13.
#
# LITELLM_GUARDRAIL_GLOB skips discovery and reads one exact path.
# LITELLM_ROOTS is a colon-separated list of directories to walk.
#
#   ./dump-guardrail-source.sh
#
# OUTPUT IS BOUNDED, ON PURPOSE.
#
# Seven needle patterns at 45 lines each is several hundred lines of report,
# which is more than a terminal scroll buffer holds. The first run of this
# script on this deployment produced exactly that and the output was lost to
# truncation, which costs another round trip to recover.
#
# So the full report is now written to a file and only a bounded preview goes
# to the console:
#
#   LITELLM_OUT   path for the full report
#                 (default /tmp/guardrail-source-report.txt)
#
# And when the interesting region is already known -- which it is, after the
# first run: the Bearer branch is at 1057 and the SigV4Auth call at 1071 --
# ask for just that range, which prints nothing else:
#
#   LITELLM_LINES=1020:1100 ./dump-guardrail-source.sh
set -euo pipefail

python3 - <<'PY'
import glob
import os


def find_modules():
    """Locate bedrock_guardrails.py without assuming a Python version.

    An earlier version hardcoded /app/.venv/lib/python3.13/... and the whole
    script reported "lines: 0" when the image shipped a different Python --
    or when a local extract had failed and left an empty file. Both are
    indistinguishable from "the module moved": nothing is printed and the
    exit status is 0.
    """
    explicit = os.environ.get("LITELLM_GUARDRAIL_GLOB")
    if explicit:
        return sorted(glob.glob(explicit, recursive=True))

    roots = [r for r in os.environ.get("LITELLM_ROOTS", "").split(":") if r]
    if not roots:
        roots = ["/app/.venv/lib", "/usr/local/lib", "/usr/lib"]

    found = []
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dirpath, _dirnames, filenames in os.walk(root):
            if "bedrock_guardrails.py" in filenames:
                found.append(os.path.join(dirpath, "bedrock_guardrails.py"))
    return sorted(set(found))


matches = find_modules()

if not matches:
    explicit = os.environ.get("LITELLM_GUARDRAIL_GLOB")
    if explicit:
        # A path WAS supplied and did not resolve. Reporting the LITELLM_ROOTS
        # defaults here describes a search that was never run, which is how a
        # typo -- or an assignment that was never exported -- reads as "the
        # module is missing from the image".
        raise SystemExit(
            f"LITELLM_GUARDRAIL_GLOB did not match anything: {explicit!r}\n"
            "Check it exists in this shell:\n"
            f"  ls -l {explicit}\n"
            "A variable set on its own line is a shell variable, not an\n"
            "exported one, and this script (a separate process) cannot see it.\n"
            "Either export it, or put the assignment on the same line:\n"
            "  export LITELLM_GUARDRAIL_GLOB=/tmp/bedrock_guardrails.py\n"
            "  LITELLM_GUARDRAIL_GLOB=/tmp/bedrock_guardrails.py ./dump-guardrail-source.sh"
        )

    searched = os.environ.get("LITELLM_ROOTS") or "/app/.venv/lib:/usr/local/lib:/usr/lib"
    raise SystemExit(
        "no bedrock_guardrails.py found under: " + searched + "\n"
        "Pass the module path directly:\n"
        "  LITELLM_GUARDRAIL_GLOB=/tmp/bedrock_guardrails.py ./dump-guardrail-source.sh\n"
        "or the directory to walk:\n"
        "  LITELLM_ROOTS=/tmp/litellm ./dump-guardrail-source.sh"
    )

print("candidate modules:")
for m in matches:
    print("  ", m)

src = next((m for m in matches if "test" not in m), matches[0])
print("\nreading:", src)

with open(src) as fh:
    lines = fh.read().splitlines()
print("lines:   ", len(lines))

if not lines:
    raise SystemExit(
        f"{src} is empty.\n"
        "A file that exists but contains nothing is what a failed\n"
        "`podman run ... > file` leaves behind: the shell creates the\n"
        "redirect target before the command runs, so a container exit does\n"
        "not prevent the 0-byte file. Re-run the extraction WITHOUT\n"
        "2>/dev/null to see the real error, and use\n"
        "  find \"$(python3 -c 'import litellm,os;print(os.path.dirname(litellm.__file__))')\" \\\n"
        "    -name bedrock_guardrails.py\n"
        "inside the image to confirm the path exists before redirecting."
    )

# Explicit-range mode.
#
# Prints only the requested lines and exits. This exists because the full
# report is several hundred lines and does not survive a terminal scroll
# buffer: the region that matters is already known from line numbers, so
# asking for a second dump of everything is a waste.
explicit_range = os.environ.get("LITELLM_LINES", "").strip()
if explicit_range:
    try:
        lo_s, hi_s = explicit_range.split(":", 1)
        lo, hi = int(lo_s), int(hi_s)
    except ValueError:
        raise SystemExit(
            f"LITELLM_LINES must be LO:HI in line numbers, got {explicit_range!r}"
        )
    lo = max(1, lo)
    hi = min(len(lines), hi)
    print(f"\n===== lines {lo}-{hi} (LITELLM_LINES) =====")
    for i in range(lo - 1, hi):
        print(f"{i + 1:5d} {lines[i]}")
    raise SystemExit(0)

# Every line touching auth or transport. This is the part that answers
# "which service name is signed" and "what is the response handed to" without
# needing to know where in the file those happen.
needles = (
    "Authorization",
    "AWS4-HMAC",
    "SigV4",
    "service_name",
    "Bearer",
    "bearer_token",
    ".post(",
    "httpx",
    # The bearer-vs-SigV4 decision, and what feeds it. These are what turn
    # "some branch ran" into "the api_key from the deployment reached a
    # function that treated it as a bearer token".
    "api_key",
    "bedrock_bearer_token",
    "_prepare_request",
)

print("\n=== auth / transport lines ===")
for i, line in enumerate(lines, 1):
    if any(n in line for n in needles):
        print(f"{i:5d} {line}")

# Windows computed from the needles, not hardcoded ranges.
#
# Two fixed ranges were tried first and both missed: (1370, 1470) is the
# chunking/retry layer and (2300, 2385) is InvokeGuardrailChecks. Neither
# contains the HTTP send or the error parser. Deriving the windows from the
# identifiers means the scan survives a version bump that moves every line.
window_patterns = (
    "_parse_bedrock_guardrail_error_response",
    "Bedrock guardrail request failed",
    "apply_guardrail",
    "aws_bearer_token",
    "SigV4Auth",
    "def _post_apply_guardrail_content",
    "def _get_bedrock_guardrail_response_status",
    # The bearer decision itself, its definition, and the callers that supply
    # api_key to it.
    "bedrock_bearer_token",
    "def _prepare_request",
    "make_bedrock_api_request",
    # Where api_key is sourced from and where credentials are resolved. The
    # third run showed the value arriving via request_data at 1167-1168, so
    # these two windows are what turn "it came from somewhere" into "it came
    # from here, and this is what accepted it".
    "def _load_credentials",
    'request_data.get("api_key")',
)

centres = set()
for i, line in enumerate(lines, 1):
    if any(p in line for p in window_patterns):
        centres.add(i)

if not centres:
    print("\n(no window needles matched -- paste the auth/transport scan above)")

WINDOW = 22
spans = []
for centre in sorted(centres):
    lo = max(1, centre - WINDOW)
    hi = min(len(lines), centre + WINDOW)
    if spans and lo <= spans[-1][1] + 1:
        spans[-1] = (spans[-1][0], max(spans[-1][1], hi))
    else:
        spans.append((lo, hi))

# The full report goes to a file; only a bounded preview reaches the console.
# See the header note about truncation.
out_path = os.environ.get("LITELLM_OUT", "/tmp/guardrail-source-report.txt")

total = 0
with open(out_path, "w") as fh:
    for lo, hi in spans:
        fh.write(f"\n===== lines {lo}-{hi} =====\n")
        for i in range(lo - 1, hi):
            fh.write(f"{i + 1:5d} {lines[i]}\n")
            total += 1

print(f"\nfull report: {total} line(s) across {len(spans)} window(s)")
print(f"  less {out_path}")
print(f"  or one range:  LITELLM_LINES=LO:HI ./dump-guardrail-source.sh")

PREVIEW = 60
shown = 0
for lo, hi in spans:
    if shown >= PREVIEW:
        break
    print(f"\n===== lines {lo}-{hi} (preview) =====")
    for i in range(lo - 1, hi):
        if shown >= PREVIEW:
            print("  ... truncated; see the file above")
            break
        print(f"{i + 1:5d} {lines[i]}")
        shown += 1
PY
