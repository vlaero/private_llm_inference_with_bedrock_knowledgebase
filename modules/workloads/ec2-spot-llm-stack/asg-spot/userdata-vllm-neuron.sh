#!/bin/bash
set -euo pipefail
trap 'echo "ERROR: Command \"$BASH_COMMAND\" failed at line $LINENO with exit code $?" >> /var/log/user-data-error.log' ERR
start=`date +%s`

# Variables passed from Terraform
BUCKET="${s3_bucket}"
LLM_FRAMEWORK="${llm_framework}"
LLM_MODEL="${llm_model}"
MODEL_CACHE_BUCKET="${model_cache_bucket}"
OPENCLAW_TEMPERATURE="${openclaw_temperature}"
OPENCLAW_MAX_TOKENS="${openclaw_max_tokens}"
TF_NAME_PREFIX="${name_prefix}"
DOCKERHUB_ECR_URL="${dockerhub_ecr_url}"
GITHUB_ECR_URL="${github_ecr_url}"
ECR_PUBLIC_ECR_URL="${ecr_public_ecr_url}"
MODEL_VOLUME_SIZE="${model_volume_size}"
MODEL_VOLUME_IOPS="${model_volume_iops}"
MODEL_VOLUME_THROUGHPUT="${model_volume_throughput}"

# vLLM Configuration Variables
VLLM_QUANTIZATION="${vllm_quantization}"           # e.g. "awq", "awq_marlin", "fp8", "int8", or empty
VLLM_DTYPE="${vllm_dtype}"                         # e.g. "bfloat16", "float16", "float32"
VLLM_KV_CACHE_DTYPE="${vllm_kv_cache_dtype}"       # e.g. "fp8", "fp16", "auto"
VLLM_ENFORCE_EAGER="${vllm_enforce_eager}"         # "true" or "false"

#
VLLM_PORT=8000
VLLM_LOCAL_DIR="/data/vllm"
NEURON_CACHE="$${VLLM_LOCAL_DIR}/neuron-compile-cache"
S3_NEURON_BUCKET="s3://$${MODEL_CACHE_BUCKET}/neuron-cache"

# ===================== vLLM Model Name Validation =====================
echo "Validating LLM_MODEL for vLLM: $${LLM_MODEL}"

if [ -z "$${LLM_MODEL}" ]; then
  echo "ERROR: LLM_MODEL variable is empty!" | tee -a /var/log/user-data-error.log
  echo "vLLM requires a valid Hugging Face model ID (e.g. Qwen/Qwen2.5-14B-Instruct)" | tee -a /var/log/user-data-error.log
  exit 1
fi

# Check for common Ollama-style naming (contains ':' )
if echo "$${LLM_MODEL}" | grep -q ":"; then
  echo "ERROR: Invalid model name for vLLM: '$${LLM_MODEL}'" | tee -a /var/log/user-data-error.log
  cat << EOF | tee -a /var/log/user-data-error.log
---
This looks like an Ollama model tag (e.g. qwen3:14b).

vLLM requires a full Hugging Face repository ID.

Examples:
  • Qwen/Qwen2.5-14B-Instruct
  • meta-llama/Llama-3.1-70B-Instruct
  • mistralai/Mixtral-8x22B-Instruct-v0.1

Please update your Terraform variable 'llm_model' to use a valid HF model ID.
---
EOF
  exit 1
fi

# Basic validation for Hugging Face repo format
if ! echo "$${LLM_MODEL}" | grep -qE '^[A-Za-z0-9][A-Za-z0-9_.-]{0,90}/[A-Za-z0-9][A-Za-z0-9_.-]{0,90}$|^[A-Za-z0-9][A-Za-z0-9_.-]{0,90}$'; then
  echo "WARNING: Model name '$${LLM_MODEL}' does not match typical Hugging Face format." | tee -a /var/log/user-data-error.log
  echo "Proceeding anyway, but this may fail..." | tee -a /var/log/user-data-error.log
fi

echo "✅ Model name validation passed for vLLM."

echo "=== Spot Instance Startup (vLLM mode) - Inferentia2 / Neuron - $(date) ==="
echo "Using model: $${LLM_MODEL}"
echo "Framework : vLLM"

