#!/usr/bin/env bash
#
# Which SigV4 service name does ApplyGuardrail require, and what does AWS
# return when it is wrong?
#
# WHY THIS EXISTS
#
# This probe was written while the proxy's post_call hook was failing on every
# benign request with
#
#   {"error":{"message":"Bedrock guardrail request failed",
#             "type":"permission_error","code":"403"}}
#
# That text is _parse_bedrock_guardrail_error_response's fallback, reached only
# when the response body yields no usable `message`. IAM, output_scope and
# client-side raising had all been eliminated, which left the question this
# script was built to answer: is the request being signed for the wrong
# service?
#
# It was not. The cause turned out to be the model entry's api_key, not the
# signature -- see "WHAT THE RESULT MEANS" below, which is where the
# elimination lands. The script is kept because the credential-scope pairing is
# a property of the API rather than of this deployment, so it is the test to
# repeat if the host or the signing code ever changes.
#
# The credential scope service for Bedrock is `bedrock`, NOT `bedrock-runtime`,
# even though the host is bedrock-runtime.<region>.amazonaws.com. botocore gets
# that right from the service model's signingName; a hand-rolled signer built
# from the endpoint's service name would get it wrong. This tests both against
# the same URL and body.
#
# WHAT THE RESULT MEANS
#
#   200 for `bedrock`            the URL, the body shape and the caller's
#                                credentials are all correct.
#   403 for `bedrock-runtime`    expected, AND the body carries an explicit
#                                message. So a wrong service name produces a
#                                403 *with* a message, where LiteLLM's failure
#                                has none -- they are different errors, and
#                                re-signing is not the fix.
#
# WHERE TO RUN IT
#
# Anywhere with credentials holding bedrock:ApplyGuardrail. A workstation is
# fine, and is where the run that settled this was made -- against SSO
# credentials, not the task role.
#
# An earlier version of this note required ECS Exec, on the theory that the
# task role and the bedrock-runtime interface endpoint were part of what was
# being tested. Neither is. The SigV4 credential-scope service name is a
# property of the API, so the 200/403 pair is identical whichever identity
# signs and whichever route the request takes. Requiring a shell in the task
# made the probe look harder to repeat than it is.
#
# The task role's own access is a separate question and is already answered:
# a boto3 apply_guardrail(source=OUTPUT) from inside the task returns
# action=NONE. That is what rules IAM out, and this probe does not repeat it.
#
#   GUARDRAIL_ID=2zpziddi9pwg GUARDRAIL_VERSION=1 ./probe-guardrail-signing.sh
set -euo pipefail

: "${GUARDRAIL_ID:?export GUARDRAIL_ID=<guardrail id> first}"
: "${GUARDRAIL_VERSION:?export GUARDRAIL_VERSION=<version> first}"

if [ -z "${AWS_REGION:-}" ]; then
  AWS_REGION="${AWS_DEFAULT_REGION:-}"
fi
if [ -z "${AWS_REGION:-}" ]; then
  printf 'error: AWS_REGION is unset and AWS_DEFAULT_REGION is empty.\n' >&2
  printf '       export AWS_REGION=<region>\n' >&2
  exit 1
fi

export AWS_REGION GUARDRAIL_ID GUARDRAIL_VERSION

python3 - <<'PY'
import json
import os
import urllib.error
import urllib.request

import botocore.session
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest

region = os.environ["AWS_REGION"]
gid = os.environ["GUARDRAIL_ID"]
gver = os.environ["GUARDRAIL_VERSION"]

url = (
    f"https://bedrock-runtime.{region}.amazonaws.com"
    f"/guardrail/{gid}/version/{gver}/apply"
)

# The body LiteLLM was observed sending, from the DEBUG log:
#   {'source': 'OUTPUT', 'content': ({'text': {'text': ...}},)}
# A tuple serialises to a JSON array, so this is the same request.
body = json.dumps({
    "source": "OUTPUT",
    "content": [{"text": {"text": "The ZX-9000 gateway supports 48 sessions."}}],
})

creds = botocore.session.get_session().get_credentials()
print("credential method:", getattr(creds, "method", None))
print("url:              ", url)
print()

for service in ("bedrock", "bedrock-runtime"):
    req = AWSRequest(
        method="POST",
        url=url,
        data=body,
        headers={"Content-Type": "application/json"},
    )
    SigV4Auth(creds, service, region).add_auth(req)

    request = urllib.request.Request(
        url, data=body.encode(), method="POST", headers=dict(req.headers)
    )
    try:
        with urllib.request.urlopen(request, timeout=15) as resp:
            print(f"{service:16} {resp.status} {resp.read()[:160]!r}")
    except urllib.error.HTTPError as exc:
        print(
            f"{service:16} {exc.code} "
            f"type={exc.headers.get('x-amzn-ErrorType')!r} "
            f"body={exc.read()[:240]!r}"
        )
PY
