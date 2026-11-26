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

Both bucket names are root outputs (see `README.d/09-outputs-and-security.md`),
so the export is one command each rather than a `tofu state show` pipeline:

~~~bash
DOCS_BUCKET=$(tofu output -raw documents_bucket_id)
RESULTS_BUCKET=$(tofu output -raw evaluation_results_bucket_id)

aws s3 sync "s3://$DOCS_BUCKET/"                       ./documents/
aws s3 sync "s3://$RESULTS_BUCKET/evaluation-results/" ./evaluation-results/
~~~

The five S3 buckets (userdata, model cache, state backup, documents,
evaluation results) do not set `force_destroy = true`, so a non-empty bucket
causes destroy to fail with a clear error rather than being silently
emptied — a final guard against the export above being skipped by mistake.

The persistent NAT EIP is released on destroy despite being stable across
applies. The pull-through secrets are force-deleted by default
(`secret_recovery_window_in_days = 0`), so a re-apply in the same account and
region succeeds immediately; raising that variable trades the immediate
reuse for a deletion safety net.

The ingest + evaluate pipeline destroys with the rest of the stack. SQS,
the DLQ and CloudWatch log groups all go with it; Step Functions executions
in progress at the time of destroy are terminated.
