#!/usr/bin/env bash
#
# Measure whether the bedrock-agent-runtime pass-through writes an audit record.
#
# README.d/03-architecture.md used to say, of /bedrock/retrieveAndGenerate/:
#
#   "The audit callback is registered on that same path, so the same reasoning
#    applies -- but that one is inference, not measurement."
#
# That inference was wrong, and this script is what settled it.
# litellm_settings.callbacks is global, so firehose_audit fires for
# pass-through endpoints as well as for model dispatch. Both markers reached
# the stream on the first run, and the claim has since been corrected in
# README.d/03-architecture.md and README.d/13-operations.md.
#
# The script is kept because the pass is a measurement of a moving dependency:
# the callback, the stream name and the image tag can all change, and the test
# that established the answer is the one to repeat when they do.
#
# WHY THIS SENDS TWO REQUESTS, NOT ONE
#
# Absence of a record proves nothing on its own. If the audit path were broken
# generally -- wrong stream name in AUDIT_DELIVERY_STREAM, a dropped
# firehose:PutRecord grant, the callback not imported -- the pass-through
# request would also leave no trace, and the test would "confirm" the bypass
# for entirely the wrong reason.
#
# So a marked prompt goes through `local` first. That request must be recorded;
# it is the same path verify-audit.sh already proves. Only once the control
# marker is found does the absence of the pass-through marker mean anything.
#
# WHAT EACH OUTCOME ESTABLISHES
#
#   both markers   the pass-through IS audited -- the recorded state. The
#                  control marker proves the audit path works in this window;
#                  the pass-through marker proves that path reaches the stream
#                  too.
#   control only   the pass-through has STOPPED being audited. That
#                  contradicts the finding recorded in
#                  README.d/03-architecture.md and README.d/13-operations.md,
#                  so check the image tag and litellm_settings.callbacks
#                  before editing either: this script's result is the newer
#                  evidence, but a broken control request produces the same
#                  shape.
#   neither        inconclusive. The audit path is not working, so the
#                  pass-through result cannot be read. Run verify-audit.sh
#                  first and fix whatever it reports.
#
# An earlier revision of this block described both the first two outcomes as
# pending corrections to the README. Both have since been made, so it read as
# a to-do list for work already done.
#
# WHERE TO RUN IT
#
# From inside the VPC, with the proxy serving. The ALB is internal.
#
# ENVIRONMENT
#
#   LITELLM_MASTER_KEY   required.
#   ALB                  internal ALB DNS name. Falls back to `tofu output`.
#   AUDIT_BUCKET         audit-log bucket name. Falls back to `tofu output`.
#   KB_ID                knowledge base id. Falls back to `tofu output`.
#   KB_MODEL_ARN         generation model ARN. Falls back to `tofu output`.
#   AWS_REGION           region for the S3 calls. Falls back to
#                        TF_VAR_aws_region, then ap-southeast-2. SET IT
#                        EXPLICITLY: the final fallback is hardcoded and a
#                        mismatch makes the bucket listing return nothing,
#                        which is reported as "no objects under records/"
#                        rather than as a region error.
#   WAIT_SECONDS         overrides the 120 s Firehose flush wait.
set -euo pipefail

: "${LITELLM_MASTER_KEY:?export LITELLM_MASTER_KEY first (see litellm-master-key.env)}"

if ! command -v jq >/dev/null 2>&1; then
  printf 'error: jq is required\n' >&2
  exit 1
fi

# TF_VAR_aws_region is a second choice, not a reliable one: `tofu apply` does
# not export it, and an EMPTY value resolves the region to empty, which the CLI
# rejects as "argument --region: expected one argument" -- naming the flag
# rather than the variable. Set AWS_REGION.
region="${AWS_REGION:-${TF_VAR_aws_region:-ap-southeast-2}}"

alb="${ALB:-$(tofu output -raw litellm_alb_dns_name 2>/dev/null || true)}"
if [ -z "$alb" ]; then
  printf 'error: ALB unset and tofu output returned nothing.\n' >&2
  printf '       export ALB=<internal ALB DNS name>\n' >&2
  exit 1
fi

bucket="${AUDIT_BUCKET:-$(tofu output -raw audit_log_bucket_id 2>/dev/null || true)}"
if [ -z "$bucket" ]; then
  printf 'error: AUDIT_BUCKET unset and tofu output returned nothing.\n' >&2
  printf '       export AUDIT_BUCKET=<audit log bucket name>\n' >&2
  exit 1
fi