# IMDSv2
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)
AZ=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/availability-zone)
REGION="$${AZ%?}"
BACKUP_KEY="environments/$${TF_NAME_PREFIX}/openclaw-backup.tar.gz"

echo "Instance ID: $${INSTANCE_ID}"

if [ -f /etc/os-release ]; then
  . /etc/os-release
  if [[ "$ID" == "amzn" ]]; then
    echo "Amazon Linux detected"
    # Optimization: Accelerate network mirror downloads
    echo "max_parallel_downloads=10" >> /etc/dnf/dnf.conf
    
    dnf update -y
    dnf install -y jq curl-minimal docker
    systemctl enable --now docker
    
    # === Neuron SDK Installation (if missing) ===
    echo "Checking for AWS Neuron components..."
    if ! command -v neuron-ls &> /dev/null || ! ls /dev/neuron* > /dev/null 2>&1; then
      echo "Neuron components not found. Installing AWS Neuron SDK..."

      # Add Neuron repository
      tee /etc/yum.repos.d/neuron.repo > /dev/null <<EOF
[neuron]
name=Neuron YUM Repository
baseurl=https://yum.repos.neuron.amazonaws.com
enabled=1
gpgcheck=1
gpgkey=https://yum.repos.neuron.amazonaws.com/GPG-PUB-KEY-AMAZON-AWS-NEURON.PUB
metadata_expire=0
EOF

      # Explicitly trust the GPG key on the host
      rpm --import https://yum.repos.neuron.amazonaws.com/GPG-PUB-KEY-AMAZON-AWS-NEURON.PUB

      dnf clean all
      dnf install -y aws-neuronx-dkms aws-neuronx-collectives aws-neuronx-runtime-lib aws-neuronx-tools
      echo "✅ Neuron SDK installed."
    else
      echo "✅ Neuron components already present."
    fi

    # Restart Docker to pick up Neuron devices
    systemctl restart docker
  elif [[ "$ID" == "ubuntu" || "$ID" == "debian" ]]; then
    echo "Debian/Ubuntu detected"
    echo "WARNING: This Neuron script is optimized for Amazon Linux 2023. Debian/Ubuntu support is limited."
    apt-get update -y
    apt-get install -y awscli jq curl docker.io
    systemctl enable --now docker
  fi
fi

# Spot interruption monitor
cat > /usr/local/bin/spot-monitor.sh << 'EOF'
#!/bin/bash
set -euo pipefail
while true; do
  TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || echo "")
  if [ -n "$TOKEN" ]; then
    if curl -s -H "X-aws-ec2-metadata-token: $TOKEN" -m 3 http://169.254.169.254/latest/meta-data/spot/instance-action > /dev/null 2>&1; then
      echo "[$(date)] [SPOT WARNING] Interruption notice received!"
      INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)
      tar -czf /tmp/spot-emergency-backup.tar.gz -C /data openclaw 2>/dev/null || true
      aws s3 cp /tmp/spot-emergency-backup.tar.gz "s3://$${BUCKET}/instances/$${INSTANCE_ID}/emergency-backup-$(date +%s).tar.gz" --no-progress || true
      rm -f /tmp/spot-emergency-backup.tar.gz
      echo "[$(date)] Emergency backup completed."
    fi
  fi
  sleep 5
done
EOF
chmod +x /usr/local/bin/spot-monitor.sh
nohup /usr/local/bin/spot-monitor.sh > /var/log/spot-monitor.log 2>&1 &

# Storage Setup
ROOT_PARTITION=$(lsblk -nlpo NAME,MOUNTPOINT | awk '$2=="/"{print $1}')
ROOT_DISK=$(lsblk -nlo PKNAME "$ROOT_PARTITION" | head -n1)
if [ -z "$ROOT_DISK" ]; then ROOT_DISK=$(basename "$ROOT_PARTITION"); fi

DATA_DEVICE=$(lsblk -dnlpo NAME | grep -v "$ROOT_DISK" | head -n1)

