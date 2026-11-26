## Plan-time validators

Six `terraform_data` resources turn configuration mistakes into preconditions
rather than apply-time failures. Their messages are the fastest way to identify
what you got wrong:

| Resource | Enforces |
|---|---|
| `validate_db_subnets` (`modules/vpc`) | At least 2 AZs and 2 `private_db_subnets` when database subnets are enabled |
| `validate_vpc_endpoints` (`modules/vpc-endpoints`) | Known override keys, gateway endpoints have route tables, interface endpoints have subnets, no `private_dns` on a gateway, valid type |
| `validate_vpc_endpoints_sg` (`modules/platform/vpc-endpoints-sg`) | No duplicate source SG ids; port in 1-65535 |
| `validate_vector_dimension` (Aurora) | Model present in the dimension catalogue; chosen width is one the model can emit; width within 1-2000 |
| `validate_data_source_config` (Aurora) | `create_data_source = true` implies `data_source_bucket_arn` is set |
| `validate_golden_dataset_separation` (`modules/rag-pipeline`) | The golden dataset URI must not fall inside the ingestion bucket and prefix |

The last entry deserves explanation, because an earlier version of this stack
had no such guard and it is easy to violate by accident.

`inclusion_prefixes` on the data source is an allow-list with no deny form. So
if `golden_dataset_s3_uri` points into the documents bucket *and*
`ingestion_prefix` covers that path (or is empty, meaning the whole bucket),
the reference answers get embedded into `bedrock_kb` and become retrievable.
Every evaluation then scores the pipeline against text it was allowed to
retrieve — plausible-looking numbers measuring nothing.

The guard rejects that combination at plan time. It only applies when both
paths are in the same bucket; a dataset in a separate bucket is unreachable
by construction and needs no prefix discipline.
