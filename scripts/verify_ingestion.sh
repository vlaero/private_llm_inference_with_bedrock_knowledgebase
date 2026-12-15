#!/usr/bin/env bash
#
# Read-only verification of a Bedrock Knowledge Base ingestion run.
#
# Every check here is a SELECT or a describe/list call; nothing mutates state.
# Requires AWS CLI v2 (for --format-records-as JSON) and jq.
#
# Usage:
#   KB_ID=NXJC8JKEEH DS_ID=3Y5A04NZDV ./scripts/verify_ingestion.sh
#
# Optional overrides:
#   REGION              default ap-southeast-2. SET IT EXPLICITLY: a mismatch
#                       reports as "Could not resolve a RAG cluster in
#                       <region>; set CLUSTER_ID explicitly", which reads as
#                       missing infrastructure rather than as the wrong region.
#                       This script has no TF_VAR fallback at all, so the
#                       hardcoded default is what applies if REGION is unset.
#   CLUSTER_ID          default: first cluster whose identifier contains
#                       "rag-cluster"
#   DB_NAME             default ragdb (module default database_name)
#   RESULTS_BUCKET      skip check 5 if unset. A bare name is expected; an
#                       ARN (or an ARN with a key appended) is trimmed to the
#                       name.
#   RESULTS_PREFIX      default evaluation-results
#   GOLDEN_DATASET_URI  used to pick a real question for the retrieval probe,
#                       and compared against the Lambda's own value in
#                       section 7
#   EVAL_FUNCTION_NAME  default rag-pipeline-evaluate
#   QUERY               overrides the retrieval probe question outright
#
# The cluster must have the Data API enabled, which it does:
# enable_http_endpoint = true in modules/aurora-postgres-bedrock-knowledge-base.
#
# PORTABILITY: no command in this file uses a backslash line continuation.
#
# A trailing backslash is fragile in ways that are invisible when it breaks.
# If the file has CRLF endings the backslash escapes the carriage return
# instead of the newline, so the command ends early and the CLI receives a
# stray CR as an argument -- reported as "Unknown options:" followed by what
# looks like a blank line. A space after the backslash does the same without
# the stray argument. Either way the following --flags are executed as shell
# commands ("--query: command not found"). Long invocations are therefore
# single-line or assembled in arrays, and the SQL strings are stripped of CR
# before use.
#
# IDENTIFIER HYGIENE: every value captured from the CLI goes through trim_cli
# before use, and every single-value capture uses --max-results (server-side
# limit) rather than --max-items (client-side pagination).
#
# Two independent ways a capture can end up as more than one line:
#
#   1. --max-items is applied by the CLI *after* the response is fetched, and
#      it injects a NextToken into the output. Under --output text that
#      renders as the literal "None" on a second line, which then travels
#      with the ARN. --max-results is a server-side parameter: the response
#      comes back already limited, with no injected key.
#   2. A projection that resolves to null renders as "None" under
#      --output text.
#
# Either way the result is:
#
#   ExecutionDoesNotExist: Execution Does Not Exist: 'arn:...:id
#   None'
#
# which looks like a missing execution when the request never reached the
# service. trim_cli therefore keeps only the first non-empty line and coerces
# a bare "None" to empty. It deliberately does NOT delete whitespace: doing so
# collapses "arn\nNone" to "arnNone", which still starts with arn:aws:states:
# and so passes the prefix check while being an invalid ARN -- the exact
# failure the helper exists to prevent.

set -euo pipefail

# First non-empty line only, and the literal "None" becomes empty.
#
# awk's NF test skips blank lines, so an ARN captured with a trailing blank
# line or a trailing null line resolves to the ARN alone. A bare "None" (a
# null projection with nothing else) resolves to empty.
trim_cli() {
  local v
  v=$(printf '%s\n' "${1:-}" | awk 'NF { print; exit }')
  if [[ "$v" == "None" ]]; then
    v=""
  fi
  printf '%s' "$v"
}

SELF="${BASH_SOURCE[0]:-}"
if [[ -n "$SELF" && -f "$SELF" ]] && grep -q $'\r' "$SELF"; then
  printf 'WARNING: %s contains CRLF line endings.\n' "$SELF" >&2
  printf '         Fix with: dos2unix %s   (or add *.sh text eol=lf to .gitattributes)\n' "$SELF" >&2
fi

command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }
command -v aws >/dev/null 2>&1 || { echo "the AWS CLI is required" >&2; exit 1; }

# Captured rather than interpolated inline: an earlier revision split this
# printf across two lines with a trailing backslash, which is precisely the
# construct the PORTABILITY note above forbids -- and which broke a run of
# this script.
AWS_VERSION=$(aws --version 2>&1 || true)
case "$AWS_VERSION" in
  aws-cli/2*)
    ;;
  *)
    printf 'WARNING: AWS CLI v2 is required for --format-records-as; detected: %s\n' "$AWS_VERSION" >&2
    ;;
esac

REGION="${REGION:-ap-southeast-2}"
KB_ID="${KB_ID:?set KB_ID to the knowledge base id}"
DS_ID="${DS_ID:?set DS_ID to the data source id}"
DB_NAME="${DB_NAME:-ragdb}"
RESULTS_PREFIX="${RESULTS_PREFIX:-evaluation-results}"
GOLDEN_DATASET_URI="${GOLDEN_DATASET_URI:-}"
EVAL_FUNCTION_NAME="${EVAL_FUNCTION_NAME:-rag-pipeline-evaluate}"
QUERY="${QUERY:-}"

