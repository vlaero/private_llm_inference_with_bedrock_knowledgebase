#!/bin/bash
set -euo pipefail
trap 'echo "ERROR: Command \"$BASH_COMMAND\" failed at line $LINENO with exit code $?" >> /var/log/user-data-error.log' ERR
start=`date +%s`

# # vllm is built to use GPUs with a certain minimum compute capability.  Set the minimum here.  Will be used in a check.
COMPUTE_CAPABILITY_MINIMUM_NUMBER=8

# Variables passed from Terraform
BUCKET="${s3_bucket}"
FQDN="${fqdn}"
ZONE_ID="${route53_zone_id}"
LLM_FRAMEWORK="${llm_framework}"
LLM_MODEL="${llm_model}"
MODEL_CACHE_BUCKET="${model_cache_bucket}"
TF_NAME_PREFIX="${name_prefix}"
DOCKERHUB_ECR_URL="${dockerhub_ecr_url}"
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

echo "=== Spot Instance Startup - $(date) ==="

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

echo "=== Spot Instance Startup (vLLM mode) - $(date) ==="
echo "Using model: $${LLM_MODEL}"
echo "Framework : vLLM"

# Initialize safe default vars for global fallback
HAS_GPU=false

# IMDSv2
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)
AZ=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/availability-zone)
REGION="$${AZ%?}"
PRIVATE_IP=$(curl -s \
          -H "X-aws-ec2-metadata-token: $TOKEN" \
            http://169.254.169.254/latest/meta-data/local-ipv4)
BACKUP_KEY="environments/$${TF_NAME_PREFIX}/openclaw-backup.tar.gz"

echo "Instance ID: $${INSTANCE_ID}"

if [ -f /etc/os-release ]; then
  . /etc/os-release
  if [[ "$ID" == "amzn" ]]; then
    echo "Amazon Linux detected"
    # Optimization: Accelerate network mirror downloads
    echo "max_parallel_downloads=10" >> /etc/dnf/dnf.conf

    dnf update -y --exclude=nvidia-*,cuda-*
    dnf install -y jq curl-minimal docker
    systemctl enable --now docker

    echo "Checking for NVIDIA GPU hw..."
    if lspci | grep -i nvidia > /dev/null; then
      echo "NVIDIA GPU hw detected."
      HAS_GPU=true

      if command -v nvidia-smi &> /dev/null && command -v nvidia-ctk &> /dev/null; then
        echo "✅ NVIDIA drivers and container toolkit are already pre-installed."
      else
        echo "🔄 Drivers missing. Initiating manual installation via dnf..."
        dnf install -y kernel-devel kernel-headers
        ARCH=$(uname -m)

        case "$ARCH" in
          x86_64)
            CUDA_REPO="https://developer.download.nvidia.com/compute/cuda/repos/rhel9/x86_64/cuda-rhel9.repo"
            ;;
          aarch64)
            CUDA_REPO="https://developer.download.nvidia.com/compute/cuda/repos/rhel9/sbsa/cuda-rhel9.repo"
            ;;
          arm64)
            CUDA_REPO="https://developer.download.nvidia.com/compute/cuda/repos/rhel9/sbsa/cuda-rhel9.repo"
            ;;
          *)
            echo "Unsupported architecture: $ARCH"
            exit 1
            ;;
        esac

        echo "Using CUDA repository: $CUDA_REPO"
        dnf config-manager --add-repo "$CUDA_REPO"
        dnf clean all
        dnf module enable -y nvidia-driver:latest-dkms
        dnf install -y nvidia-driver nvidia-settings nvidia-container-toolkit
      fi

      nvidia-ctk runtime configure --runtime=docker
      systemctl restart docker

      if systemctl list-unit-files | grep -q nvidia-persistenced; then
        systemctl enable --now nvidia-persistenced
      else
        nvidia-smi -pm 1 || echo "Could not set persistence mode."
      fi

      nvidia-smi || echo "Warning: nvidia-smi failed to run."
    fi
  elif [[ "$ID" == "ubuntu" || "$ID" == "debian" ]]; then
    echo "Debian/Ubuntu detected"
    apt-get update -y
    apt-get install -y awscli jq curl docker.io
    systemctl enable --now docker
  fi
fi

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
  MODEL_VOLUME_ID="$VOLUME_ID"
else
  echo "⚠️ Could not find model volume by characteristics"
  exit 1
fi

#ROOT_PARTITION=$(lsblk -nlpo NAME,MOUNTPOINT | awk '$2=="/"{print $1}')
#ROOT_DISK=$(lsblk -nlo PKNAME "$ROOT_PARTITION" | head -n1)
#if [ -z "$ROOT_DISK" ]; then ROOT_DISK=$(basename "$ROOT_PARTITION"); fi