kb="${KB_ID:-$(tofu output -raw knowledge_base_id 2>/dev/null || true)}"
model="${KB_MODEL_ARN:-$(tofu output -raw knowledge_base_generation_model_arn 2>/dev/null || true)}"
if [ -z "$kb" ] || [ -z "$model" ]; then
  printf 'error: could not resolve KB_ID / KB_MODEL_ARN.\n' >&2
  exit 1
fi

wait_seconds="${WAIT_SECONDS:-120}"

# Unique per run, so a hit cannot be a record left by an earlier test. No
# timestamp format is assumed: this is only ever compared with grep -F.
run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM"
marker_local="auditlocal-${run_id}"
marker_pass="auditpass-${run_id}"

chat_url="http://${alb}/v1/chat/completions"
pass_url="http://${alb}/bedrock/retrieveAndGenerate/"

printf 'control   %s  model=local\n' "$chat_url"
printf 'subject   %s\n' "$pass_url"
printf 'bucket    %s\n' "$bucket"
printf 'markers   %s / %s\n\n' "$marker_local" "$marker_pass"

# --- 1. control request: must be audited -----------------------------------
printf '1. control request through `local`: '

control_resp="$(curl -sS --max-time 120 "$chat_url" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
  -H 'Content-Type: application/json' \
  -d "$(jq -nc --arg m "$marker_local" \
    '{model:"local",messages:[{role:"user",content:("Reply with exactly: " + $m)}],max_tokens:32}')" \
  2>/dev/null || true)"