# Accept a bare name, a bare ARN, or an ARN with a key appended, and keep
# only the bucket. The Lambda's RESULTS_BUCKET variable is always the bare
# name (local.results_bucket_name), so this is defensive.
RESULTS_BUCKET="${RESULTS_BUCKET:-}"
RESULTS_BUCKET="${RESULTS_BUCKET#arn:aws:s3:::}"
RESULTS_BUCKET="${RESULTS_BUCKET%%/*}"
RESULTS_BUCKET=$(trim_cli "$RESULTS_BUCKET")

# Resolve the cluster by suffix rather than hard-coding a name: the identifier
# is project/environment-derived and differs per deployment.
if [[ -z "${CLUSTER_ID:-}" ]]; then
  CLUSTER_ID=$(aws rds describe-db-clusters --region "$REGION" --query "DBClusters[?contains(DBClusterIdentifier,'rag-cluster')].DBClusterIdentifier | [0]" --output text)
fi
CLUSTER_ID=$(trim_cli "$CLUSTER_ID")
if [[ -z "$CLUSTER_ID" ]]; then
  echo "Could not resolve a RAG cluster in $REGION; set CLUSTER_ID explicitly." >&2
  exit 1
fi

# Two separate calls rather than one parsed line: --output text joins a list
# with tabs, and splitting that back apart is one more thing to get wrong.
CLUSTER_ARN=$(aws rds describe-db-clusters --region "$REGION" --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].DBClusterArn' --output text)
SECRET_ARN=$(aws rds describe-db-clusters --region "$REGION" --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].MasterUserSecret.SecretArn' --output text)
CLUSTER_ARN=$(trim_cli "$CLUSTER_ARN")
SECRET_ARN=$(trim_cli "$SECRET_ARN")

if [[ -z "$SECRET_ARN" ]]; then
  echo "Cluster $CLUSTER_ID has no RDS-managed master user secret; these checks need manage_master_user_password = true." >&2
  exit 1
fi

echo "cluster    : $CLUSTER_ID"
echo "region     : $REGION"
echo "database   : $DB_NAME"
echo

# One statement per call: the RDS Data API rejects multi-statement SQL, and
# each call is its own transaction, so a SET would not carry over anyway.
RDS_ARGS=(
  --region "$REGION"
  --resource-arn "$CLUSTER_ARN"
  --secret-arn "$SECRET_ARN"
  --database "$DB_NAME"
  --format-records-as JSON
  --query 'formattedRecords'
  --output text
)

sql() {
  local stmt
  # Strip CR so a CRLF copy of this file cannot turn a multi-line SQL string
  # into a syntax error at the server.
  stmt=$(printf '%s' "$1" | tr -d '\r')
  aws rds-data execute-statement "${RDS_ARGS[@]}" --sql "$stmt" | jq .
}

echo "== 1. Ingestion job =="
# No --sort-by / --sort-order here, but NOT for the reason an earlier
# revision of this comment gave. listIngestionJobs does have a sortBy
# parameter; what it does not have is a scalar one. sortBy is a structure:
#
#   --sort-by '{"attribute":"STARTED_AT","order":"DESCENDING"}'
#
# The shorthand form is accepted too:
#
#   --sort-by attribute=STARTED_AT,order=DESCENDING
#
# Handing it the bare scalar fails:
#
#   ParamValidation: Error parsing parameter '--sort-by': Expected: '=',
#   received: 'EOF' for input: STARTED_AT
#
# And there is no top-level --sort-order parameter at all -- the order lives
# inside sortBy -- so '--sort-order DESCENDING' fails as
# "Unknown options: --sort-order, DESCENDING". An earlier revision of this
# comment claimed sortBy had no order to set at all; that was wrong, and the
# two messages above are what the two failure modes actually look like.
#
# The script omits the flags anyway, because the projection below already
# sorts client-side. to_string() around startedAt is what makes sort_by()
# total: it yields a comparable value for every element even when a summary
# arrives without a startedAt, so the reverse(sort_by(...))[0] below is
# meaningful without further guards.
#
# Two readings of the result need care:
#   - description null means the job was started by a direct CLI/SDK call
#     rather than by the state machine, which stamps "Triggered by S3 document
#     upload batch". A hand-started job has no execution behind it, so no
#     evaluation runs afterwards either.
#   - indexed 0 with modified 0 and scanned > 0 is a no-op resync: Bedrock
#     considered every document unchanged. Measured on this deployment, the
#     counters a reader would reach for are zero as well -- skipped is 0, not
#     21 -- so "skipped" does not identify this case, and looking for it
#     concludes that nothing was skipped. The actual shape is every counter at
#     zero except scanned.
#
#     It is success, not failure, and it means the rows in section 2 were
#     written by an earlier job. Distinguishing that from a stale read is what
#     section 2's column counts are for: filename did not exist before
#     schema_version 4, so a non-null filename_set can only come from a write
#     that saw the two-attribute sidecar, whatever this job's counters say.
JOBS_ARGS=(
  --region "$REGION"
  --knowledge-base-id "$KB_ID"
  --data-source-id "$DS_ID"
  --max-results 10
  --query 'reverse(sort_by(ingestionJobSummaries, &to_string(startedAt)))[0].{jobId:ingestionJobId,status:status,description:description,indexed:statistics.numberOfNewDocumentsIndexed,failed:statistics.numberOfDocumentsFailed,skipped:statistics.numberOfDocumentsSkipped,modified:statistics.numberOfModifiedDocumentsIndexed,scanned:statistics.numberOfDocumentsScanned,started:startedAt,updated:updatedAt}'
  --output json
)
LATEST_JOB=$(aws bedrock-agent list-ingestion-jobs "${JOBS_ARGS[@]}")
if [[ -z "$LATEST_JOB" || "$LATEST_JOB" == "null" ]]; then
  echo "No ingestion jobs found for data source $DS_ID in $REGION."
