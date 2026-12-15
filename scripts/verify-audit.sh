#!/usr/bin/env bash
#
# Prove the audit callback writes to Firehose.
#
# ONE thing this settles, which reading the code cannot:
#
#   A record reaches S3. The callback is a LiteLLM success hook, and hooks
#   that are dispatched as background tasks fail invisibly -- the request
#   succeeds, the log line is at most a warning, and the bucket stays empty.
#   Only a round trip through Firehose proves the write happens.
#
# It deliberately does NOT answer whether a delivery failure propagates to the
# caller, because forcing one makes every concurrent request fail and needs
# IAM surgery that must be undone. That is scripts/verify-audit-blocking.sh's
# job, and it has been run: the request returned HTTP 200 with an explicit
# Deny on firehose:PutRecord in place, so "blocking" does not fail the
# request. LiteLLM dispatches success callbacks as background tasks, so the
# callback's re-raise is discarded before it can reach the caller.
#
# An earlier revision of this header said it would "establish whether
# AUDIT_WRITE_MODE=blocking actually blocks" and then, two paragraphs later,
# that it could not. A title promising a measurement the body declines to make
# is resolved by the reader trusting whichever half they read first.
#
# Firehose buffers for buffer_interval_seconds before flushing, so the check
# waits longer than that. The module default is 60 and WAIT_SECONDS defaults
# to 120 -- two buffer intervals, which is the margin that makes a flush likely
# to have happened by the time this lists objects.
#
# If buffer_interval_seconds was raised, raise WAIT_SECONDS to match, or this
# inspects a stream that has not flushed yet and reports FAIL on a healthy
# deployment.
#
# An earlier revision of this note advised setting the interval to 60 "for the
# duration" and then observed that it already was 60. That reads as an
# instruction while being a statement, which is the kind of sentence a reader
# skips because it appears to say nothing needs doing.
#
# WHERE TO RUN IT
#
# From inside the VPC, with the proxy serving. The ALB is internal, so a
# laptop cannot reach it even though the name resolves to a private address.
#
# ENVIRONMENT
#
# Every value this script needs can be supplied directly, so it runs in a
# CloudShell VPC session with no checkout and no Terraform state:
#
#   LITELLM_MASTER_KEY   required. Written by scripts/write-litellm-config.sh
#                        to litellm-master-key.env; copy the line over.
#   ALB                  the internal ALB DNS name. Falls back to
#                        `tofu output -raw litellm_alb_dns_name` only when
#                        that succeeds.
#   AUDIT_BUCKET         the audit-log bucket name. Falls back to
#                        `tofu output -raw audit_log_bucket_id`.
#   AWS_REGION           region for the S3 calls. Falls back to
#                        TF_VAR_aws_region, then to ap-southeast-2.
#                        SET IT EXPLICITLY. The final fallback is a hardcoded
#                        region that is almost certainly not your deployment's,
#                        and a mismatch reports as "no objects under records/"
#                        rather than as a region error -- the bucket listing
#                        succeeds and returns nothing.
#   WAIT_SECONDS         overrides the 120 s Firehose flush wait.
#
# All three sets of values are root outputs, so from a checkout:
#
#   export LITELLM_MASTER_KEY="$(sed -n 's/^export LITELLM_MASTER_KEY=//p' litellm-master-key.env)"
#   export ALB="$(tofu output -raw litellm_alb_dns_name)"
#   export AUDIT_BUCKET="$(tofu output -raw audit_log_bucket_id)"
#   export AWS_REGION="$(tofu output -raw aws_region 2>/dev/null || echo ap-southeast-2)"
#
# Each fallback is attempted only if the variable is unset, so an explicit
# value always wins and the script never needs Terraform at all.
set -euo pipefail

: "${LITELLM_MASTER_KEY:?source litellm-master-key.env first}"

if ! command -v jq >/dev/null 2>&1; then
  printf 'error: jq is required\n' >&2
  exit 1
fi

