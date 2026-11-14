## Teardown

~~~bash
tofu destroy -var-file=dev.tfvars
~~~

**There is no final snapshot.** `aws_rds_cluster.rag_db` sets
`skip_final_snapshot = true` unconditionally and no variable overrides it, so
destroying the stack permanently discards the vectors and any documents the
knowledge base has ingested. Export the documents bucket and re-ingest if you
need the corpus afterwards.

The persistent NAT EIP is released on destroy despite being stable across
applies. The pull-through secrets enter a 30-day recovery window, which blocks
an immediate re-apply.
