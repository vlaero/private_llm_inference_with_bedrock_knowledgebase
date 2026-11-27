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
- `secret_recovery_window_in_days` defaults to 0, so `tofu destroy`
  force-deletes the secret and the name is immediately reusable. A non-zero
  value (AWS accepts 7-30) trades that for a deletion safety net but blocks
  an immediate re-apply with "scheduled for deletion" until you force-delete
  or wait.
- Rotating a password writes a new secret version; no rule recreation needed.

## Database schema

~~~text
bedrock_integration.bedrock_kb
  id uuid primary key,
  chunk text not null,
  vector vector(n) not null,
  metadata jsonb,
  document_name text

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

`document_name` is not part of the field mapping the knowledge base declares —
that block has four slots and this is not one of them. Bedrock populates it
from the source object's key regardless, and pgvector rejected every insert
with `SQLState: 42703` until the column existed. The schema-add was
`schema_version = 3`. The same column is what `location.s3Location.uri` in a
Retrieve response is built from, so it is not cosmetic. The `metadata` column
holds the sidecar fields (typically `sourceUrl`), not the identity, which is
why a "count distinct documents" query must read `document_name`.