# Resolve a value from Terraform state only if the caller did not supply it.
#
# The previous form used `: "${TF_VAR_aws_region:?...}"` as a proxy for "is
# there a checkout here", which is wrong twice over: it demanded a variable
# unrelated to the value being fetched, and it left the other two bare, so
# with `set -euo pipefail` an unavailable `tofu` aborted the script with a
# Terraform error that named none of the variables below.
#
# resolve_from_tofu OUTPUT_NAME FRIENDLY_VARIABLE
resolve_from_tofu() {
  local output_name="$1" var_name="$2"
  if ! command -v tofu >/dev/null 2>&1; then
    printf 'error: %s is unset and tofu is not installed.\n' "$var_name" >&2
    return 1
  fi
  local value
  value="$(tofu output -raw "$output_name" 2>/dev/null || true)"
  if [ -z "$value" ]; then
    printf 'error: %s is unset and `tofu output -raw %s` returned nothing.\n' \
      "$var_name" "$output_name" >&2
    return 1
  fi
  printf '%s' "$value"
}

alb="${ALB:-}"
if [ -z "$alb" ]; then
  alb="$(resolve_from_tofu litellm_alb_dns_name ALB)" || {
    cat >&2 <<'MSG'
       Supply it directly. The ALB is internal, so the name only resolves from
       inside the VPC:

         export ALB="$(tofu output -raw litellm_alb_dns_name)"

       or paste the name from the console's load balancer list.
MSG
    exit 1
  }
fi

bucket="${AUDIT_BUCKET:-}"
if [ -z "$bucket" ]; then
  bucket="$(resolve_from_tofu audit_log_bucket_id AUDIT_BUCKET)" || {
    cat >&2 <<'MSG'
       Supply it directly:

         export AUDIT_BUCKET="$(tofu output -raw audit_log_bucket_id)"

       or read it from the Firehose delivery stream's destination in the
       console. It is the bucket the audit-log module created, named
       <project>-<environment>-audit-<region>-<hash>.
MSG
    exit 1
  }
fi

# AWS_REGION first, because that is the variable the AWS CLI itself reads and
# so the one a session is most likely to have.
#
# TF_VAR_aws_region is a second choice, and it is a trap rather than a
# convenience:
#
#   - `tofu apply` does NOT export it. TF_VAR_* exists to pass inputs INTO
#     Terraform, never out of it.
#   - If you happened to export it earlier in the same shell for an apply, the
#     script picks it up -- so it works in that shell and fails in a fresh one,
#     which reads as flakiness rather than as configuration.
#   - If it is set to the EMPTY STRING, the chain resolves the region to empty
#     and the CLI rejects the flag outright:
#
#         aws: error: argument --region: expected one argument
#
#     which points at the CLI invocation rather than at the variable.
#
# The final fallback is hardcoded and is almost certainly not your
# deployment's region. Set AWS_REGION and none of the above applies.
region="${AWS_REGION:-${TF_VAR_aws_region:-ap-southeast-2}}"
wait_seconds="${WAIT_SECONDS:-120}"

# Unique enough to find in the delivered object and to survive being echoed
# verbatim by the model. The prompt asks for an exact reply, which a small
# max_tokens will not always honour for a reasoning model -- so the marker is
# also present in the PROMPT, which is what the audit record carries
# regardless of what the model returns.
marker="audit-probe-$(date -u +%Y%m%dT%H%M%SZ)-${RANDOM}"

printf 'marker: %s\nPOST   http://%s/v1/chat/completions\n\n' "$marker" "$alb"

response="$(curl -sS --max-time 120 "http://${alb}/v1/chat/completions" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
  -H 'Content-Type: application/json' \
  -d "$(jq -nc --arg m "$marker" '{model:"local",messages:[{role:"user",content:("Reply with exactly: " + $m)}],max_tokens:32}')" \
  || true)"

if jq -e '.error' <<<"$response" >/dev/null 2>&1; then
  printf 'FAIL  the request itself failed, so nothing was audited\n      %s\n' "$response" >&2
  exit 1
fi

printf 'request answered. waiting %ss for the Firehose buffer to flush...\n' "$wait_seconds"
sleep "$wait_seconds"

# Newest object under records/ is the one this request landed in. Listing by
# prefix rather than by a computed key because Firehose names the object from
# its own timestamp placeholders.
key="$(aws s3api list-objects-v2 --region "$region" --bucket "$bucket" \
  --prefix 'records/' \
  --query 'reverse(sort_by(Contents,&LastModified))[0].Key' --output text 2>/dev/null || true)"

