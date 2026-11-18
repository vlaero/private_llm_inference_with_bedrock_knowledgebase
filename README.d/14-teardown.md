## Teardown

~~~bash
tofu destroy -var-file=dev.tfvars
~~~

**There is no final snapshot.** `aws_rds_cluster.rag_db` sets
`skip_final_snapshot = true` unconditionally and no variable overrides it,
so the vector store is gone after destroy. The documents bucket and
evaluation-results bucket are also destroyed — export their contents first
if the corpus or the evaluation history matters, because re-ingest can only
recover from re-uploaded documents.

~~~bash
# Sync the corpus and evaluation history out before destroy.
DOCS_BUCKET=$(tofu state show module.documents_bucket.aws_s3_bucket.documents \
  | awk -F= '/^ *bucket +/ {gsub(/[" ]/,"",$2); print $2; exit}')
RESULTS_BUCKET=$(tofu state show \
  module.evaluation_results_bucket.aws_s3_bucket.evaluation-results \
  | awk -F= '/^ *bucket +/ {gsub(/[" ]/,"",$2); print $2; exit}')

aws s3 sync "s3://$DOCS_BUCKET/"                 ./documents/
aws s3 sync "s3://$RESULTS_BUCKET/evaluation-results/" ./evaluation-results/
~~~

The five S3 buckets (userdata, model cache, state backup, documents,
evaluation results) do not set `force_destroy = true`, so a non-empty bucket
causes destroy to fail with a clear error rather than being silently
emptied — a final guard against the export above being skipped by mistake.

The persistent NAT EIP is released on destroy despite being stable across
applies. The pull-through secrets enter a 30-day recovery window, which blocks
an immediate re-apply.

The ingest + evaluate pipeline destroys with the rest of the stack. SQS,
the DLQ and CloudWatch log groups all go with it; Step Functions executions
in progress at the time of destroy are terminated.