#DATA_DEVICE=$(lsblk -dnlpo NAME | grep -v "$ROOT_DISK" | head -n1)
# Storage Setup
#ROOT_PARTITION=$(lsblk -nlpo NAME,MOUNTPOINT | awk '$2=="/"{print $1}')
#ROOT_DISK=$(lsblk -nlo PKNAME "$ROOT_PARTITION" | head -n1)
#if [ -z "$ROOT_DISK" ]; then ROOT_DISK=$(basename "$ROOT_PARTITION"); fi

#DATA_DEVICE=$(lsblk -dnlpo NAME | grep -v "$ROOT_DISK" | head -n1)

# =============================================
# Locate the Linux block device for the model volume
# =============================================

TARGET_SERIAL="$${MODEL_VOLUME_ID//-/}"
DATA_DEVICE=""

while read -r DEV SERIAL; do
    if [[ "$SERIAL" == "$TARGET_SERIAL" ]]; then
        DATA_DEVICE="/dev/$DEV"
        break
    fi
done < <(lsblk -dn -o NAME,SERIAL)

if [[ -z "$DATA_DEVICE" ]]; then
    echo "ERROR: Could not locate block device for $MODEL_VOLUME_ID"
    exit 1
fi

echo "Model volume is $${DATA_DEVICE}"

if [ -n "$DATA_DEVICE" ]; then
  echo "Found additional volume: $DATA_DEVICE"
  if ! mountpoint -q /data; then
    if ! blkid "$DATA_DEVICE" > /dev/null 2>&1; then
      mkfs -t ext4 -F "$DATA_DEVICE"
    fi
    mkdir -p /data
    mount "$DATA_DEVICE" /data
    DATA_UUID=$(blkid -s UUID -o value "$DATA_DEVICE")
    awk '$2=="/data" {found=1} END{exit !found}' /etc/fstab || echo "UUID=$DATA_UUID /data ext4 defaults,nofail,discard 0 2" >> /etc/fstab
    awk '$2=="/var/lib/docker" {found=1} END{exit !found}' /etc/fstab || echo "/data/docker /var/lib/docker none bind 0 0" >> /etc/fstab
  fi
  mkdir -p /data/docker
  mkdir -p $${VLLM_LOCAL_DIR}

  systemctl stop docker || true
  mv /var/lib/docker /data/docker 2>/dev/null || true
  mkdir -p /var/lib/docker
  mount --bind /data/docker /var/lib/docker
  systemctl start docker
else
  echo "Warning: No additional volume found."
  mkdir -p $${VLLM_LOCAL_DIR}
fi
chmod -R 755 /data

# Optimizations
sysctl -w vm.overcommit_memory=1
echo "vm.overcommit_memory = 1" >> /etc/sysctl.conf

if command -v nvidia-smi &> /dev/null; then
  echo "Enabling NVIDIA GPU Persistence Mode..."
  nvidia-smi -pm 1 || true
  systemctl enable nvidia-persistenced --now || true
fi

# Create shared network topology to insulate routes
docker network create agent-framework-net || true

# Log into AWS ECR
ECR_DOMAIN=$(echo "$${DOCKERHUB_ECR_URL}" | cut -d'/' -f1)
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

echo "Preparing Containerized vllm Engine..."

echo "Detecting hw capabilities for tuning..."
HAS_GPU=false
GPU_MEMORY_GB=0
CPU_CAPABILITY="baseline"

# GPU Detection + Memory Check
if command -v nvidia-smi >/dev/null 2>&1; then
  GPU_COUNT=$(nvidia-smi -L | wc -l)
  if nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits | grep -q '[0-9]'; then
    HAS_GPU=true
    GPU_MEMORY_GB=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits | head -n1 | awk '{print int($1/1024)}')

    echo "✅ NVIDIA GPU detected with $${GPU_MEMORY_GB} GB VRAM"
  fi
fi

# CPU Capability Detection (arch agnostic)
if grep -q "sve" /proc/cpuinfo || grep -q "casp" /proc/cpuinfo; then
  CPU_CAPABILITY="high"      # Graviton3/4 or modern ARM
elif grep -q "avx2" /proc/cpuinfo; then
  CPU_CAPABILITY="high"      # Modern x86_64 (Intel/AMD)
elif grep -q "avx" /proc/cpuinfo; then
  CPU_CAPABILITY="medium"    # Older x86_64 with AVX
else
  CPU_CAPABILITY="baseline"
fi

echo "CPU capability level: $${CPU_CAPABILITY} | GPU: $${HAS_GPU} ($${GPU_MEMORY_GB}GB)"

