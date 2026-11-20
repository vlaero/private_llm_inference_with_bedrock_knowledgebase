#!/bin/bash
set -euo pipefail

# Configuration
USERDATA_BUCKET="${userdata_bucket}"
SCRIPT_KEY="${userdata_script_key}"
REGION="${region}"

LOCAL_SCRIPT="/tmp/full-userdata.sh"

# The bucket and the objects inside it are created by the same apply that
# launches this instance, and nothing in the dependency graph orders the ASG
# after the aws_s3_object resources (it depends on the launch template, which
# only needs the bucket's id). A first boot can therefore find the object not
# yet uploaded. Transient S3 errors have the same effect.
#
# Retry rather than abort: userdata runs once per boot, so a failure here
# leaves an instance that is running but unconfigured, and nothing else will
# retry it. The `until` condition is exempt from `set -e`, which is what makes
# the loop work.
attempt=1
max_attempts=10
until aws s3 cp "s3://$${USERDATA_BUCKET}/$${SCRIPT_KEY}" "$LOCAL_SCRIPT" --region "$REGION"; do
  if [ "$attempt" -ge "$max_attempts" ]; then
    echo "Failed to download s3://$${USERDATA_BUCKET}/$${SCRIPT_KEY} after $${attempt} attempts" >&2
    exit 1
  fi
  sleep $(( attempt * 5 ))
  attempt=$(( attempt + 1 ))
done

chmod +x "$LOCAL_SCRIPT"
echo "Executing full userdata script..."
exec "$LOCAL_SCRIPT"
