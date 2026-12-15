#!/usr/bin/env bash
#
# Re-measure whether AUDIT_WRITE_MODE=blocking makes a request fail.
#
# It does not. That was measured here, with an explicit Deny on
# firehose:PutRecord attached to the task role, and the request still returned
# HTTP 200. So this is a regression check rather than an open question: the
# behaviour belongs to the litellm image, so re-run it after a
# litellm_image_tag change.
#
# The title used to say "establish whether", which read as an unanswered
# question while the body already recorded the answer -- the same fault
# verify-audit.sh's header carried until it was corrected.
#
# WHY THIS IS SEPARATE FROM verify-audit.sh
#
# verify-audit.sh proves the happy path: a record reaches S3. It deliberately
# does not inject a failure, because doing so makes every concurrent request
# fail and needs IAM surgery that must be undone. This script performs that
# surgery, measures the result, and reverses it -- including on interrupt.
#
# WHAT IT DOES
#
#   1. Confirms the running task's AUDIT_WRITE_MODE is "blocking". If it is
#      "best_effort" the test is meaningless and the script stops.
#   2. Removes any Deny policy left behind by an interrupted earlier run.
#   3. Baseline request: must succeed, proving the proxy is healthy and that
#      a later failure is attributable to the injection.
#   4. Attaches an explicit Deny for firehose:PutRecord and PutRecordBatch to
#      the task role, as a SEPARATE inline policy with its own name.
#      Terraform does not manage that policy name, so this produces no plan
#      drift, and an explicit Deny overrides the Allow already in place.
#   5. Sends one request and classifies the outcome.
#   6. Removes the deny policy via an EXIT trap, so Ctrl-C still cleans up.
#
# READING THE RESULT
#
# IT HAS BEEN RUN, and the answer was: blocking does NOT propagate. The request
# returned HTTP 200 with an explicit Deny on firehose:PutRecord in place.
# LiteLLM dispatches its success hooks as background tasks, so the re-raise
# from firehose_audit.py never reaches the caller.
#
# So this is a regression check rather than an open question. Re-run it after a
# litellm_image_tag change, because the behaviour is a property of that image
# rather than of this stack:
#
#   request FAILED     the image changed. It now awaits its success callbacks,
#                      which would make "blocking" mean what its name says --
#                      and would also make a Firehose outage a total outage
#                      for every request.
#   request SUCCEEDED  unchanged, and the recorded finding still holds.
#
# "NOT YET VERIFIED" no longer appears in var.audit_write_mode's description,
# which records the measurement instead of a caveat. An earlier revision of
# this header told the reader to drop that caveat, which had already been
# dropped.
#
# Exit status: 0 when blocking propagates, 1 when it does not or when the test
# could not be run. With the finding recorded, exit 1 is the expected result
# and exit 0 is the surprise.
#
# RUN THIS WHEN NOTHING ELSE IS USING THE PROXY. If blocking propagates,
# every request during the test window fails, not just this script's -- and
# both tasks in the service share the task role.
#
# WHERE TO RUN IT
#
# From inside the VPC, with the proxy serving.
#
# ENVIRONMENT
#
#   LITELLM_MASTER_KEY   required. From litellm-master-key.env.
#   ALB                  internal ALB DNS name. Falls back to `tofu output`.
#   ROLE                 task role NAME. Falls back to reading it off the
#                        running task via ECS, which needs CLUSTER and
#                        SERVICE (both root outputs) and is the default path.
#   CLUSTER / SERVICE    overrides for the tofu output fallbacks.
#   AWS_REGION           region for the CLI calls. Falls back to
#                        TF_VAR_aws_region, then ap-southeast-2. SET IT
#                        EXPLICITLY: a wrong region here means the script
#                        inspects the wrong task role or finds no cluster,
#                        which reads as a permission problem.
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
  cat >&2 <<'MSG'
error: ALB is unset and tofu output returned nothing.

  export ALB=<internal ALB DNS name>

The ALB is internal, so the name only resolves from inside the VPC.
MSG
  exit 1
fi

url="http://${alb}/v1/chat/completions"
DENY_POLICY_NAME="TempDenyFirehoseForBlockingTest"

# --- resolve the task role and the mode it is running under ----------------
#
# Read off the running task rather than derived from <project>-<environment>:
# the gateway module allows name_prefix to be overridden, so the derived form
# can be wrong and would point the injection at a role the task is not using.
cluster="${CLUSTER:-$(tofu output -raw litellm_cluster_name 2>/dev/null || true)}"
service="${SERVICE:-$(tofu output -raw litellm_service_name 2>/dev/null || true)}"

if [ -z "${ROLE:-}" ]; then
  if [ -z "$cluster" ] || [ -z "$service" ]; then
    cat >&2 <<'MSG'
error: ROLE is unset and CLUSTER/SERVICE could not be read from tofu output.

  export ROLE=<task role name>     # the <name_prefix>-task role

