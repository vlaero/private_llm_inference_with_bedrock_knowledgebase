#!/bin/bash
set -ex

# Configuration
USERDATA_BUCKET="${userdata_bucket}"
SCRIPT_KEY="${userdata_script_key}"
REGION="${region}"

LOCAL_SCRIPT="/tmp/full-userdata.sh"

echo "Downloading full userdata script from s3://$${USERDATA_BUCKET}/$${SCRIPT_KEY}"
aws s3 cp "s3://$${USERDATA_BUCKET}/$${SCRIPT_KEY}" "$LOCAL_SCRIPT" --region $${REGION}

chmod +x "$LOCAL_SCRIPT"
echo "Executing full userdata script..."
exec "$LOCAL_SCRIPT"