if [ -z "$key" ] || [ "$key" = "None" ]; then
  cat >&2 <<'MSG'
FAIL  no objects under records/ in the audit bucket.

    The request itself SUCCEEDED (this point is only reached after a 200),
    which is the most informative thing here. AUDIT_WRITE_MODE defaults to
    "blocking", so a callback that ran and failed should have failed the
    request. It did not, so the callback almost certainly did not run at all.

    CHECK THE DEPLOYED CONFIG FIRST. It is both the most likely cause and the
    only one diagnosable without a shell in the task:

        aws secretsmanager get-secret-value --region "$(tofu output -raw aws_region)" \
          --secret-id "$(tofu output -raw litellm_config_secret_name)" \
          --query SecretString --output text | grep -A3 litellm_settings

    Empty output means the secret predates scripts/write-litellm-config.sh
    emitting the callbacks block -- a stale config in Secrets Manager is
    invisible from outside, and the proxy keeps working happily without it
    because the guardrail is configured in a different top-level section.
    Regenerate, re-upload, and redeploy; the task reads the secret only at
    start, so an upload alone changes nothing:

        TF_VAR_zone_name=... TF_VAR_dns_name=... TF_VAR_llm_model=... \
        TF_VAR_llm_framework=vllm ./scripts/write-litellm-config.sh
        aws secretsmanager put-secret-value \
          --secret-id "$(tofu output -raw litellm_config_secret_name)" \
          --secret-string file://litellm-config.yaml
        aws ecs update-service \
          --cluster "$(tofu output -raw litellm_cluster_name)" \
          --service "$(tofu output -raw litellm_service_name)" \
          --force-new-deployment

    Regenerating also mints a NEW master key, so re-export it before running
    this script again.

    If the callbacks block IS present, work through these in order:

      1. The task log for "firehose_audit" lines, and for any warning about
         the callback failing to load. LiteLLM may skip an unimportable
         callback rather than refusing to start.

      2. That PYTHONPATH reached the process. From a shell in the task
         (enable_execute_command):
             tr '\0' '\n' < /proc/1/environ | grep -E 'PYTHONPATH|AUDIT_'

      3. That the file the wrapper should have written is there and parses:
             ls -l /tmp/firehose_audit.py
             PYTHONPATH=/tmp python3 -c 'import firehose_audit; print("ok")'

      4. That the task role can write:
             aws iam get-role-policy --role-name <name_prefix>-task \
               --policy-name <name_prefix>-task \
               --query 'PolicyDocument.Statement[?Sid==`PutAuditRecords`]'

      5. Errors in delivery land under errors/ rather than records/:
             aws s3api list-objects-v2 --bucket <bucket> --prefix 'errors/' \
               --query 'Contents[].Key' --output text
MSG
  exit 1
fi

printf 'newest object: %s\n' "$key"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

aws s3api get-object --region "$region" --bucket "$bucket" --key "$key" "$tmp" >/dev/null

if ! gunzip -c "$tmp" >/dev/null 2>&1; then
  printf 'FAIL  %s is not gzip; compression_format drifted from GZIP\n' "$key" >&2
  exit 1
fi

if ! gunzip -c "$tmp" | grep -qF "$marker"; then
  printf 'FAIL  the marker is not in %s\n\n' "$key" >&2
  printf 'The records written do not include this request. Either the\n' >&2
  printf 'callback wrote a different shape than expected, or the object\n' >&2
  printf 'predates the request. Last three records:\n\n' >&2
  gunzip -c "$tmp" | tail -3 >&2
  exit 1
fi

printf '\nok    the request appears in the audit stream\n'

record="$(gunzip -c "$tmp" | grep -F "$marker" | head -1)"

printf '\nrecord shape:\n'
jq -r 'keys[]' <<<"$record" 2>/dev/null || printf '%s\n' "$record"

printf '\nNote on AUDIT_WRITE_MODE: this proves the happy path only.\n'
printf 'Whether a delivery failure reaches the caller has been measured\n'
printf 'separately by scripts/verify-audit-blocking.sh, which injects an\n'
printf 'explicit Deny on firehose:PutRecord, sends one request, and removes\n'
printf 'the Deny again. The request returned HTTP 200, so "blocking" does not\n'
printf 'propagate: the callback re-raises into a handler that discards it.\n'
