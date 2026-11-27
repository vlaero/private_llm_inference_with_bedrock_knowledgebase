Two independent guards make a first apply safe:

- `aws_launch_template.spot` declares `depends_on` on all three
  `aws_s3_object` resources, because `templatefile()` only reads
  `aws_s3_bucket.userdata.id`, which resolves before any object is written.
- The fetch retries up to 10 times, sleeping `attempt x 5` seconds — about 225
  seconds total. This covers transient S3 errors and any ordering the graph
  cannot express on its own.

The script chosen is decided at plan time:

| llm_framework | asg_instance_types[0] | Script |
|---|---|---|
| `ollama` | any | `userdata.sh` |
| `vllm` | starts with `inf2.` | `userdata-vllm-neuron.sh` |
| `vllm` | anything else | `userdata-vllm.sh` |

All three are uploaded regardless of which is selected, so switching
`llm_framework` does not require repopulating the bucket.