# Check for minimal 'compute capability'. If not met, exit.
#
# THIS USED TO RUN UNCONDITIONALLY, AND THAT WAS A FATAL BUG ON CPU-ONLY
# INSTANCES. nvidia-smi does not exist on the c8g.xlarge default, so the
# assignment below exited 127 and `set -euo pipefail` killed the script HERE --
# before the CPU fallback further down ever ran. The instance never served, and
# the only evidence was line 127 of a userdata log the operator has to go
# looking for.
#
# Same class as the GPU_COUNT bug the comment below records: a value assigned
# inside a conditional branch but referenced outside it. That one was fixed by
# defaulting GPU_COUNT to 0; this one has nothing sensible to default to,
# because a compute-capability threshold is meaningless without a GPU, so the
# whole check is skipped instead.
#
# TWO guards, and they are not the same question:
#
#   command -v nvidia-smi   does the tool exist at all
#   HAS_GPU = true          did it report a usable device
#
# Both are needed. A GPU instance whose driver failed to load has the binary
# but no device to query, and nvidia-smi then errors rather than printing a
# capability, which would reintroduce the same abort one layer down.
if [ "$HAS_GPU" = true ] && command -v nvidia-smi >/dev/null 2>&1; then
  COMPUTE_CAPABILITY=$(nvidia-smi --query-gpu=name,compute_cap --format=csv | tail -n1 | awk -F", " '{ print $2 }')
  # bc returns 1 if true, 0 if false. We check if it returns 1 (meaning it IS less than the minimum)
  if [ "$(echo "$COMPUTE_CAPABILITY < $COMPUTE_CAPABILITY_MINIMUM_NUMBER" | bc -l)" -eq 1 ]; then
    echo "ERROR: Detected GPU compute capability of $COMPUTE_CAPABILITY is less than the minimum required ($COMPUTE_CAPABILITY_MINIMUM_NUMBER). Exiting.." | tee -a /var/log/user-data-error.log
    exit 1
  fi
else
  echo "Skipping compute-capability check: no NVIDIA GPU detected (HAS_GPU=$HAS_GPU)."
fi

# Default values
MAX_MODEL_LEN=16384
# Both are assigned inside the "if command -v nvidia-smi" branch above, but
# referenced unconditionally below. Under set -u an instance without an NVIDIA
# GPU therefore aborted with "GPU_COUNT: unbound variable" before reaching the
# CPU fallback, so the fallback path never ran.
GPU_COUNT=0
GPU_MEMORY_UTILIZATION=0.90
# # Cap TENSOR_PARALLEL at 4
if [ "$GPU_COUNT" -gt 4 ]; then
    TENSOR_PARALLEL=4
else
    TENSOR_PARALLEL=$GPU_COUNT
fi
if [ "$TENSOR_PARALLEL" -lt 1 ]; then
  TENSOR_PARALLEL=1
fi
DOCKER_FLAGS=""
VLLM_ARGS=""

if [ "$HAS_GPU" = true ]; then
  echo "🎯 GPU Detected - Optimizing for GPU acceleration"
  DOCKER_FLAGS="--gpus all"
  if [ "$GPU_MEMORY_GB" -ge 70 ]; then      # A100 / H100 (80GB)
    MAX_MODEL_LEN=65536
    GPU_MEMORY_UTILIZATION=0.92
  elif [ "$GPU_MEMORY_GB" -ge 35 ]; then    # A10G (24GB) or L4 (24GB) shouldn't hit this. This catches A100-40GB
    MAX_MODEL_LEN=16384
    GPU_MEMORY_UTILIZATION=0.90
  elif [ "$GPU_MEMORY_GB" -ge 22 ]; then    # L4 / A10G (24GB) or lower
    MAX_MODEL_LEN=8192    # drop this back to 4096 if running into issues
    GPU_MEMORY_UTILIZATION=0.85
  else
    MAX_MODEL_LEN=8192
    GPU_MEMORY_UTILIZATION=0.82
  fi

  if [ "$GPU_MEMORY_GB" -ge 22 ] && [ "$GPU_MEMORY_GB" -le 30 ]; then
    echo "🔧 Applying L4 / g6.xlarge optimizations"
    VLLM_ARGS="$VLLM_ARGS --enable-chunked-prefill"   # Helps with variable agent prompt lengths
    VLLM_ARGS="$VLLM_ARGS --max-num-seqs 16"           # Conservative batch size for L4; tune up if needed
  fi
fi

export MAX_MODEL_LEN
echo "⚠️ Balancing Budgets: Total Window=$${MAX_MODEL_LEN}"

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

# Pull the image here rather than immediately before docker run.
#
# The argument block below has to ask THIS build which options it accepts, and
# the answer changes whenever the :latest tag moves. Pulling first is what
# makes the probe meaningful.
image_name="vllm/vllm-openai:latest"
# Pull the container image via the cache
docker pull $${DOCKERHUB_ECR_URL}/$${image_name}

