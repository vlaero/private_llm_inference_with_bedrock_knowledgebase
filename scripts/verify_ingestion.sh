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
#   REGION              default ap-northeast-2
#   CLUSTER_ID          default: first cluster whose identifier contains
#                       "rag-cluster"
#   DB_NAME             default ragdb (module default database_name)
#   RESULTS_BUCKET      skip check 5 if unset. A bare name is expected; an
#                       ARN (or an ARN with a key appended) is trimmed to the
#                       name.
#   RESULTS_PREFIX      default evaluation-results
#   GOLDEN_DATASET_URI  used to pick a real question for the retrieval probe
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

set -euo pipefail

SELF="${BASH_SOURCE[0]:-}"
if [[ -n "$SELF" && -f "$SELF" ]] && grep -q $'\r' "$SELF"; then
  printf 'WARNING: %s contains CRLF line endings.\n' "$SELF" >&2
  printf '         Fix with: dos2unix %s   (or add *.sh text eol=lf to .gitattributes)\n' "$SELF" >&2
fi

command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }
command -v aws >/dev/null 2>&1 || { echo "the AWS CLI is required" >&2; exit 1; }

if [[ "$(aws --version 2>&1)" != aws-cli/2* ]]; then
  printf 'WARNING: AWS CLI v2 is required for --format-records-as; detected: %s\n' \
    "$(aws --version 2>&1)" >&2
fi

REGION="${REGION:-ap-northeast-2}"
KB_ID="${KB_ID:?set KB_ID to the knowledge base id}"
DS_ID="${DS_ID:?set DS_ID to the data source id}"
DB_NAME="${DB_NAME:-ragdb}"
RESULTS_PREFIX="${RESULTS_PREFIX:-evaluation-results}"
GOLDEN_DATASET_URI="${GOLDEN_DATASET_URI:-}"
QUERY="${QUERY:-}"

# Accept a bare name, a bare ARN, or an ARN with a key appended, and keep
# only the bucket. The Lambda's RESULTS_BUCKET variable is always the bare
# name (local.results_bucket_name), so this is defensive.
RESULTS_BUCKET="${RESULTS_BUCKET:-}"
RESULTS_BUCKET="${RESULTS_BUCKET#arn:aws:s3:::}"
RESULTS_BUCKET="${RESULTS_BUCKET%%/*}"

# Resolve the cluster by suffix rather than hard-coding a name: the identifier
# is project/environment-derived and differs per deployment.
if [[ -z "${CLUSTER_ID:-}" ]]; then
  CLUSTER_ID=$(aws rds describe-db-clusters --region "$REGION" --query "DBClusters[?contains(DBClusterIdentifier,'rag-cluster')].DBClusterIdentifier | [0]" --output text)
fi
if [[ -z "$CLUSTER_ID" || "$CLUSTER_ID" == "None" ]]; then
  echo "Could not resolve a RAG cluster in $REGION; set CLUSTER_ID explicitly." >&2
  exit 1
fi

# Two separate calls rather than one parsed line: --output text joins a list
# with tabs, and splitting that back apart is one more thing to get wrong.
CLUSTER_ARN=$(aws rds describe-db-clusters --region "$REGION" --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].DBClusterArn' --output text)
SECRET_ARN=$(aws rds describe-db-clusters --region "$REGION" --db-cluster-identifier "$CLUSTER_ID" --query 'DBClusters[0].MasterUserSecret.SecretArn' --output text)

if [[ -z "$SECRET_ARN" || "$SECRET_ARN" == "None" ]]; then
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
# No --sort-by / --sort-order here on purpose.
#
# ListIngestionJobs exposes sortBy (sole value STARTED_AT) and nothing else --
# there is no sortOrder parameter on this subcommand, unlike some other AWS
# list APIs. Passing --sort-order exits with:
#
#   Unknown options: --sort-order, DESCENDING
#
# (the CLI comma-joins the tokens it could not parse, which is why the flag
# and its value appear as one message.) The ordering is therefore done
# client-side over a small page, which also pins the meaning of [0] to
# "newest" regardless of what the service's default order is.
#
# to_string() around startedAt keeps sort_by() from erroring if a summary
# arrives without a startedAt -- sort_by requires the expression to yield a
# comparable value for every element, not just most of them.
JOBS_ARGS=(
  --region "$REGION"
  --knowledge-base-id "$KB_ID"
  --data-source-id "$DS_ID"
  --max-results 10
  --query 'reverse(sort_by(ingestionJobSummaries, &to_string(startedAt)))[0].{status:status,description:description,indexed:statistics.numberOfNewDocumentsIndexed,failed:statistics.numberOfDocumentsFailed,skipped:statistics.numberOfDocumentsSkipped,modified:statistics.numberOfModifiedDocumentsIndexed,scanned:statistics.numberOfDocumentsScanned,started:startedAt,updated:updatedAt}'
  --output json
)
LATEST_JOB=$(aws bedrock-agent list-ingestion-jobs "${JOBS_ARGS[@]}")
if [[ -z "$LATEST_JOB" || "$LATEST_JOB" == "null" ]]; then
  echo "No ingestion jobs found for data source $DS_ID in $REGION."
