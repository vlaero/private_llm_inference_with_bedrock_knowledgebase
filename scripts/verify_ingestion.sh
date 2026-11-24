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
#   RESULTS_BUCKET      skip check 5 if unset
#   RESULTS_PREFIX      default evaluation-results
#   GOLDEN_DATASET_URI  used to pick a real question for the retrieval probe
#   QUERY               overrides the retrieval probe question outright
#
# The cluster must have the Data API enabled, which it does:
# enable_http_endpoint = true in modules/aurora-postgres-bedrock-knowledge-base.

set -euo pipefail

REGION="${REGION:-ap-northeast-2}"
KB_ID="${KB_ID:?set KB_ID to the knowledge base id}"
DS_ID="${DS_ID:?set DS_ID to the data source id}"
DB_NAME="${DB_NAME:-ragdb}"
RESULTS_BUCKET="${RESULTS_BUCKET:-}"
RESULTS_PREFIX="${RESULTS_PREFIX:-evaluation-results}"
GOLDEN_DATASET_URI="${GOLDEN_DATASET_URI:-}"

command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

# Resolve the cluster by suffix rather than hard-coding a name: the identifier
# is project/environment-derived and differs per deployment.
CLUSTER_ID="${CLUSTER_ID:-$(
  aws rds describe-db-clusters --region "$REGION" \
    --query "DBClusters[?contains(DBClusterIdentifier,'rag-cluster')].DBClusterIdentifier | [0]" \
    --output text
)}"
if [[ -z "$CLUSTER_ID" || "$CLUSTER_ID" == "None" ]]; then
  echo "Could not resolve a RAG cluster in $REGION; set CLUSTER_ID explicitly." >&2
  exit 1
fi

read -r CLUSTER_ARN SECRET_ARN < <(
  aws rds describe-db-clusters --region "$REGION" \
    --db-cluster-identifier "$CLUSTER_ID" \
    --query 'DBClusters[0].[DBClusterArn,MasterUserSecret.SecretArn]' \
    --output text
)

echo "cluster    : $CLUSTER_ID"
echo "region     : $REGION"
echo "database   : $DB_NAME"
echo

# One statement per call: the RDS Data API rejects multi-statement SQL, and
# each call is its own transaction, so a SET would not carry over anyway.
sql() {
  aws rds-data execute-statement \
    --region "$REGION" \
    --resource-arn "$CLUSTER_ARN" \
    --secret-arn "$SECRET_ARN" \
    --database "$DB_NAME" \
    --sql "$1" \
    --format-records-as JSON \
    --query 'formattedRecords' \
    --output text | jq .
}

echo "== 1. Ingestion job =="
aws bedrock-agent list-ingestion-jobs \
  --region "$REGION" \
  --knowledge-base-id "$KB_ID" \
  --data-source-id "$DS_ID" \
  --max-results 1 --sort-by STARTED_AT --sort-order DESCENDING \
  --query 'ingestionJobSummaries[0].{status:status,indexed:statistics.numberOfNewDocumentsIndexed,failed:statistics.numberOfDocumentsFailed,skipped:statistics.numberOfDocumentsSkipped,modified:statistics.numberOfModifiedDocumentsIndexed,started:startedAt,updated:updatedAt}' \
  --output json
echo

echo "== 2. Row shape =="
sql "SELECT count(*)                                                          AS chunks,
            count(DISTINCT metadata->>'x-amz-bedrock-kb-source-uri')           AS docs,
            min(vector_dims(vector))                                           AS min_dim,
            max(vector_dims(vector))                                           AS max_dim,
            count(*) FILTER (WHERE chunk IS NULL OR btrim(chunk) = '')          AS empty_chunks,
            count(*) FILTER (WHERE metadata IS NULL)                            AS null_metadata,
            count(document_name)                                               AS document_name_set
     FROM bedrock_integration.bedrock_kb;"

echo "== 2b. Chunk length distribution =="
sql "SELECT min(length(chunk))                                                  AS min_len,
            percentile_cont(0.5) WITHIN GROUP (ORDER BY length(chunk))::int     AS median_len,
            max(length(chunk))                                                 AS max_len,
            count(*) FILTER (WHERE length(chunk) < 50)                          AS suspiciously_short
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
QUERY="${QUERY:-}"
if [[ -z "$QUERY" && -n "$GOLDEN_DATASET_URI" ]]; then
  # First question in the golden set — a query the corpus is expected to answer.
  QUERY="$(aws s3 cp "$GOLDEN_DATASET_URI" - --region "$REGION" 2>/dev/null \
    | jq -r 'select(.question != null) | .question' | head -1)"
fi
QUERY="${QUERY:-How should I organise my AWS environment?}"
echo "query: $QUERY"

RETRIEVAL_QUERY="$(jq -cn --arg q "$QUERY" '{text:$q}')"
aws bedrock-agent-runtime retrieve \
  --region "$REGION" \
  --knowledge-base-id "$KB_ID" \
  --retrieval-query "$RETRIEVAL_QUERY" \
  --retrieval-configuration '{"vectorSearchConfiguration":{"numberOfResults":5}}' \
  --query 'retrievalResults[].{score:score,uri:location.s3Location.uri}' \
  --output table
echo

echo "== 5. Latest evaluation =="
if [[ -z "$RESULTS_BUCKET" ]]; then
  echo "RESULTS_BUCKET unset; skipping. Invoke the Lambda directly instead:"
  echo "  aws lambda invoke --function-name rag-pipeline-evaluate --region $REGION \\"
  echo "    --payload '{\"ingestion_job_id\":\"<job-id>\"}' \\"
  echo "    --cli-binary-format raw-in-base64-out /dev/stdout"
else
  KEY="$(aws s3api list-objects-v2 --region "$REGION" \
    --bucket "$RESULTS_BUCKET" \
    --prefix "${RESULTS_PREFIX%/}/" \
    --query 'reverse(sort_by(Contents,&LastModified))[0].Key' \
    --output text)"
  if [[ -z "$KEY" || "$KEY" == "None" ]]; then
    echo "No objects under s3://$RESULTS_BUCKET/${RESULTS_PREFIX%/}/"
  else
    echo "s3://$RESULTS_BUCKET/$KEY"
    aws s3 cp "s3://$RESULTS_BUCKET/$KEY" - --region "$REGION" \
      | jq '{aggregate: .aggregate, metadata: .metadata, zero_citation_items: ([.results[] | select(.citation_count == 0)] | length), errored_items: ([.results[] | select(.error != null)] | length)}'
  fi
fi

echo
echo "== 6. Step Functions executions for this pipeline =="
SM_ARN="$(aws stepfunctions list-state-machines --region "$REGION" \
  --query "stateMachines[?contains(name,'ingest-evaluate')].stateMachineArn | [0]" \
  --output text)"
if [[ -z "$SM_ARN" || "$SM_ARN" == "None" ]]; then
  echo "No ingest-evaluate state machine found in $REGION"
else
  aws stepfunctions list-executions --region "$REGION" \
    --state-machine-arn "$SM_ARN" --max-items 5 \
    --query 'executions[].[name,status,startDate,stopDate]' \
    --output table
fi