# Which options does this vLLM build actually define?
#
# --calculate-kv-scales was removed when the FP8 KV-cache path was reworked.
# Passing it to a build that no longer defines it aborts startup with
#   vllm: error: unrecognized arguments: --calculate-kv-scales
# and the container exits before serving a request, then restart-loops on the
# same error because of --restart unless-stopped.
#
# Probing the image's own help is the only form of this check that stays
# correct across a moving :latest tag; pinning a version number would drift the
# moment the image changes. The output is captured into a variable and matched
# with a case pattern rather than piped into grep -q, because grep -q exits on
# first match and SIGPIPEs the docker client -- with pipefail set, that makes
# the pipeline report failure even when the match succeeded.
VLLM_HELP="$(docker run --rm --entrypoint vllm "$${DOCKERHUB_ECR_URL}/$${image_name}" serve --help 2>/dev/null || true)"

VLLM_KV_SCALES_SUPPORTED=false
case "$VLLM_HELP" in
  *--calculate-kv-scales*) VLLM_KV_SCALES_SUPPORTED=true ;;
esac

if [ "$VLLM_KV_SCALES_SUPPORTED" = true ]; then
  echo "vLLM build accepts --calculate-kv-scales"
else
  echo "vLLM build does not define --calculate-kv-scales; FP8 KV scales are derived internally"
fi

# Build vLLM arguments (passed AFTER the image)
if [ -n "$${VLLM_QUANTIZATION}" ] && [ "$${VLLM_QUANTIZATION}" != "none" ]; then
  VLLM_ARGS="$VLLM_ARGS --quantization $${VLLM_QUANTIZATION}"
fi
if [ -n "$${VLLM_DTYPE}" ]; then
  VLLM_ARGS="$VLLM_ARGS --dtype $${VLLM_DTYPE}"
fi
if [ -n "$${VLLM_KV_CACHE_DTYPE}" ]; then
  VLLM_ARGS="$VLLM_ARGS --kv-cache-dtype $${VLLM_KV_CACHE_DTYPE}"

  # If using FP8 KV cache, calculate scales dynamically to preserve model quality
  # Only when the pulled build still defines it. See the probe above.
  if [ "$${VLLM_KV_CACHE_DTYPE}" = "fp8" ] && [ "$VLLM_KV_SCALES_SUPPORTED" = true ]; then
    VLLM_ARGS="$VLLM_ARGS --calculate-kv-scales"
  fi
fi
if [ "$${VLLM_ENFORCE_EAGER}" = "true" ]; then
  VLLM_ARGS="$VLLM_ARGS --enforce-eager"
fi

echo "vLLM Docker Flags: $DOCKER_FLAGS"
echo "vLLM Args: $VLLM_ARGS"

echo "Launching $${LLM_FRAMEWORK} container engine..."
docker run -d \
  --name vllm-engine \
  $DOCKER_FLAGS \
  --network agent-framework-net \
  --restart unless-stopped \
  -p 8000:8000 \
  -v $${VLLM_LOCAL_DIR}:/root/.cache/huggingface:z \
  --shm-size=8g \
  -e HF_XET_HIGH_PERFORMANCE=1 \
  $${DOCKERHUB_ECR_URL}/$${image_name} \
  "$CONTAINER_MODEL_PATH" \
  --port 8000 \
  --max-model-len $${MAX_MODEL_LEN} \
  --tensor-parallel-size $${TENSOR_PARALLEL} \
  --trust-remote-code \
  --enable-auto-tool-choice \
  --tool-call-parser "$${TOOL_CALL_PARSER}" \
  --served-model-name "$${LLM_MODEL}" \
  --gpu-memory-utilization $${GPU_MEMORY_UTILIZATION} \
  --enable-prefix-caching \
  $VLLM_ARGS

# =============================================
# Wait for vLLM to be fully ready
# =============================================
echo "Waiting for containerized $${LLM_FRAMEWORK} API endpoint to stabilize..."

MAX_WAIT=120
WAIT_INTERVAL=3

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

cat >/tmp/r53.json <<EOF
{
  "Changes": [{
    "Action": "UPSERT",
    "ResourceRecordSet": {
      "Name": "$${FQDN}",
      "Type": "A",
      "TTL": 30,
      "ResourceRecords": [
        { "Value": "$${PRIVATE_IP}" }
      ]
    }
  }]
}
EOF

aws route53 change-resource-record-sets \
  --hosted-zone-id "$${ZONE_ID}" \
  --change-batch file:///tmp/r53.json


current_time=`date +%s`
runtime=$((current_time-start))
echo "Elapsed time: $${runtime} seconds"

echo "=== Spot Instance initialization complete (vLLM) ==="

tail -f /dev/null