or supply CLUSTER and SERVICE, or run from a directory with Terraform state.
MSG
    exit 1
  fi

  task_arn="$(aws ecs list-tasks --region "$region" \
    --cluster "$cluster" --service-name "$service" \
    --desired-status RUNNING --query 'taskArns[0]' --output text)"

  if [ -z "$task_arn" ] || [ "$task_arn" = "None" ]; then
    printf 'error: no RUNNING task in %s / %s. Scale the service up first.\n' \
      "$cluster" "$service" >&2
    exit 1
  fi

  role_arn="$(aws ecs describe-tasks --region "$region" --cluster "$cluster" \
    --tasks "$task_arn" --query 'tasks[0].taskRoleArn' --output text)"
  ROLE="${role_arn##*/}"

  taskdef_arn="$(aws ecs describe-tasks --region "$region" --cluster "$cluster" \
    --tasks "$task_arn" --query 'tasks[0].taskDefinitionArn' --output text)"
  mode="$(aws ecs describe-task-definition --region "$region" \
    --task-definition "$taskdef_arn" \
    --query "taskDefinition.containerDefinitions[0].environment[?name=='AUDIT_WRITE_MODE'].value | [0]" \
    --output text)"
else
  mode="${AUDIT_WRITE_MODE:-unknown}"
fi

printf 'role: %s\nmode: %s\nPOST: %s\n\n' "$ROLE" "$mode" "$url"

if [ "$mode" = "best_effort" ]; then
  cat >&2 <<'MSG'
The running task has AUDIT_WRITE_MODE=best_effort, so a delivery failure is
logged rather than raised and this test cannot distinguish anything. Set it
back to the default ("blocking") before running this:

  unset TF_VAR_audit_write_mode    # if it was exported rather than set in
                                   # tfvars; TF_VAR_* do not survive a new shell
  tofu apply -target=module.litellm_gateway
  aws ecs update-service --cluster <cluster> --service <service> \
    --force-new-deployment
MSG
  exit 1
fi

if [ "$mode" = "unknown" ]; then
  printf 'warning: could not read AUDIT_WRITE_MODE; assuming blocking (the module default)\n\n' >&2
fi

# --- cleanup ---------------------------------------------------------------
#
# Installed before the first mutation so that a Ctrl-C between put-role-policy
# and the measurement still removes the Deny. Leaving it attached would make
# every subsequent request fail -- the exact opposite of a safe failure mode.
cleanup() {
  if aws iam get-role-policy --role-name "$ROLE" \
       --policy-name "$DENY_POLICY_NAME" >/dev/null 2>&1; then
    printf '\nremoving %s from %s\n' "$DENY_POLICY_NAME" "$ROLE"
    aws iam delete-role-policy --role-name "$ROLE" \
      --policy-name "$DENY_POLICY_NAME" >/dev/null
    printf 'removed. Firehose writes resume within ~15 s of IAM propagation.\n'
  fi
}
trap cleanup EXIT

# A previous run killed with SIGKILL leaves the policy behind, since the trap
# never fired. Clear it before the baseline, or the baseline fails and the
# script blames the proxy.
if aws iam get-role-policy --role-name "$ROLE" \
     --policy-name "$DENY_POLICY_NAME" >/dev/null 2>&1; then
  printf 'note: removing a %s left behind by an earlier run\n' "$DENY_POLICY_NAME"
  aws iam delete-role-policy --role-name "$ROLE" \
    --policy-name "$DENY_POLICY_NAME" >/dev/null
  printf '      waiting 15 s for IAM to propagate before the baseline...\n'
  sleep 15
fi

# --- the probe -------------------------------------------------------------
#
# Sets CODE, CONTENT and BODY as globals rather than printing, because the
# caller needs to branch on all three. `|| true` keeps `set -e` from treating
# a deliberate non-200 (the thing being measured) as a script failure.
CODE=""
CONTENT=""
BODY=""

probe() {
  local resp
  resp="$(curl -sS --max-time 120 -w $'\n%{http_code}' "$url" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
    -H 'Content-Type: application/json' \
    -d '{"model":"local","messages":[{"role":"user","content":"Reply with exactly: PROBE"}],"max_tokens":32}' \
    2>/dev/null || true)"

  CODE="${resp##*$'\n'}"
  BODY="${resp%$'\n'*}"
  CONTENT="$(jq -r '.choices[0].message.content // empty' <<<"$BODY" 2>/dev/null || true)"
}

# --- 1. baseline -----------------------------------------------------------
printf '1. baseline (no injection): '

probe

if [ "$CODE" != "200" ] || [ -z "$CONTENT" ]; then
  printf 'FAILED (HTTP %s)\n      %s\n\n' "$CODE" "$BODY" >&2
  cat >&2 <<'MSG'
The proxy is not answering even without the injection, so a failure after it
would prove nothing. Fix that first -- verify-audit.sh is the quicker
diagnostic for the record path, and verify-guardrail.sh for the request path.
MSG
  exit 1
fi
printf 'ok\n'

