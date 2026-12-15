#!/bin/bash
set -euo pipefail
trap 'echo "ERROR: Command \"$BASH_COMMAND\" failed at line $LINENO with exit code $?" >> /var/log/user-data-error.log' ERR
start=`date +%s`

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

echo "=== Spot Instance Startup - $(date) ==="

# Initialize safe defaults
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
      aws s3 cp /tmp/spot-emergency-backup.tar.gz "s3://${s3_bucket}/instances/$${INSTANCE_ID}/emergency-backup-$(date +%s).tar.gz" --no-progress || true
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
  mkdir -p /data/ollama/models

  # Move Docker storage
  systemctl stop docker || true
  mv /var/lib/docker /data/docker 2>/dev/null || true
  mkdir -p /var/lib/docker
  mount --bind /data/docker /var/lib/docker
  systemctl start docker
else
  echo "Warning: No additional volume found."
  mkdir -p /data/ollama/models
fi
chmod -R 755 /data

# Optimizations
sysctl -w vm.overcommit_memory=1
grep -q '^vm.overcommit_memory' /etc/sysctl.conf \
    || echo "vm.overcommit_memory = 1" >> /etc/sysctl.conf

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

echo "Preparing $${LLM_FRAMEWORK} with S3 model cache..."

LOCAL_OLLAMA_MODELS="/data/ollama/models"
S3_CACHE_PATH="s3://$${MODEL_CACHE_BUCKET}/ollama-cache/$${LLM_MODEL//[:\/]/-}"   # Sanitize model name

# Check if model is already cached in S3
echo "Checking S3 cache for model: $${LLM_MODEL}..."
if aws s3 ls "$${S3_CACHE_PATH}/" > /dev/null 2> /dev/null
then
    echo "✅ Model cache found in S3. Restoring..."
    aws s3 sync "$${S3_CACHE_PATH}" "$${LOCAL_OLLAMA_MODELS}" --no-progress
    SHOULD_UPLOAD=false
    echo "✅ Model cache restored from S3"
else
    echo "No cache found for this model. Will download fresh and upload to S3 afterwards."
    SHOULD_UPLOAD=true
fi

echo "Preparing Containerized $${LLM_FRAMEWORK} Engine..."

TOTAL_CORES=$(nproc)
OLLAMA_THREADS=$((TOTAL_CORES - 1))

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

# Ollama Parameter Tuning Logic
if [ "$HAS_GPU" = true ]; then
    echo "🎯 GPU Detected - Optimizing for GPU acceleration"
    OLLAMA_GPU_FLAG="--gpus all"
    FLASH_ATTN="1"
    ENV_THREADS=""                     # No CPU thread limit when using GPU

    if [ "$GPU_MEMORY_GB" -ge 15 ]; then
        NUM_GPU_LAYERS=-1
    else
        NUM_GPU_LAYERS=40
    fi

    NUM_BATCH=128
else
    echo "💻 CPU-only mode - Optimizing for CPU capability ($${CPU_CAPABILITY})"
    OLLAMA_GPU_FLAG=""
    ENV_THREADS="-e OLLAMA_NUM_THREADS=$${OLLAMA_THREADS}"
    NUM_GPU_LAYERS=0

    case "$CPU_CAPABILITY" in
        high)
            NUM_BATCH=128
            FLASH_ATTN=1
            ;;
        medium)
            NUM_BATCH=64
            FLASH_ATTN=1
            ;;
        *)
            NUM_BATCH=64
            FLASH_ATTN=0
            ;;
    esac
fi

echo "Final $${LLM_FRAMEWORK} settings → BATCH=$${NUM_BATCH}, GPU_LAYERS=$${NUM_GPU_LAYERS}, FLASH=$${FLASH_ATTN}"

image_name="ollama/ollama:latest"
# Pull image via the cache
docker pull $${DOCKERHUB_ECR_URL}/$${image_name}

