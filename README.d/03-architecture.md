## Architecture

Interface endpoints attach to the private **app** subnets. The S3 gateway
endpoint — and DynamoDB, if you enable it — attaches to the private route tables
instead, so on a default apply there is exactly one gateway endpoint.

Aurora sits in the **database** subnets and is reached by the app tier over the
local VPC route on 5432. Bedrock never needs a route to the cluster: it writes
vectors through the RDS Data API, which is AWS-side and independent of where the
cluster lives.

The three S3 buckets on the right of the diagram are reached over the S3 gateway
endpoint, so they cost no NAT hop.

## Boot sequence

The launch template ships only `bootstrap-userdata.sh`, templated with three
values: userdata bucket, object key, region. Everything else is baked into the
fetched workload script at upload time.