# --- 2. inject -------------------------------------------------------------
printf '2. injecting explicit Deny on firehose:PutRecord / PutRecordBatch... '

# Resource is "*" deliberately. An explicit Deny needs a Resource, and this
# role's only Firehose actions are the two being denied -- scoping to the
# stream ARN would work but would need the name, which the script does not
# otherwise require. The Deny is removed on exit either way.
aws iam put-role-policy --role-name "$ROLE" \
  --policy-name "$DENY_POLICY_NAME" \
  --policy-document '{
    "Version": "2012-10-17",
    "Statement": [{
      "Sid": "TempDenyFirehoseForBlockingTest",
      "Effect": "Deny",
      "Action": ["firehose:PutRecord", "firehose:PutRecordBatch"],
      "Resource": "*"
    }]
  }'

printf 'done\n   waiting 15 s for IAM to propagate...\n'
sleep 15

# --- 3. measure ------------------------------------------------------------
printf '\n3. posting with Firehose denied: '

probe

if [ "$CODE" = "200" ] && [ -n "$CONTENT" ]; then
  printf 'ANSWERED (HTTP 200)\n\n'
  cat <<'MSG'
RESULT: AUDIT_WRITE_MODE=blocking DOES NOT propagate.

LiteLLM dispatched its success hook as a background task, so the re-raise from
firehose_audit.py's _on_failure() never reached the response. The request
succeeded while the audit record was dropped.

This reproduces the finding rather than discovering it, so there is nothing to
update. Do not work from a list here: the assertion is recorded in more places
than a count can track, and every new document that needs it adds another.

  grep -rn 'background task\|does not propagate\|DOES NOT propagate' \
    README.d modules scripts

An earlier revision of this message named four files and listed four edits as
outstanding. Both halves were wrong -- the edits had been made, and the count
omitted audit-alarms.tf and this script's own header. That is the failure mode
the DOES-propagate branch below describes, so the two branches disagreed about
how to find the assertion they were both reporting on.

Detection is out of band, in two places, because a record can be lost in two
places:

  producer-side   a CloudWatch Logs metric filter over the task log for
                  "firehose_audit: record dropped". This is the failure this
                  test produces -- the record never reached Firehose, so no
                  Firehose metric moved.
  delivery-side   AWS/Firehose DeliveryToS3.Success, for a record Firehose
                  accepted and could not put to S3.

Neither covers "the proxy stopped serving": no requests means no records, and
both metrics stay healthy.

The two values are therefore described accurately rather than aspirationally.
Both branches print the drop line before the blocking branch re-raises, so
AUDIT_WRITE_MODE selects between two ways of logging a loss, not between
failing closed and failing open. Prompt-side guardrail filtering is unaffected
either way.
MSG
  exit 1
fi

printf 'FAILED (HTTP %s)\n\n' "$CODE"
printf 'response body:\n%s\n\n' "$BODY"

cat <<'MSG'
RESULT: AUDIT_WRITE_MODE=blocking DOES propagate.

The raise from firehose_audit.py reached the caller. That CONTRADICTS the
finding recorded in this repository, which is that it does not -- measured here
previously, with the same Deny in place, returning HTTP 200. So the image
changed behaviour rather than this run discovering something new.

The old finding is recorded in more places than a hardcoded list here can be
trusted to track, because each new document that needs to assert it adds
another. Do not update from memory -- grep:

  grep -rn 'background task\|does not propagate\|DOES NOT propagate' \
    README.d modules scripts

Every hit that STATES the behaviour needs the new one. As of the last time this
was counted that included var.audit_write_mode and this module's audit-alarms.tf
header, the DELIVERY GUARANTEE section of audit/firehose_audit.py, the Audit log
sections of README.d/03-architecture.md and README.d/13-operations.md, and this
script's own header.

An earlier revision of this message said "four places" and named them. The
count was already stale when it was written, which is the failure mode a named
list has and a grep does not: adding a fifth assertion is silent.

Weigh this before changing them: if blocking propagates, a Firehose outage
becomes a total outage for every request rather than a silent gap in the trail.
That is the trade the variable's name always implied and the measurement
previously said did not exist.

Corroborate from the task log. _on_failure() prints "firehose_audit: record
dropped" in BOTH modes, before the blocking branch re-raises -- so if this run
propagated, the line SHOULD be present, followed by the traceback LiteLLM emits
when it catches the re-raise:

  aws logs tail /aws/ecs/<name_prefix> --since 5m | grep firehose_audit

An earlier revision of this message said the opposite: that blocking re-raises
without printing, so no line should appear. That was wrong, and wrong in the
direction that matters -- an operator who greps and finds the line would have
concluded the metric filter was misfiring, when the line is precisely what the
filter exists to match.

One thing to be aware of now that it is confirmed: with blocking on, a Firehose
outage takes the proxy down for every request rather than degrading it. That is
the intended trade and the reason kinesis_firehose is default-on, but it is
worth knowing which way the coupling runs.
MSG

printf '\n(cleanup runs on exit, including Ctrl-C)\n'
