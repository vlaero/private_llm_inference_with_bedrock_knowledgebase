## ECR pull-through cache

| Rule | Prefix | Upstream | Credential |
|---|---|---|---|
| Docker Hub | docker-hub | registry-1.docker.io | Secrets Manager |
| GHCR | ghcr | ghcr.io | Secrets Manager |
| ECR Public | ecr-public | public.ecr.aws | none |

Secrets are named `ecr-pullthroughcache/<prefix>` with a policy granting
`ecr.amazonaws.com` `GetSecretValue`, and each rule depends on its policy and
secret version. That ordering is load-bearing: without it the rule can validate
the credential before the policy exists and fail intermittently on a first
apply.

Operational notes:

- Secret names are not environment-scoped. Two deployments in the same account
  and region collide.
- Destroy schedules a 30-day recovery window, so an immediate re-apply fails
  with "scheduled for deletion". Force-delete or wait.
- Rotating a password writes a new secret version; no rule recreation needed.

## Database schema

~~~text
bedrock_integration.bedrock_kb
  id uuid primary key, chunk text not null, vector vector(n) not null, metadata jsonb

  bedrock_kb_vector_hnsw_idx   HNSW, vector_cosine_ops, m=16, ef_construction=64
  bedrock_kb_metadata_idx      GIN on metadata
  bedrock_kb_chunk_tsv_idx     GIN on to_tsvector('simple', chunk)
~~~

The tsvector index is mandatory: the RDS backend rejects a table with an
unindexed text column. The `simple` configuration is deliberate, since it
applies no stemming and no stop-word removal, so identifiers survive. It is part
of the index expression, so switching to `english` later needs a drop and
recreate plus a `schema_version` bump, because `IF NOT EXISTS` keys on the index
name only.

The `ALTER COLUMN ... TYPE vector(n)` statement is a deliberate re-assertion: a
no-op when the width matches, an error when it does not, since pgvector has no
cast between dimensions. That makes an unmigrated change fail here rather than
on every ingest.