if [ -n "$DATA_DEVICE" ]; then
  echo "Found additional volume: $DATA_DEVICE"
  if ! mountpoint -q /data; then
    if ! blkid "$DATA_DEVICE" > /dev/null 2>&1; then
      mkfs -t ext4 -F "$DATA_DEVICE"
    fi
    mkdir -p /data
    mount "$DATA_DEVICE" /data
    DATA_UUID=$(blkid -s UUID -o value "$DATA_DEVICE")
    echo "UUID=$${DATA_UUID} /data ext4 defaults,nofail,discard 0 2" >> /etc/fstab
    echo "/data/docker /var/lib/docker none bind 0 0" >> /etc/fstab
  fi
  mkdir -p /data/docker /data/openclaw/agents/main/agent /data/openclaw/workspace
  mkdir -p $${VLLM_LOCAL_DIR} $${NEURON_CACHE}

  # =============================================
  # Robust Volume ID Detection using known characteristics
  # =============================================
  echo "Detecting model storage EBS volume..."

  echo "Looking for volume with size=$${MODEL_VOLUME_SIZE}GB, IOPS=$${MODEL_VOLUME_IOPS}, Throughput=$${MODEL_VOLUME_THROUGHPUT}"

  VOLUME_ID=$(aws ec2 describe-volumes \
    --filters \
      "Name=attachment.instance-id,Values=$${INSTANCE_ID}" \
      "Name=volume-type,Values=gp3" \
      "Name=size,Values=$${MODEL_VOLUME_SIZE}" \
    --query "Volumes[0].VolumeId" \
    --output text 2>/dev/null || echo "None")

  # Fallback: Match by IOPS (if size filter doesn't work)
  if [ "$VOLUME_ID" = "None" ] || [ -z "$VOLUME_ID" ]; then
    VOLUME_ID=$(aws ec2 describe-volumes \
      --filters \
        "Name=attachment.instance-id,Values=$${INSTANCE_ID}" \
        "Name=volume-type,Values=gp3" \
      --query "Volumes[?Iops == \`$${MODEL_VOLUME_IOPS}\`].VolumeId" \
      --output text 2>/dev/null || echo "None")
  fi

  if [ -n "$VOLUME_ID" ] && [ "$VOLUME_ID" != "None" ]; then
    echo "✅ Found model storage volume: $VOLUME_ID"
    export MODEL_VOLUME_ID="$VOLUME_ID"
  else
    echo "⚠️ Could not find model volume by characteristics"
    export MODEL_VOLUME_ID=""
  fi

  systemctl stop docker || true
  mv /var/lib/docker /data/docker 2>/dev/null || true
  mkdir -p /var/lib/docker
  mount --bind /data/docker /var/lib/docker
  systemctl start docker
else
  echo "Warning: No additional volume found."
  mkdir -p /data/openclaw/agents/main/agent /data/openclaw/workspace
  mkdir -p $${VLLM_LOCAL_DIR}
fi
chmod -R 755 /data

# Optimizations
sysctl -w vm.overcommit_memory=1
echo "vm.overcommit_memory = 1" >> /etc/sysctl.conf

# ==============================================================================
# CREATING EMERGENCY MEMORY BUFFER (Prevent JIT Compilation OOM)
# ==============================================================================
echo "Creating temporary 16GB swap space on host storage..."
fallocate -l 16G /swapfile
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile

# Create shared network topology to insulate routes
docker network create agent-framework-net || true

# Log into AWS ECR
ECR_DOMAIN=$(echo "$${ECR_PUBLIC_ECR_URL}" | cut -d'/' -f1)
aws ecr get-login-password --region $${REGION} | docker login --username AWS --password-stdin $ECR_DOMAIN

current_time=`date +%s`
runtime=$((current_time-start))
echo "Elapsed time: $${runtime} seconds"

# ===================== vLLM with Advanced Options =====================
# Convert model name to HF cache folder format (e.g., models--meta-llama--Llama-3-8b-Instruct)
HF_FOLDER="models--$${LLM_MODEL//\//--}"
S3_BUCKET="s3://$${MODEL_CACHE_BUCKET}/hf-cache"
LOCAL_CACHE="$${VLLM_LOCAL_DIR}/hub"