if jq -e '.error' <<<"$control_resp" >/dev/null 2>&1; then
  printf 'FAIL\n\n' >&2
  printf '      the control request failed, so nothing was audited and the\n' >&2
  printf '      pass-through result would be meaningless:\n\n' >&2
  printf '      %s\n\n' "$control_resp" >&2

  # Two different causes produce an error here, and the body distinguishes
  # them. Reporting both as one FAIL sends people to the wrong component: an
  # idled environment looks exactly like a broken proxy.
  #
  #   Connection error   the proxy is up and its pre_call guardrail already
  #                      succeeded, but it cannot reach the inference
  #                      instance. Usually the ASG is scaled to zero -- Tier 1
  #                      of the idle profile -- so `local` has no upstream.
  #   anything else      a guardrail hook or the proxy itself failed; run
  #                      verify-guardrail.sh.
  if [[ "$control_resp" == *"Connection error"* ]]; then
    cat >&2 <<MSG
      The proxy is serving and its guardrail ran, but the upstream is
      unreachable. \`local\` forwards to the inference instance, and the ASG is
      most likely scaled to zero.

      Check:

        aws autoscaling describe-auto-scaling-groups \\
          --auto-scaling-group-names "\${ASG_NAME:?set ASG_NAME=<project>-<environment>-spot-asg}" \\
          --query 'AutoScalingGroups[0].Instances[].[InstanceId,LifecycleState]' \\
          --output table

      Bring it back, then wait for the model rather than for the instance:

        aws autoscaling set-desired-capacity \\
          --auto-scaling-group-name "\$ASG_NAME" --desired-capacity 1

        until curl -sf "http://\$(tofu output -raw llm_fqdn):8000/v1/models" >/dev/null; do
          sleep 15
        done

      Nothing above says anything about the audit path. Re-run this script
      once \`/v1/models\` on the model endpoint answers.
MSG
  else
    printf '      Run scripts/verify-guardrail.sh next; a guardrail failure\n' >&2
    printf '      surfaces here first.\n' >&2
  fi
  exit 1
fi

printf 'ok\n'

# --- 2. subject request: through the pass-through --------------------------
printf '2. subject request through /bedrock/retrieveAndGenerate/: '

pass_resp="$(curl -sS --max-time 120 -X POST "$pass_url" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
  -H 'Content-Type: application/json' \
  -d "$(jq -nc --arg kb "$kb" --arg m "$model" --arg t "$marker_pass" \
    '{input:{text:("Reply with exactly: " + $t)},
      retrieveAndGenerateConfiguration:{type:"KNOWLEDGE_BASE",
        knowledgeBaseConfiguration:{knowledgeBaseId:$kb,modelArn:$m}}}')" \
  2>/dev/null || true)"

# The empty-corpus answer is "Sorry, I am unable to assist you with this
# request." That is a success, not a failure: the point of this test is
# whether the REQUEST is recorded, not whether it retrieved anything.
if jq -e '.output' <<<"$pass_resp" >/dev/null 2>&1; then
  printf 'ok\n'
elif jq -e '.error' <<<"$pass_resp" >/dev/null 2>&1; then
  printf 'FAIL\n\n' >&2
  printf '      the pass-through request did not reach Bedrock:\n\n' >&2
  printf '      %s\n\n' "$pass_resp" >&2
  printf '      Check the trailing slash on the URL and that the proxy was\n' >&2
  printf '      started with AWS_REGION_NAME set.\n' >&2
  exit 1
else
  printf 'UNEXPECTED\n\n' >&2
  printf '      %s\n\n' "$pass_resp" >&2
  exit 1
fi

# --- 3. wait for the Firehose buffer ---------------------------------------
printf '\nwaiting %ss for the Firehose buffer to flush...\n' "$wait_seconds"
sleep "$wait_seconds"

# --- 4. look for both markers in the newest delivered objects --------------
#
# The newest five rather than only the newest one: Firehose flushes on a timer
# and buffering_size, so two requests a few seconds apart land in the same
# object, a later one, or occasionally split across two. Five is comfortably
# more than that and still bounded.
keys="$(aws s3api list-objects-v2 --region "$region" --bucket "$bucket" \
  --prefix 'records/' \
  --query 'reverse(sort_by(Contents,&LastModified))[0:5].Key' \
  --output text 2>/dev/null || true)"

if [ -z "$keys" ] || [ "$keys" = "None" ]; then
  cat >&2 <<'MSG'
FAIL  no objects under records/ in the audit bucket.

      Nothing can be concluded about the pass-through, because the audit path
      is not delivering at all -- including the control request. Fix that
      first: run scripts/verify-audit.sh for the record path, and check the
      task log for "firehose_audit" lines.
MSG
  exit 1
fi

found_local=0
found_pass=0
scanned=0

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

for k in $keys; do
  case "$k" in
    None|"") continue ;;
  esac
  scanned=$((scanned + 1))
  aws s3api get-object --region "$region" --bucket "$bucket" --key "$k" "$tmp" >/dev/null 2>&1 || continue
  gunzip -c "$tmp" >/dev/null 2>&1 || continue
  if gunzip -c "$tmp" | grep -qF -- "$marker_local"; then found_local=1; fi
  if gunzip -c "$tmp" | grep -qF -- "$marker_pass";  then found_pass=1;  fi
done

printf '\nscanned %s object(s) from the newest five\n\n' "$scanned"

# --- 5. verdict ------------------------------------------------------------
if [ "$found_local" -eq 0 ]; then
  cat >&2 <<MSG
INCONCLUSIVE

    The control marker was not found, so the audit path did not record a
    request through \`local\` either. That makes the pass-through result
    unreadable: absence of its marker would prove nothing.

    This is not a finding about the pass-through. Run scripts/verify-audit.sh
    first -- it waits for the same buffer and reports the record shape -- and
    fix whatever it reports before re-running this.

      control marker:     ${marker_local}
      pass-through marker: ${marker_pass}
MSG
  exit 1
fi

if [ "$found_pass" -eq 1 ]; then
  cat <<MSG
RESULT: the pass-through IS audited.

    Both markers were delivered. The control request proves the audit path
    works in this window; the pass-through marker proves that path reaches
    the stream too.

    What this does NOT establish is the guardrail: whether a prompt sent this
    way is filtered. Guardrails are configured on the model-dispatch path and
    have never been measured on this route, so do not read this pass as "the
    pass-through is equivalent to local". It is recorded, and no more.

      control marker:      ${marker_local}
      pass-through marker: ${marker_pass}
MSG
  exit 0
fi

cat <<MSG
RESULT: the pass-through has STOPPED being audited.

    The control request was recorded; the pass-through request was not. That
    CONTRADICTS the finding recorded in README.d/03-architecture.md and
    README.d/13-operations.md, which is that litellm_settings.callbacks is
    global and therefore fires for pass-through endpoints as well as for model
    dispatch.

    So treat this as a regression rather than a new measurement. Two
    explanations, and neither is a documentation change:

      litellm_image_tag moved, or a callbacks entry no longer resolves
        then the callback is not imported at all -- check the task log for an
        ImportError, and confirm the config still names the callback

      the control request was broken in a way that still produced a marker
        less likely, but it produces the same shape, which is why the control
        marker is checked before this branch is reached

    An earlier revision of this message reported the outcome as expected and
    suggested rewording the README to match it. That text predated the
    measurement, and following it would have made the documentation record a
    regression as the intended behaviour.

      control marker:      ${marker_local}  (found)
      pass-through marker: ${marker_pass}   (absent)
MSG

# Non-zero, unlike the "neither marker" branch above: this reached a
# conclusion, and the conclusion is that something changed. Exiting 0 here
# would let a cron job or a CI step report success while the property the
# document asserts is no longer true.
exit 1