echo "Launching $${LLM_FRAMEWORK} container engine..."
# The :z on the model-volume mount below relabels the host path for SELinux,
# matching userdata-vllm.sh. On Amazon Linux 2023 in enforcing mode an
# unlabelled bind mount is denied, and the symptom is the container exiting at
# start with a permission error against a directory it can see on the host.
#
# THIS COMMENT SITS ABOVE THE COMMAND, NOT BETWEEN ITS CONTINUED LINES.
#
# A `#` at the start of a continuation line begins a comment on the joined
# logical line, so an inline comment there swallows the rest of the invocation:
# the `-v` mount and every argument after it never reach docker, and the
# orphaned line then runs as its own command and fails with
# "-v: command not found" under set -e. The instance never serves.
#
# `bash -n` does not catch that: the stranded line is valid syntax, so the
# script parses cleanly and fails only at boot.
docker run -d \
  --name ollama-engine \
  $OLLAMA_GPU_FLAG \
  --network agent-framework-net \
  --restart unless-stopped \
  -p 11434:11434 \
  -v /data/ollama/models:/root/.ollama/models:z \
  -e OLLAMA_HOST=0.0.0.0 \
  -e OLLAMA_FLASH_ATTENTION="$${FLASH_ATTN}" \
  -e OLLAMA_KV_CACHE_TYPE=q8_0 \
  -e OLLAMA_NUM_PARALLEL=1 \
  -e OLLAMA_MAX_LOADED_MODELS=1 \
  -e OLLAMA_NUM_BATCH=$${NUM_BATCH} \
  -e OLLAMA_NUM_GPU_LAYERS=$${NUM_GPU_LAYERS} \
  $ENV_THREADS \
  $${DOCKERHUB_ECR_URL}/$${image_name}

# =============================================
# Wait for Ollama API
# =============================================
echo "Waiting for containerized $${LLM_FRAMEWORK} API endpoint to stabilize..."

MAX_WAIT=120
WAIT_INTERVAL=2

READY=false

for i in $(seq 1 "$MAX_WAIT"); do
    HTTP_CODE=$(curl \
        -s \
        -o /dev/null \
        -w "%%{http_code}" \
        --max-time 5 \
        http://localhost:11434/api/version || echo "000")

    echo "Attempt $i/$MAX_WAIT: HTTP $HTTP_CODE"

    if [[ "$HTTP_CODE" == "200" ]]; then
        READY=true
        echo "✅ Ollama API is ready"
        break
    fi

    sleep "$WAIT_INTERVAL"
done

if [[ "$READY" != "true" ]]; then
    # Continue rather than exit, matching userdata-vllm.sh.
    #
    # Exiting here aborts BEFORE the Route 53 upsert at the end of this
    # script, so the A record is never written and `llm_fqdn` never resolves.
    # The LLM proxy's target group then reports the upstream as unreachable
    # with nothing anywhere naming the DNS record as the cause -- while the
    # logs that would explain it sit in the container that is still starting.
    #
    # The four-minute window is short for a cold instance pulling a multi-
    # gigabyte model over the ECR pull-through cache, so timing out is the
    # expected case on a first boot, not an exceptional one. The vLLM script
    # already treats it this way.
    echo "WARNING: Timed out waiting for Ollama API after $((MAX_WAIT * WAIT_INTERVAL))s"
    echo "         Continuing so the DNS record is still written; later steps"
    echo "         will fail loudly if the engine never comes up."
    docker logs --tail 50 ollama-engine 2>&1 || true
fi

runtime=$(( $(date +%s) - start ))
echo "Ollama API ready after $${runtime} seconds"

# =============================================
# Ensure model is available
# =============================================
pull_model() {
    local retries=5

    for ((attempt=1; attempt<=retries; attempt++)); do
        echo "Pulling model ($${attempt}/$${retries})..."

        if docker exec ollama-engine ollama pull "$${LLM_MODEL}"; then
            echo "✅ Model downloaded successfully"

            if [ "$SHOULD_UPLOAD" = true ]; then
                echo "Uploading model cache to S3..."
                aws s3 sync "$${LOCAL_OLLAMA_MODELS}" "$${S3_CACHE_PATH}" --no-progress || true
                echo "✅ Model cache uploaded"
            fi

            return 0
        fi

        sleep 10
    done

    return 1
}

if [ "$SHOULD_UPLOAD" = false ]; then
    echo "✅ Model restored from S3 cache."
else
    echo "No cached model found. Downloading..."
    pull_model || {
        echo "ERROR: Unable to download model."
        docker logs ollama-engine || true
        exit 1
    }
fi

# =============================================
# Warm up the model
# =============================================
echo "Performing initial model warm-up..."

if ! docker exec ollama-engine \
    ollama run "$${LLM_MODEL}" \
    "Reply with exactly: OK" \
    >/dev/null; then

    echo "Cached model appears invalid. Re-downloading..."

    pull_model || {
        echo "ERROR: Failed to recover model."
        docker logs ollama-engine || true
        exit 1
    }

    echo "Retrying warm-up..."

    docker exec ollama-engine \
        ollama run "$${LLM_MODEL}" \
        "Respond with only the word 'yes'." \
        >/dev/null || {
            echo "ERROR: Warm-up still failed."
            docker logs ollama-engine || true
            exit 1
        }
fi

runtime=$(( $(date +%s) - start ))
echo "✅ Model ready after $${runtime} seconds"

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

echo "=== Spot Instance initialization complete (ollama) ==="
#tail -f /dev/null