else
  printf '%s\n' "$LATEST_JOB"

  # failureReasons, only when the job actually failed.
  #
  # This is the one field that says WHY documents failed, and
  # list-ingestion-jobs does not return it at all -- it is on
  # get-ingestion-job. Section 1 used to project the summary and stop, so a
  # FAILED job reported scanned/failed counts and nothing else, and the cause
  # went unread through three separate investigations of the same
  # 21-documents-failed job. Fetch it here rather than leaving the next reader
  # to know the API split.
  #
  # jq rather than --query, because this value is a list of strings of unknown
  # length and --output text would join it with tabs into one unreadable line.
  LATEST_STATUS=$(printf '%s' "$LATEST_JOB" | jq -r '.status // empty')
  LATEST_JOB_ID=$(printf '%s' "$LATEST_JOB" | jq -r '.jobId // empty')

  if [[ "$LATEST_STATUS" == "FAILED" && -n "$LATEST_JOB_ID" ]]; then
    # An array, not a backslash continuation: see the PORTABILITY note at the
    # top of this file.
    FAILURE_ARGS=(
      --region "$REGION"
      --knowledge-base-id "$KB_ID"
      --data-source-id "$DS_ID"
      --ingestion-job-id "$LATEST_JOB_ID"
      --query 'ingestionJob.failureReasons'
      --output json
    )
    # Captured before it is parsed. Without the guard, a throttled or denied
    # call aborts the whole report under set -e pipefail, losing sections 2-7
    # to a diagnostic that is supposed to be an addition.
    FAILURES=$(aws bedrock-agent get-ingestion-job "${FAILURE_ARGS[@]}" 2>/dev/null || true)

    echo
    echo "-- failure reasons for $LATEST_JOB_ID --"
    if [[ -z "$FAILURES" || "$FAILURES" == "null" || "$FAILURES" == "[]" ]]; then
      # Real and worth naming: a job can fail with no reasons attached, and
      # an empty list then reads as "the API had nothing to say" rather than
      # as "nobody asked".
      echo "  (none reported; the reasons are per-document and absent when the"
      echo "   sync fails before a document is attempted)"
    else
      printf '%s\n' "$FAILURES" | jq -r '.[]? // empty' | sed 's/^/  /'
      # SQLState 42703 from the RDS storage backend is the one sidecar failure
      # worth naming, because it is the one that has a fix and the message
      # alone does not state it.
      #
      # It means a key declared in a .metadata.json has no matching column:
      # every key in metadataAttributes is inserted into a column of that
      # name, not into the metadata column. So document_name ingests
      # (schema_version 3 created it) while any other key fails.
      #
      # It fails EVERY document in the run, not only the one whose sidecar
      # declared the key. Measured on this deployment twice -- document_name
      # before its column existed, and filename after it had been tried as a
      # second attribute -- and misread both times, once as a problem with the
      # document type and once as a limit on the number of attributes.
      if printf '%s' "$FAILURES" | grep -q 'SQLState: 42703'; then
        echo
        echo "  SQLState 42703: a sidecar declares a key with no matching"
        echo "  column. Every attribute in metadataAttributes becomes a column"
        echo "  of that name in bedrock_integration.bedrock_kb, so the insert"
        echo "  fails for every document in the run. Either drop the key from"
        echo "  the sidecar, or add the column in init_db_schema and bump"
        echo "  schema_version. The missing column is named in the reason above."
      fi
    fi
  fi
fi
echo

echo "== 2. Row shape =="
# docs counts document_name, NOT metadata->>'x-amz-bedrock-kb-source-uri'.
#
# The RDS storage backend splits the source identity across two columns:
#
#   document_name    the object's bare file name, e.g. "agentic-ai-lens.pdf"
#   metadata         the sidecar JSON, e.g. {"sourceUrl": "s3://bucket/key"}
#
# document_name is also what location.s3Location.uri in a Retrieve response is
# built from, and it is populated by the service rather than from
# field_mapping -- which is why schema_version 3 had to add the column even
# though field_mapping names only id/vector/chunk/metadata. Counting it gives
# the number of distinct documents.
#
# An earlier version of this check counted
# metadata->>'x-amz-bedrock-kb-source-uri', a key the backend never writes, so
# count(DISTINCT ...) ignored every NULL row and reported 0 documents on a
# fully indexed corpus. The correct key, when reading metadata at all, is
# "sourceUrl".
# filename is counted alongside document_name because it is the column that
# settles the search_results[].filename question, and until now nothing read
# it.
#
# The rule the RDS backend applies is that every key a .metadata.json sidecar
# declares is inserted into a COLUMN of that name, never into the metadata
# JSONB column. So a sidecar declaring both document_name and filename leaves
# metadata holding only what the service writes itself (sourceUrl), and puts
# the declared values in their own columns. Read metadata alone and a
# two-attribute ingest is indistinguishable from a one-attribute one:
# filename_set is what distinguishes them.
#
# On a cluster below schema_version 4 the column does not exist and this
# errors with SQLState 42703 rather than reporting 0 -- deliberate, because a
# missing column is the thing being asked about.
sql "SELECT count(*) AS chunks,
            count(DISTINCT document_name) AS docs,
            min(vector_dims(vector)) AS min_dim,
            max(vector_dims(vector)) AS max_dim,
            count(*) FILTER (WHERE chunk IS NULL OR btrim(chunk) = '') AS empty_chunks,
            count(*) FILTER (WHERE metadata IS NULL) AS null_metadata,
            count(document_name) AS document_name_set,
            count(filename) AS filename_set
     FROM bedrock_integration.bedrock_kb;"

echo "== 2b. Chunk length distribution =="
sql "SELECT min(length(chunk)) AS min_len,
            percentile_cont(0.5) WITHIN GROUP (ORDER BY length(chunk))::int AS median_len,
            max(length(chunk)) AS max_len,
            count(*) FILTER (WHERE length(chunk) < 50) AS suspiciously_short
     FROM bedrock_integration.bedrock_kb;"