else
  printf '%s\n' "$LATEST_JOB"
fi
echo

echo "== 2. Row shape =="
sql "SELECT count(*) AS chunks,
            count(DISTINCT metadata->>'x-amz-bedrock-kb-source-uri') AS docs,
            min(vector_dims(vector)) AS min_dim,
            max(vector_dims(vector)) AS max_dim,
            count(*) FILTER (WHERE chunk IS NULL OR btrim(chunk) = '') AS empty_chunks,
            count(*) FILTER (WHERE metadata IS NULL) AS null_metadata,
            count(document_name) AS document_name_set
     FROM bedrock_integration.bedrock_kb;"

echo "== 2b. Chunk length distribution =="
sql "SELECT min(length(chunk)) AS min_len,
            percentile_cont(0.5) WITHIN GROUP (ORDER BY length(chunk))::int AS median_len,
            max(length(chunk)) AS max_len,
            count(*) FILTER (WHERE length(chunk) < 50) AS suspiciously_short
     FROM bedrock_integration.bedrock_kb;"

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
  # Tolerates both a missing object and a principal without s3:GetObject on
  # it: the probe then falls back to the default question instead of dying
  # under set -o pipefail.
  QUERY=$(aws s3 cp "$GOLDEN_DATASET_URI" - --region "$REGION" 2>/dev/null \
    | jq -r 'select(.question != null) | .question' 2>/dev/null \
    | head -1 || true)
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
  echo "RESULTS_BUCKET unset; skipping. Invoke the Lambda directly instead:"
  echo "  aws lambda invoke --function-name rag-pipeline-evaluate --region $REGION \\"
  echo "    --payload '{\"ingestion_job_id\":\"<job-id>\"}' \\"
  echo "    --cli-binary-format raw-in-base64-out /dev/stdout"
else
  # head-bucket distinguishes "wrong name" from "correct name, nothing in the
  # prefix yet" -- 403 means the bucket exists in another account, which the
  # list-objects call below would otherwise report as an empty prefix.
  if ! aws s3api head-bucket --region "$REGION" --bucket "$RESULTS_BUCKET" 2>/dev/null; then
    echo "Cannot read bucket '$RESULTS_BUCKET' in $REGION."
    echo "It may not exist (check the name), or belong to another account."
    echo "Compare against the Lambda's own value:"
    echo "  aws lambda get-function-configuration --function-name rag-pipeline-evaluate \\"
    echo "    --region $REGION --query 'Environment.Variables.RESULTS_BUCKET' --output text"
    RESULTS_BUCKET=""
  fi
fi

if [[ -n "$RESULTS_BUCKET" ]]; then
  # JMESPath sort_by() raises on a null Contents (empty prefix), and set -e
  # would abort the whole script on that. The || true keeps it a soft miss.
  KEY=$(aws s3api list-objects-v2 --region "$REGION" --bucket "$RESULTS_BUCKET" --prefix "${RESULTS_PREFIX%/}/" --query 'reverse(sort_by(Contents,&LastModified))[0].Key' --output text 2>/dev/null || true)
  if [[ -z "$KEY" || "$KEY" == "None" ]]; then
    echo "No objects under s3://$RESULTS_BUCKET/${RESULTS_PREFIX%/}/"
    echo "(Expected if no evaluation has run. The zero-byte folder marker"
    echo " evaluation-results/ at the bucket root does not match the prefix.)"
  else
    echo "s3://$RESULTS_BUCKET/$KEY"
    aws s3 cp "s3://$RESULTS_BUCKET/$KEY" - --region "$REGION" \
      | jq '{aggregate: .aggregate, metadata: .metadata, zero_citation_items: ([.results[] | select(.citation_count == 0)] | length), errored_items: ([.results[] | select(.error != null)] | length)}'
  fi
fi

echo
echo "== 6. Step Functions executions for this pipeline =="
SM_ARN=$(aws stepfunctions list-state-machines --region "$REGION" --query "stateMachines[?contains(name,'ingest-evaluate')].stateMachineArn | [0]" --output text 2>/dev/null || true)
if [[ -z "$SM_ARN" || "$SM_ARN" == "None" ]]; then
  echo "No ingest-evaluate state machine found in $REGION"
else
  aws stepfunctions list-executions --region "$REGION" --state-machine-arn "$SM_ARN" --max-items 5 --query 'executions[].[name,status,startDate,stopDate]' --output table
fi