echo "Checking S3 for cached version of $LLM_MODEL on S3..."

# Check if the model folder already exists in S3
if aws s3 ls "$S3_BUCKET/$HF_FOLDER/" > /dev/null 2>&1; then
    echo "Model found in S3! Downloading to local cache..."
    mkdir -p "$LOCAL_CACHE/$HF_FOLDER"
    aws s3 sync "$S3_BUCKET/$HF_FOLDER" "$LOCAL_CACHE/$HF_FOLDER"
    echo "S3 sync complete."

    # # Attempt to sync neuron compile cache
    aws s3 sync $${S3_NEURON_BUCKET} $${NEURON_CACHE}

    SHOULD_UPLOAD=false
else
    echo "Model not found in S3. It will be downloaded from Hugging Face Hub at startup."
    # Mark a flag so we know we need to upload it later
    SHOULD_UPLOAD=true
fi

# --- NEW PATH RESOLUTION LOGIC ---
# If the cache exists locally, find the actual snapshot directory containing the config files
if [ -d "$LOCAL_CACHE/$HF_FOLDER/snapshots" ]; then
    SNAPSHOT_DIR=$(ls -d $LOCAL_CACHE/$HF_FOLDER/snapshots/* 2>/dev/null | head -n 1)
    if [ -n "$SNAPSHOT_DIR" ]; then
        # Extract just the hash folder name (e.g. 1234abcd...)
        SNAPSHOT_HASH=$(basename "$SNAPSHOT_DIR")
        CONTAINER_MODEL_PATH="/root/.cache/huggingface/hub/$HF_FOLDER/snapshots/$SNAPSHOT_HASH"
        echo "Resolved local model target path for container: $CONTAINER_MODEL_PATH"
    else
        CONTAINER_MODEL_PATH="$${LLM_MODEL}"
    fi
else
    # Fallback if your S3 cache is completely empty or unstructured yet
    CONTAINER_MODEL_PATH="$${LLM_MODEL}"
fi
# ---------------------------------

echo "Preparing Containerized vllm Engine - Neuron optimised..."

echo "Detecting hw capabilities for tuning..."

# ===================== Neuron Hardware Detection =====================
echo "Detecting AWS Neuron / Inferentia2 hardware..."

HAS_NEURON=false
NEURON_CORES=0
NEURON_DEVICES=""
# Primary method: Parse neuron-ls output

if command -v neuron-ls >/dev/null 2>&1; then
  echo "Running neuron-ls..."
  neuron-ls > /tmp/neuron-ls.txt 2>&1 || true
  if grep -q "NEURON DEVICE" /tmp/neuron-ls.txt || grep -q "inf2" /tmp/neuron-ls.txt; then
    HAS_NEURON=true
# Robust parsing for this exact table format
    NEURON_CORES=$(awk -F'\\|' '
      /^[ |]*[0-9]/ {
        gsub(/ /, "", $0)      # remove all spaces
        split($0, a, "|")
        print a[3]             # Third column is NEURON CORES
        exit
      }
    ' /tmp/neuron-ls.txt)
    # Fallback parsing methods
    if [ -z "$NEURON_CORES" ] || [ "$NEURON_CORES" = "0" ]; then
      NEURON_CORES=$(grep -oE '\| *[0-9]+ *\|' /tmp/neuron-ls.txt | head -n1 | grep -oE '[0-9]+' || echo "2")
    fi
    echo "✅ AWS Inferentia2 detected with $${NEURON_CORES} NeuronCores"
  fi
fi
# Fallback: Check for device files
if [ "$HAS_NEURON" = false ] && ls /dev/neuron* >/dev/null 2>&1; then
  HAS_NEURON=true
  NEURON_CORES=$(ls /dev/neuron* | wc -l)
  echo "✅ Detected via /dev/neuron* files ($${NEURON_CORES} devices)"
fi
# Build device flags
for dev in /dev/neuron*; do
  if [ -e "$dev" ]; then
    NEURON_DEVICES="$NEURON_DEVICES --device=$dev"
  fi
done
if [ "$HAS_NEURON" = false ]; then
  echo "ERROR: No Inferentia2 hardware detected." | tee -a /var/log/user-data-error.log
  exit 1
fi

# Device flags for all Neuron devices
NEURON_DEVICES=""
for dev in /dev/neuron*; do
  NEURON_DEVICES="$NEURON_DEVICES --device=$dev"
done

# Resource tuning
MAX_MODEL_LEN=2048
TENSOR_PARALLEL_SIZE=1   # Adjust based on model + instance size
if [ "$${OPENCLAW_MAX_TOKENS}" -gt "$${MAX_MODEL_LEN}" ]; then
  echo "⚠️ OPENCLAW_MAX_TOKENS ($${OPENCLAW_MAX_TOKENS}) exceeds model limit ($${MAX_MODEL_LEN}). Capping it."
  OPENCLAW_MAX_TOKENS=$${MAX_MODEL_LEN}
fi

if [ "$NEURON_CORES" -ge 4 ]; then
  TENSOR_PARALLEL_SIZE=2
  MAX_MODEL_LEN=24576
elif [ "$NEURON_CORES" -ge 8 ]; then
  TENSOR_PARALLEL_SIZE=4
  MAX_MODEL_LEN=32768
fi

DOCKER_FLAGS=""
VLLM_ARGS=""

echo "Launching vLLM on Neuron with TP=$${TENSOR_PARALLEL_SIZE}, Cores=$${NEURON_CORES}"

# =============================================
# Determine best vLLM tool-call-parser based on model name
# =============================================
echo "Determining optimal vLLM tool call parser for model: $${LLM_MODEL}"

# 1. Handle Distilled DeepSeek models first by checking their base architecture
if [[ "$${LLM_MODEL}" == *"deepseek-r1-distill-qwen"* || "$${LLM_MODEL}" == *"deepseek"* && "$${LLM_MODEL}" == *"qwen"* ]]; then
  # It's a DeepSeek Qwen-distill model (like your 14B) -> treats as Qwen2.5
  TOOL_CALL_PARSER="hermes"
elif [[ "$${LLM_MODEL}" == *"deepseek-r1-distill-llama"* || "$${LLM_MODEL}" == *"deepseek"* && "$${LLM_MODEL}" == *"llama"* ]]; then
  # It's a DeepSeek Llama-distill model -> treats as Llama3
  TOOL_CALL_PARSER="llama3_json"

# 2. Handle Native/Base DeepSeek Models (V3 / R1 Full)
elif [[ "$${LLM_MODEL}" == *"deepseek"* || "$${LLM_MODEL}" == *"DeepSeek"* ]]; then
  # Native DeepSeek V3/R1 architectures use deepseek_v3 in modern vLLM
  TOOL_CALL_PARSER="deepseek_v3"

# 3. Standard Model Logic
elif [[ "$${LLM_MODEL}" == *"qwen"* ]]; then
  if [[ "$${LLM_MODEL}" == *"qwen3"* || "$${LLM_MODEL}" == *"Qwen3"* ]]; then
    TOOL_CALL_PARSER="qwen3_xml"
  else
    TOOL_CALL_PARSER="hermes"           # Qwen2 / Qwen2.5
  fi
elif [[ "$${LLM_MODEL}" == *"llama"* || "$${LLM_MODEL}" == *"Llama"* ]]; then
  if [[ "$${LLM_MODEL}" == *"3.1"* || "$${LLM_MODEL}" == *"3.2"* ]]; then
    TOOL_CALL_PARSER="llama3_json"
  else
    TOOL_CALL_PARSER="hermes"
  fi
elif [[ "$${LLM_MODEL}" == *"mistral"* || "$${LLM_MODEL}" == *"Mixtral"* ]]; then
  TOOL_CALL_PARSER="mistral"
elif [[ "$${LLM_MODEL}" == *"gemma"* ]]; then
  TOOL_CALL_PARSER="gemma"
elif [[ "$${LLM_MODEL}" == *"phi"* || "$${LLM_MODEL}" == *"Phi"* ]]; then
  TOOL_CALL_PARSER="hermes"
elif [[ "$${LLM_MODEL}" == *"command-r"* ]]; then
  TOOL_CALL_PARSER="cohere"
else
  TOOL_CALL_PARSER="hermes"           # Safe default for unknown models
fi

echo "Selected tool-call-parser: $${TOOL_CALL_PARSER} for model $${LLM_MODEL}"

# Build vLLM arguments (passed AFTER the image)
if [ -n "$${VLLM_QUANTIZATION}" ] && [ "$${VLLM_QUANTIZATION}" != "none" ]; then
  VLLM_ARGS="$VLLM_ARGS --quantization $${VLLM_QUANTIZATION}"
fi
if [ -n "$${VLLM_DTYPE}" ]; then
  VLLM_ARGS="$VLLM_ARGS --dtype $${VLLM_DTYPE}"
fi
if [ -n "$${VLLM_KV_CACHE_DTYPE}" ]; then
  VLLM_ARGS="$VLLM_ARGS --kv-cache-dtype $${VLLM_KV_CACHE_DTYPE}"
fi
if [ "$${VLLM_ENFORCE_EAGER}" = "true" ]; then
  VLLM_ARGS="$VLLM_ARGS --enforce-eager"
fi

#echo "vLLM Args: $VLLM_ARGS"

image_name="public.ecr.aws/neuron/pytorch-inference-vllm-neuronx:0.16.0-neuronx-py312-sdk2.30.0-ubuntu24.04"
# Pull the container image via the cache
#docker pull $${ECR_PUBLIC_ECR_URL}/$${image_name}
docker pull $${image_name}

echo "Launching $${LLM_FRAMEWORK} container engine..."
docker run -d \
  --name vllm-engine \
  $${NEURON_DEVICES} \
  --network agent-framework-net \
  --restart unless-stopped \
  -p 8000:8000 \
  -v $${VLLM_LOCAL_DIR}:/root/.cache/huggingface:z \
  -v /data/vllm/neuron-compile-cache:/var/tmp/neuron-compile-cache:z \
  --shm-size=8g \
  -e NEURON_RT_NUM_CORES=$${NEURON_CORES} \
  -e VLLM_TARGET_DEVICE=neuron \
  -e VLLM_NEURON_FRAMEWORK="neuronx-distributed-inference" \
  $${image_name} \
  python3 -m vllm.entrypoints.openai.api_server \
  --port 8000 \
  --model "$${LLM_MODEL}" \
  --max-model-len $${MAX_MODEL_LEN} \
  --tensor-parallel-size $${TENSOR_PARALLEL_SIZE} \
  --block-size 8 \
  --no-enable-prefix-caching \
  --enable-auto-tool-choice \
  --tool-call-parser "$${TOOL_CALL_PARSER}" \
  --max-num-seqs 1 \
  --served-model-name "$${LLM_MODEL}" \
  --no-enable-chunked-prefill
#  $VLLM_ARGS

#  $${ECR_PUBLIC_ECR_URL}/$${image_name} \\
# # Have also removed the following line:
# --model "$${LLM_MODEL}" \
# =============================================
# Wait for vLLM to be fully ready
# =============================================
echo "Waiting for containerized $${LLM_FRAMEWORK} API endpoint to stabilize..."

MAX_WAIT=150
WAIT_INTERVAL=6

for i in $(seq 1 $MAX_WAIT); do
    # Use a more defensive curl that doesn't fail the script on connection error
    RESPONSE=$(curl -s -m 5 -w "\n%%{http_code}" "http://localhost:$${VLLM_PORT}/v1/models" || echo "000")
    HTTP_CODE=$(echo "$RESPONSE" | tail -n 1)
    BODY=$(echo "$RESPONSE" | head -n -1)

    echo "Attempt $i/$${MAX_WAIT}: HTTP $${HTTP_CODE}"

    if [[ "$HTTP_CODE" == "200" ]]; then
        MODEL_COUNT=$(echo "$BODY" | jq -r '.data | length' 2>/dev/null || echo 0)
        if [[ $MODEL_COUNT -gt 0 ]]; then
            echo "✅ vLLM is ready! ($${MODEL_COUNT} model(s) loaded)"

            # If we downloaded model artifacts from the internet, sync the cache up to S3 now
            if [ "$SHOULD_UPLOAD" = true ]; then
              echo "Backing up downloaded model to S3 for future deployments..."
              # CRITICAL: We only sync the specific model folder we just downloaded, following symlinks
              aws s3 sync "$LOCAL_CACHE/$HF_FOLDER" "$S3_BUCKET/$HF_FOLDER" --follow-symlinks
              echo "Backup to S3 complete. Future startups will be fast!"
            fi

            # # Attempt to sync neuron compile cache
            echo "Synching neuron-complile-cache with S3.."
            aws s3 sync $${NEURON_CACHE} $${S3_NEURON_BUCKET}

            # ==============================================================================
            # CLEANUP EMERGENCY MEMORY BUFFER
            # ==============================================================================
            echo "🛑 vLLM is stable and artifacts are backed up. Tearing down swap space..."
            sudo swapoff /swapfile
            sudo rm -f /swapfile
            echo "🎉 Host memory profile restored to standard limits."

            break
        fi
    fi

    sleep $WAIT_INTERVAL
done

if [[ $i -eq $MAX_WAIT ]]; then
    echo "⚠️  Warning: Timed out waiting for vLLM to be ready. Continuing anyway..."
fi

current_time=`date +%s`
runtime=$((current_time-start))
echo "Elapsed time: $${runtime} seconds"

# =============================================
# Restore OpenClaw State (excluding config)
# =============================================
echo "Checking for OpenClaw state backup..."
if aws s3 ls "s3://$${BUCKET}/$${BACKUP_KEY}" > /dev/null 2>&1; then
  echo "Restoring OpenClaw state (excluding config)..."
  aws s3 cp "s3://$${BUCKET}/$${BACKUP_KEY}" /tmp/backup.tar.gz
  tar -xzf /tmp/backup.tar.gz -C /data --exclude="openclaw.json" || true
  rm -f /tmp/backup.tar.gz
  echo "✅ OpenClaw state restored"
else
  echo "No previous backup found - starting fresh"
fi

echo "Finalizing OpenClaw Configuration..."

# Check for "thinking" or "reasoning" support
# Inspect model info / modelfile metadata for keywords like "think" or "reason"

# Default fallback settings
REASONING_ENABLED=false
THINKING_LEVEL="off"

if [[ "$REASONING_ENABLED" == "false" ]]; then
    echo "Attempting to query vLLM for model details..."
    MODEL_INFO=$(curl -s -X GET "http://localhost:$${VLLM_PORT}/v1/models" | jq -r --arg model "$LLM_MODEL" '.data[] | select(.id == $model)')


    if [[ -n "$MODEL_INFO" && "$MODEL_INFO" != "null" ]]; then
        echo "Model info received successfully."
        if echo "$MODEL_INFO" | grep -qiE "r1|reason|think"; then
            REASONING_ENABLED=true
            THINKING_LEVEL="medium"
        fi
    else
        echo "WARNING: Could not retrieve model info from vLLM."
    fi
fi

cat > /data/openclaw/openclaw.json << EOF
{
  "gateway": {
    "mode": "local",
    "bind": "lan",
    "controlUi": {
      "allowedOrigins": [
        "http://localhost:18789",
        "http://127.0.0.1:18789",
        "http://host.docker.internal:18789"
      ]
    }
  },
  "models": {
    "providers": {
      "vllm": {
        "baseUrl": "http://vllm-engine:8000/v1",
        "apiKey": "vllm-local",
        "api": "openai-completions",
        "timeoutSeconds": 600,
        "models": [
          {
            "id": "$${LLM_MODEL}",
            "name": "$${LLM_MODEL}",
            "reasoning": $REASONING_ENABLED,
            "contextWindow": 131072,
            "maxTokens": $${OPENCLAW_MAX_TOKENS},
            "compat": {
              "supportsTools": true,
              "supportsUsageInStreaming": true
            }
          }
        ]
      }
    },
    "mode": "merge"
  },
  "agents": {
    "defaults": {
      "timeoutSeconds": 300,
      "bootstrapMaxChars": 16384,
      "workspace": "/home/node/.openclaw/workspace",
      "thinkingDefault": "$THINKING_LEVEL",
      "model": {
        "primary": "vllm/$${LLM_MODEL}"
      }
    }
  },
  "tools": {
    "profile": "coding",
    "alsoAllow": ["exec", "browser"],
    "web": {
      "search": {
        "provider": "duckduckgo",
        "enabled": true
      }
    }
  },
  "browser": {
    "enabled": true,
    "defaultProfile": "openclaw",
    "headless": true
  },
  "plugins": {
    "entries": {
      "diffs": { "enabled": true },
      "duckduckgo": { "enabled": true }
    }
  }
}
EOF

echo "✅ OpenClaw config regenerated with current settings (model $${LLM_MODEL})"

# =============================================
# Ensure Correct vllm Auth Profile
# =============================================
echo "Ensuring OpenClaw vllm auth profile is correct..."
mkdir -p /data/openclaw/agents/main/agent
cat > /data/openclaw/agents/main/agent/auth-profiles.json << EOF
{
  "version": 1,
  "profiles": {
    "vllm:default": {
      "type": "api_key",
      "provider": "openai",
      "key": "vllm-local"
    }
  }
}
EOF

chown -R 1000:1000 /data/openclaw
chmod -R u+rwX,go+rX /data/openclaw
GATEWAY_TOKEN=$(openssl rand -hex 32)

#echo "Tuning OpenClaw container resources based on hw..."
MEMORY_LIMIT="6g"
SHM_SIZE="2g"
CPU_SHARES=1536

echo "OpenClaw settings → Memory=$${MEMORY_LIMIT}, Shm=$${SHM_SIZE}, CPU Shares=$${CPU_SHARES}"

image_name="openclaw/openclaw:latest"
# Pull image via the cache
docker pull $${GITHUB_ECR_URL}/$${image_name}

echo "Starting OpenClaw..."

docker run -d \
  --name openclaw \
  --network agent-framework-net \
  --cpu-shares $${CPU_SHARES} \
  --memory $${MEMORY_LIMIT} \
  --restart unless-stopped \
  --shm-size=$${SHM_SIZE} \
  -p 18789:18789 \
  -v /data/openclaw:/home/node/.openclaw:z \
  -v /data/openclaw/workspace:/home/node/.openclaw/workspace:z \
  -e OPENCLAW_GATEWAY_TOKEN="$${GATEWAY_TOKEN}" \
  -e TEMPERATURE=$${OPENCLAW_TEMPERATURE} \
  --add-host=host.docker.internal:host-gateway \
  $${GITHUB_ECR_URL}/$${image_name}

# was ghcr.io/$${image_name}

echo "OpenClaw app initialization handled"

# Reduce EBS volume performance after model is cached (cost saving)
if [ -n "$${MODEL_VOLUME_ID:-}" ]; then
  echo "Reducing EBS volume performance to standard levels..."
  aws ec2 modify-volume \
    --volume-id "$${MODEL_VOLUME_ID}" \
    --iops 3000 \
    --throughput 125 \
    --volume-type gp3 || true
  echo "✅ EBS volume performance reduced"
fi

# =============================================
# Backup Logic (State only)
# =============================================
backup_state() {
  echo "[$(date)] Backing up OpenClaw state (excluding config)..."

  # Backup only dynamic data, skip config files
  tar -czf /tmp/backup.tar.gz \
    -C /data \
    --exclude="openclaw.json" \
    --exclude="*.bak" \
    openclaw 2>/dev/null || true

  aws s3 cp /tmp/backup.tar.gz "s3://$${BUCKET}/$${BACKUP_KEY}" --no-progress || true
  rm -f /tmp/backup.tar.gz
}

(while true; do sleep 300; backup_state; done) &
trap 'backup_state' SIGTERM

echo "openclaw gateway token is: $${GATEWAY_TOKEN}"

current_time=`date +%s`
runtime=$((current_time-start))
echo "Elapsed time: $${runtime} seconds"

echo "=== Spot Instance initialization complete (vLLM) - Inferentia2 / Neuron ==="

tail -f /dev/null