echo "== 2c. Document identity and metadata content =="
# Shows what metadata actually holds. It is NOT expected to be empty: when the
# corpus ships *.pdf.metadata.json sidecars (visible as
# numberOfMetadataDocumentsScanned == numberOfDocumentsScanned on the job), the
# backend copies those fields in, typically sourceUrl. empty_object_rows > 0
# means no sidecar was supplied for some documents, which is harmless.
#
# metadata->>'sourceUrl' IS NOT NULL rather than the jsonb "?" existence
# operator: "?" is also the conventional placeholder for a bind parameter, and
# this statement is sent as plain SQL through the Data API. The ->> form is
# unambiguous either way.
sql "SELECT count(*) FILTER (WHERE jsonb_typeof(metadata) = 'object') AS object_rows,
            count(*) FILTER (WHERE metadata = '{}'::jsonb) AS empty_object_rows,
            count(*) FILTER (WHERE jsonb_typeof(metadata) = 'null') AS json_null_rows,
            count(*) FILTER (WHERE metadata->>'sourceUrl' IS NOT NULL) AS rows_with_source_url,
            count(*) AS total_rows
     FROM bedrock_integration.bedrock_kb;"

# Shows the columns a sidecar writes as well as the JSONB it does not touch.
#
# Reading only metadata_sample makes a stale read look like a finding: a corpus
# ingested with a two-attribute sidecar still shows sourceUrl alone, because
# the attributes went to document_name and filename. Compare the two columns
# against document_name_set / filename_set in section 2 -- all-or-nothing on
# both means every row was written by a job that saw the sidecars, and either
# column at 0 against a populated document_name means the rows predate them.
sql "SELECT document_name,
            filename,
            count(*) AS chunks,
            left(min(metadata::text), 200) AS metadata_sample
     FROM bedrock_integration.bedrock_kb
     GROUP BY document_name, filename
     ORDER BY chunks DESC
     LIMIT 10;"

echo "== 3. Index definitions (names are not enough) =="
sql "SELECT indexname, indexdef
     FROM pg_indexes
     WHERE schemaname = 'bedrock_integration' AND tablename = 'bedrock_kb'
     ORDER BY indexname;"

echo "== 3b. Index build state =="
sql "SELECT indexrelid::regclass::text AS index, indisvalid, indisready
     FROM pg_index
     WHERE indrelid = 'bedrock_integration.bedrock_kb'::regclass
     ORDER BY 1;"

echo "== 4. Retrieval probe =="
if [[ -z "$QUERY" && -n "$GOLDEN_DATASET_URI" ]]; then
  # First question in the golden set -- a query the corpus should answer.
  # The download is captured first and parsed second so that a missing object
  # or a principal without s3:GetObject on it degrades to the fallback
  # question instead of dying under set -o pipefail.
  GOLDEN_TEXT=$(aws s3 cp "$GOLDEN_DATASET_URI" - --region "$REGION" 2>/dev/null || true)
  if [[ -n "$GOLDEN_TEXT" ]]; then
    QUERY=$(printf '%s' "$GOLDEN_TEXT" | jq -r 'select(.question != null) | .question' 2>/dev/null | head -1 || true)
  fi
fi
QUERY="${QUERY:-How should I organise my AWS environment?}"
echo "query: $QUERY"

RETRIEVAL_QUERY=$(jq -cn --arg q "$QUERY" '{text:$q}')
RETRIEVAL_ARGS=(
  --region "$REGION"
  --knowledge-base-id "$KB_ID"
  --retrieval-query "$RETRIEVAL_QUERY"
  --retrieval-configuration '{"vectorSearchConfiguration":{"numberOfResults":5}}'
  --query 'retrievalResults[].{score:score,uri:location.s3Location.uri}'
  --output table
)
aws bedrock-agent-runtime retrieve "${RETRIEVAL_ARGS[@]}"
echo

echo "== 5. Latest evaluation =="
if [[ -z "$RESULTS_BUCKET" ]]; then
  echo "RESULTS_BUCKET unset; skipping. Get it with:"
  echo "  tofu output -raw evaluation_results_bucket_id"
  echo "then re-run with RESULTS_BUCKET set. Invoking the Lambda directly also"
  echo "works, but skips the read-back this section provides:"
  echo "  aws lambda invoke --function-name $EVAL_FUNCTION_NAME --region $REGION \\"
  echo "    --payload '{\"ingestion_job_id\":\"<job-id>\"}' \\"
  echo "    --cli-binary-format raw-in-base64-out /dev/stdout"
else
  # head-bucket distinguishes "wrong name" from "correct name, nothing in the
  # prefix yet". Its stdout is discarded as well as its stderr: newer CLI
  # versions print a bucket summary object on success, which would otherwise
  # appear in the middle of this report.
  if ! aws s3api head-bucket --region "$REGION" --bucket "$RESULTS_BUCKET" >/dev/null 2>&1; then
    echo "Cannot read bucket '$RESULTS_BUCKET' in $REGION."
    echo "It may not exist (check the name), or belong to another account."
    echo "Compare against the Lambda's own value:"
    echo "  aws lambda get-function-configuration --function-name $EVAL_FUNCTION_NAME \\"
    echo "    --region $REGION --query 'Environment.Variables.RESULTS_BUCKET' --output text"
    RESULTS_BUCKET=""
  fi
fi

if [[ -n "$RESULTS_BUCKET" ]]; then
  PREFIX="${RESULTS_PREFIX%/}/"

  # Folder markers are excluded by two independent tests, size > 0 and a key
  # that does not end in "/". The evaluation-results module creates a
  # zero-byte evaluation-results/ marker at the bucket root, and until a real
  # report exists that marker is the newest object under the prefix -- so a
  # naive newest-object lookup selected it, downloaded it, and piped an empty
  # body into jq. Both tests are kept because either alone has a failure
  # mode: a hand-created marker can carry a non-zero body, and a non-folder
  # zero-byte object is still not a report.
  OBJECTS_ARGS=(
    --region "$REGION"
    --bucket "$RESULTS_BUCKET"
    --prefix "$PREFIX"
    --query 'Contents[].{Key:Key,Size:Size,LastModified:LastModified}'
    --output json
  )
  OBJECTS_JSON=$(aws s3api list-objects-v2 "${OBJECTS_ARGS[@]}" 2>/dev/null || true)

  KEY=$(printf '%s' "${OBJECTS_JSON:-null}" | jq -r '(. // [])
    | map(select(.Size > 0 and ((.Key | endswith("/")) | not)))
    | sort_by(.LastModified)
    | last
    | .Key // empty' 2>/dev/null || true)

  if [[ -z "$KEY" ]]; then
    echo "No evaluation result objects under s3://$RESULTS_BUCKET/$PREFIX yet."
    echo "(Expected until the evaluate Lambda has run at least once. The"
    echo " $PREFIX marker at the bucket root is not counted as a result.)"
    echo "Current contents:"
    aws s3api list-objects-v2 --region "$REGION" --bucket "$RESULTS_BUCKET" --prefix "$PREFIX" --query 'Contents[].[Key,Size,LastModified]' --output table 2>/dev/null || true
    echo
    echo "Section 7 below reports the prefix the Lambda is actually configured"
    echo "with; if it differs, this search looked in the wrong place. To"
    echo "trigger an evaluation without waiting for an upload:"
    echo "  aws lambda invoke --function-name $EVAL_FUNCTION_NAME \\"
    echo "    --region $REGION --cli-binary-format raw-in-base64-out \\"
    echo "    --payload '{\"ingestion_job_id\":\"<job-id>\"}' /dev/stdout"
  else
    echo "s3://$RESULTS_BUCKET/$KEY"
    # Captured then parsed, rather than piped: a truncated or non-JSON body
    # then reports an empty report instead of aborting under pipefail.
    REPORT=$(aws s3 cp "s3://$RESULTS_BUCKET/$KEY" - --region "$REGION" 2>/dev/null || true)
    printf '%s' "$REPORT" | jq '{aggregate: .aggregate, metadata: .metadata, zero_citation_items: ([.results[] | select(.citation_count == 0)] | length), errored_items: ([.results[] | select(.error != null)] | length), first_error: ([.results[] | select(.error != null) | .error] | first)}'
  fi
fi

echo
echo "== 6. Step Functions executions for this pipeline =="
SM_ARN=$(aws stepfunctions list-state-machines --region "$REGION" --query "stateMachines[?contains(name,'ingest-evaluate')].stateMachineArn | [0]" --output text 2>/dev/null || true)
SM_ARN=$(trim_cli "$SM_ARN")

if [[ -z "$SM_ARN" ]]; then
  echo "No ingest-evaluate state machine found in $REGION"
elif [[ "$SM_ARN" != arn:aws:states:* ]]; then
  # A malformed capture is reported rather than passed to the CLI, where it
  # would surface as a confusing ValidationException or, if it carried a
  # trailing null, ExecutionDoesNotExist for an execution that exists.
  echo "Resolved state machine ARN is not a valid ARN: '$SM_ARN'"
  echo "This is a capture problem, not a deployment problem. The bracket"
  echo "test below shows the raw value:"
  printf '  <%s>\n' "$SM_ARN"
else
  EXECUTIONS_JSON=$(aws stepfunctions list-executions --region "$REGION" --state-machine-arn "$SM_ARN" --max-results 5 --query 'executions[].[name,status,startDate,stopDate]' --output json 2>/dev/null || true)

  if [[ -z "$EXECUTIONS_JSON" || "$EXECUTIONS_JSON" == "[]" ]]; then
    echo "No executions yet for $SM_ARN"
  else
    printf '%s' "$EXECUTIONS_JSON" | jq -r '(["NAME","STATUS","STARTED","STOPPED"] | @tsv),
      (.[] | [(.[0] // "-"), (.[1] // "-"), (.[2] // "-"), (.[3] // "-")] | @tsv)' \
      | column -t -s $'\t'
  fi

  # --max-results, not --max-items: a server-side limit comes back already
  # limited, whereas --max-items is applied client-side and injects a
  # NextToken into the output, which renders as the literal "None" under
  # --output text and travels with the ARN.
  #
  # One field only: projecting a second field is the other way a capture ends
  # up as "<arn>\nNone", which is rejected as a single malformed name.
  NEWEST_ARN=$(aws stepfunctions list-executions --region "$REGION" --state-machine-arn "$SM_ARN" --max-results 1 --query 'executions[0].executionArn' --output text 2>/dev/null || true)
  NEWEST_ARN=$(trim_cli "$NEWEST_ARN")

  if [[ -z "$NEWEST_ARN" ]]; then
    echo
    echo "Could not resolve the newest execution ARN."
  elif [[ "$NEWEST_ARN" != arn:aws:states:* ]]; then
    echo
    echo "Newest execution ARN failed validation: '$NEWEST_ARN'"
  else
    NEWEST_NAME="${NEWEST_ARN##*:}"

    echo
    echo "-- newest execution detail --"
    echo "name: $NEWEST_NAME"

    DETAIL_ARGS=(
      --region "$REGION"
      --execution-arn "$NEWEST_ARN"
      --query '{status:status,error:error,cause:cause,startDate:startDate,stopDate:stopDate}'
      --output json
    )
    aws stepfunctions describe-execution "${DETAIL_ARGS[@]}" 2>/dev/null || {
      echo "describe-execution failed for:"
      printf '  <%s>\n' "$NEWEST_ARN"
    }

    echo
    echo "Reproduce with (single line on purpose -- a backslash continuation"
    echo "here is how an ARN picks up a second line):"
    echo "  aws stepfunctions describe-execution --region $REGION --execution-arn $NEWEST_ARN --query '{status:status,error:error,cause:cause}' --output json"
  fi

  # ORDER MATTERS, and the markers are nested: every revision contains the
  # previous revision's markers, so the newest test runs first. Testing the
  # oldest first would match the oldest generation and report an ancient
  # definition as current.
  #
  #   InitRestartCount   the restart-budget revision. Absent: a conflict
  #                      whose lock holder has already finished still waits
  #                      out the adopt budget and ends on NoRunningJobFound
  #                      instead of re-attempting startIngestionJob, so a
  #                      benign race still fails the execution.
  #   AdoptRunningJob    the conflict-adoption revision. Absent: a collision
  #                      still exhausts the retry budget and reports FAILED.
  #                      The adoption path has two generations and their
  #                      behaviours differ materially, so this branch is
  #                      split on the presence of the direct-list call:
  #                      the first generation called
  #                      aws-sdk:bedrockagent:listIngestionJobs inline, with
  #                      Filters + MaxResults + index, which was observed to
  #                      miss a running job that sat beyond the first page;
  #                      the second delegates the lookup to a small Lambda
  #                      that paginates the full list.
  #   NormalizeStart     the PascalCase normalisation, from the revision that
  #                      flattens startIngestionJob's response into $.job.
  #   ingestionJob.      a raw camelCase path, present only in the oldest
  #                      broken shape or in a hand-edited definition.
  #
  # The 'ingestionJob\.' test is deliberately placed LAST among the shape
  # tests: the fixed ASL documents the old camelCase path inside a Comment,
  # so a naive positive would report false positives against correct
  # deployments. Reaching it therefore requires NormalizeStart to be absent,
  # which only the broken generation or a hand edit satisfies.
  #
  # Every test is a grep over the deployed definition, so it describes what
  # will run next, not what has already run.
  echo
  echo "-- deployed definition check --"
  DEFINITION=$(aws stepfunctions describe-state-machine --region "$REGION" --state-machine-arn "$SM_ARN" --query definition --output text 2>/dev/null || true)

  # The current generation is identified STRUCTURALLY, by the ConflictException
  # catch carrying "ResultPath": null, rather than by a state name.
  #
  # InitRestartCount was the marker for "the budget is applied" until it turned
  # out not to be: that generation had the budget and lost it, because a catch
  # with no ResultPath replaces the state input, so $.restart was gone before
  # IncrementRestartCount read it. The execution then failed with States.Runtime
  # naming a missing JsonPath, which names no state a reader would connect to
  # the catch. Reporting "the budget is applied, so a States.Runtime failure is
  # NOT a revision problem" was therefore exactly wrong for that generation.
  #
  # "ResultPath": null appears once in the whole definition -- every other
  # ResultPath carries a path -- so the literal is a precise discriminator, and
  # it is the structural difference rather than a comment token that could be
  # left behind after a partial revert.
  if printf '%s' "$DEFINITION" | grep -q '"ResultPath": null'; then
    echo "deployed ASL discards the conflict error without replacing the"
    echo "state input (\"ResultPath\": null), so \$.restart survives the"
    echo "adoption path and IncrementRestartCount can count. The restart"
    echo "budget and the discovery Lambda are both applied, so a"
    echo "States.Runtime failure above is NOT a revision problem and the"
    echo "cause above is the real one."
  elif printf '%s' "$DEFINITION" | grep -q 'InitRestartCount'; then
    echo "deployed ASL contains InitRestartCount but NOT \"ResultPath\": null:"
    echo "the restart budget and the discovery Lambda are applied, but the"
    echo "ConflictException catch still replaces the state input, so"
    echo "\$.restart is gone by the time IncrementRestartCount reads it."
    echo "A collision whose lock holder has already finished therefore fails"
    echo "with States.Runtime naming \$.restart.count instead of re-attempting"
    echo "the start -- a revision problem, not contention. Run tofu apply."
  elif printf '%s' "$DEFINITION" | grep -q 'AdoptRunningJob'; then
    if printf '%s' "$DEFINITION" | grep -q 'aws-sdk:bedrockagent:listIngestionJobs'; then
      echo "deployed ASL has the first-generation adoption path: it calls"
      echo "listIngestionJobs directly with Filters + MaxResults + index,"
      echo "which was observed to miss a running job beyond the first page."
      echo "The execution will park on NoRunningJobFound while a job holds"
      echo "the lock. Run tofu apply to pick up the discovery Lambda and the"
      echo "restart budget."
    else
      echo "deployed ASL contains AdoptRunningJob but not InitRestartCount:"
      echo "the discovery Lambda is applied, but the restart budget is not."
      echo "A collision whose lock holder has already finished will wait out"
      echo "the adopt budget and end on NoRunningJobFound instead of"
      echo "re-attempting the start. Run tofu apply."
    fi
  elif printf '%s' "$DEFINITION" | grep -q 'NormalizeStart'; then
    echo "deployed ASL contains NormalizeStart but no adoption path, so a"
    echo "ConflictException still fails the execution. Run tofu apply to"
    echo "pick up the adoption and restart states."
  elif printf '%s' "$DEFINITION" | grep -q 'ingestionJob\.'; then
    echo "deployed ASL contains a raw camelCase path (ingestionJob.) and no"
    echo "NormalizeStart. The generic aws-sdk:bedrockagent integration returns"
    echo "PascalCase keys, so GetIngestionJob fails with States.Runtime about"
    echo "30 s into the execution and RunEvaluation is never reached."
  elif printf '%s' "$DEFINITION" | grep -q 'IngestionTimedOut'; then
    echo "deployed ASL has the polling cap but no normalisation state. Either"
    echo "the definition predates the casing fix, or it was edited by hand."
    echo "Run tofu apply and compare describe-state-machine against"
    echo "templates/ingest_evaluate.asl.json.tftpl."
  else
    echo "deployed ASL does NOT contain IngestionTimedOut: the ASL changes are"
    echo "not applied. A FAILED execution reports only a bare"
    echo "EvaluationFailed or IngestionFailed with no cause until you run"
    echo "tofu apply and start a new execution."
  fi
fi

echo
echo "== 7. Evaluate Lambda inputs =="
# The handler catches per-item exceptions, so a wrong model ARN, throttling or
# missing NAT egress still produces a report and a SUCCEEDED execution. A
# FAILED execution therefore means the failure is OUTSIDE the per-item try --
# the lambda:invoke call itself, load_golden_dataset(), s3.put_object(), or a
# crash at import. Everything below checks those in order, and also surfaces
# the two environment values (RESULTS_PREFIX, EVALUATION_NUMBER_OF_RESULTS)
# that decide where the report lands and what it is comparable against.
CONFIG_JSON=$(aws lambda get-function-configuration --region "$REGION" --function-name "$EVAL_FUNCTION_NAME" --query '{env:Environment.Variables,timeout:Timeout,codeSha:CodeSha256,lastModified:LastModified}' --output json 2>/dev/null || true)

if [[ -z "$CONFIG_JSON" ]]; then
  echo "Cannot read $EVAL_FUNCTION_NAME in $REGION; set EVAL_FUNCTION_NAME."
else
  printf '%s\n' "$CONFIG_JSON" | jq .

  # Three environment values read from the deployment rather than from this
  # shell. Kept separate from this script's own GOLDEN_DATASET_URI and
  # RESULTS_PREFIX because the two are easy to disagree about: the deployment
  # values live in tfvars, the script values on the command line, and only
  # the deployment values are read by the handler unless the execution
  # payload overrides them.
  LAMBDA_GOLDEN=$(printf '%s' "$CONFIG_JSON" | jq -r '.env.GOLDEN_DATASET_URI // empty')
  LAMBDA_RESULTS_PREFIX=$(printf '%s' "$CONFIG_JSON" | jq -r '.env.RESULTS_PREFIX // empty')
  LAMBDA_NUM_RESULTS=$(printf '%s' "$CONFIG_JSON" | jq -r '.env.EVALUATION_NUMBER_OF_RESULTS // empty')

  # The optional second dataset.
  #
  # Printed because the gate is decided at PLAN time: the ASL's
  # out_of_corpus_enabled flag is jsonencode(var.out_of_corpus_dataset_s3_uri
  # != null) interpolated into CheckOutOfCorpusConfigured's source, so a
  # deployment planned without the variable routes RunEvaluation straight to
  # PipelineSucceeded and never enters the second state. Nothing else in this
  # report -- or in section 5 -- would show that absence, because a disabled
  # second evaluation produces no artefact of any kind.
  #
  # Unset is a supported configuration, not a fault. Set is the interesting
  # case, which is why the existence probe below only runs for a set value.
  LAMBDA_OUT_OF_CORPUS=$(printf '%s' "$CONFIG_JSON" | jq -r '.env.OUT_OF_CORPUS_DATASET_URI // empty')

  echo
  echo "lambda golden dataset:    ${LAMBDA_GOLDEN:-<unset>}"
  echo "lambda results prefix:    ${LAMBDA_RESULTS_PREFIX:-<unset>}"
  echo "lambda number of results: ${LAMBDA_NUM_RESULTS:-<unset>}"
  echo "lambda out-of-corpus:     ${LAMBDA_OUT_OF_CORPUS:-<unset: second evaluation disabled>}"

  # Existence check for the second object, mirroring the golden-dataset one at
  # the end of this section. Read as the CALLER rather than the Lambda's role,
  # so this proves the object is where the URI says -- not that the Lambda may
  # read it. That grant is a separate Terraform change, scoped to the object
  # ARN derived from the same variable.
  #
  # Worth having separately because the failure is late and partial: the second
  # evaluation is its own Lambda invocation, so a missing object fails
  # RunOutOfCorpusEvaluation AFTER the primary report has been written. The
  # execution ends FAILED with the in-corpus report already in S3, which reads
  # as "both evaluations failed" unless you know the order.
  if [[ -n "$LAMBDA_OUT_OF_CORPUS" ]]; then
    OOC_REST="${LAMBDA_OUT_OF_CORPUS#s3://}"
    OOC_BUCKET="${OOC_REST%%/*}"
    OOC_KEY="${OOC_REST#*/}"

    echo
    if aws s3api head-object --region "$REGION" --bucket "$OOC_BUCKET" --key "$OOC_KEY" --query '{size:ContentLength,lastModified:LastModified}' --output json 2>/dev/null; then
      echo "out-of-corpus object exists and is readable by the current principal."
    else
      echo "out-of-corpus object is missing or not readable by the current principal."
      echo "The next run will write the in-corpus report and then fail the"
      echo "execution on the second invocation, so a FAILED status with a"
      echo "report present is this, not a broken pipeline."
    fi
  fi

  # --- golden dataset ---
  if [[ -z "$LAMBDA_GOLDEN" ]]; then
    echo
    echo "PROBLEM: GOLDEN_DATASET_URI is not set on the Lambda. The handler"
    echo "raises ValueError(\"golden_dataset_uri is required\") in that case,"
    echo "which fails the invocation and the execution."
  elif [[ "$LAMBDA_GOLDEN" == */ ]]; then
    # A trailing slash means a PREFIX. load_golden_dataset passes the key
    # straight to s3.get_object, which needs an object key, so this raises
    # NoSuchKey -- outside the per-item try, so the whole invocation fails and
    # RunEvaluation is caught into EvaluationFailed. The execution then stops
    # within a second of the polling wait, which is the signature to look for.
    echo
    echo "PROBLEM: GOLDEN_DATASET_URI ends with '/', so it is a prefix, not an"
    echo "object key. load_golden_dataset() calls s3.get_object with this key,"
    echo "which raises NoSuchKey -- outside the per-item try -- so the"
    echo "invocation fails and the execution ends EvaluationFailed about 30 s"
    echo "after starting (the polling wait) with no evaluation written."
    echo "Set var.golden_dataset_s3_uri to the full object URI, which also"
    echo "re-scopes the Lambda's s3:GetObject grant to that object:"
    echo "  s3://<bucket>/<prefix>/aws_rag_golden_dataset.jsonl"
  elif [[ -n "$GOLDEN_DATASET_URI" && "$LAMBDA_GOLDEN" != "$GOLDEN_DATASET_URI" ]]; then
    echo
    echo "script golden dataset: $GOLDEN_DATASET_URI"
    echo "The deployment and this script disagree. The handler reads the"
    echo "deployment value above unless the execution payload carries"
    echo "golden_dataset_uri, which the ASL does supply -- from the same"
    echo "variable. Treat a difference as a sign the tfvars value and this"
    echo "script disagree about the corpus."
  fi

  # --- results prefix ---
  #
  # The handler writes to f"{results_prefix.rstrip('/')}/...". If the
  # deployment value differs from this script's RESULTS_PREFIX, section 5
  # above searched the wrong prefix and its "no objects" message described
  # the script's guess, not the pipeline's behaviour.
  #
  # Trailing slashes are stripped on both sides for the comparison because
  # the module's own default carries one ("evaluation-results/") while the
  # root's does not ("evaluation-results"); after stripping they mean the
  # same thing, so a mismatch below is a real mismatch.
  if [[ -z "$LAMBDA_RESULTS_PREFIX" ]]; then
    echo
    echo "PROBLEM: RESULTS_PREFIX is not set on the Lambda, so the handler"
    echo "falls back to its own default 'evaluations/' (see RESULTS_PREFIX"
    echo "in evaluate/handler.py). Section 5 above looked under"
    echo "'${RESULTS_PREFIX%/}/' and would miss every report."
  elif [[ "${LAMBDA_RESULTS_PREFIX%/}" != "${RESULTS_PREFIX%/}" ]]; then
    echo
    echo "script results prefix:   ${RESULTS_PREFIX}"
    echo "lambda results prefix:   ${LAMBDA_RESULTS_PREFIX}"
    echo "After stripping trailing slashes these differ, so section 5 above"
    echo "searched a different prefix from the one the pipeline writes to."
    echo "Re-run with:"
    echo "  RESULTS_PREFIX='${LAMBDA_RESULTS_PREFIX%/}'"
  fi

  # --- number of results ---
  #
  # Recorded in every report's metadata as number_of_results, because it is
  # part of the measurement conditions: two reports at different widths are
  # not comparable. Printed here so any report-to-report comparison can be
  # checked against the deployment that produced each one.
  if [[ -z "$LAMBDA_NUM_RESULTS" ]]; then
    echo
    echo "note: EVALUATION_NUMBER_OF_RESULTS is not set on the Lambda, so the"
    echo "handler uses its own default of 5 (RETRIEVAL_NUMBER_OF_RESULTS in"
    echo "evaluate/handler.py)."
  elif [[ ! "$LAMBDA_NUM_RESULTS" =~ ^[0-9]+$ ]]; then
    echo
    echo "PROBLEM: EVALUATION_NUMBER_OF_RESULTS is not a non-negative integer:"
    echo "  '$LAMBDA_NUM_RESULTS'"
    echo "The handler calls int() on it at import, so the function raises"
    echo "before running any question, and every execution fails."
  elif (( LAMBDA_NUM_RESULTS < 1 || LAMBDA_NUM_RESULTS > 25 )); then
    echo
    echo "note: EVALUATION_NUMBER_OF_RESULTS is $LAMBDA_NUM_RESULTS, outside"
    echo "the 1-25 range the module's own validation enforces. The handler"
    echo "will still call RetrieveAndGenerate with it, but the value is"
    echo "outside what the module and its documentation describe as supported."
  fi
fi

if [[ -n "$GOLDEN_DATASET_URI" ]]; then
  GOLDEN_BUCKET_PART="${GOLDEN_DATASET_URI#s3://}"
  GOLDEN_BUCKET="${GOLDEN_BUCKET_PART%%/*}"
  GOLDEN_KEY="${GOLDEN_BUCKET_PART#*/}"

  echo
  echo "golden dataset: s3://$GOLDEN_BUCKET/$GOLDEN_KEY"
  # head-object is read as the caller, not the Lambda's role, so this proves
  # existence and readability separately from the Lambda's s3:GetObject grant
  # on local.golden_dataset_arn. A 404 here fails the job before any question
  # runs, in under a second, which matches a FAILED execution that stops about
  # 30 s after starting (the polling wait) rather than after a long run.
  if aws s3api head-object --region "$REGION" --bucket "$GOLDEN_BUCKET" --key "$GOLDEN_KEY" --query '{size:ContentLength,lastModified:LastModified,etag:ETag}' --output json 2>/dev/null; then
    echo "object exists and is readable by the current principal."
  else
    echo "object is missing or not readable by the current principal."
    echo "Either the URI is wrong or the bucket lives in another account. Note"
    echo "the Lambda's own grant is scoped to exactly this object (see"
    echo "local.golden_dataset_arn in modules/rag-pipeline/main.tf), so a"
    echo "corrected URI also changes the IAM policy."
  fi
fi
