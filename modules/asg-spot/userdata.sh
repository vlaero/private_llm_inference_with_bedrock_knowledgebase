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
MODEL_VOLUME_SIZE="${model_volume_size}"
MODEL_VOLUME_IOPS="${model_volume_iops}"
MODEL_VOLUME_THROUGHPUT="${model_volume_throughput}"

echo "=== Spot Instance Startup - $(date) ==="

# Initialize safe default vars for global fallback
HAS_GPU=false
NUM_BATCH="128"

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
        dnf config-manager --add-repo https://developer.download.nvidia.com/compute/cuda/repos/rhel9/x86_64/cuda-rhel9.repo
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
  mkdir -p /data/ollama/models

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

  # Move Docker storage
  systemctl stop docker || true
  mv /var/lib/docker /data/docker 2>/dev/null || true
  mkdir -p /var/lib/docker
  mount --bind /data/docker /var/lib/docker
  systemctl start docker
else
  echo "Warning: No additional volume found."
  mkdir -p /data/openclaw/agents/main/agent /data/openclaw/workspace
  mkdir -p /data/ollama/models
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
    
    if [ "$GPU_MEMORY_GB" -ge 22 ]; then
        NUM_CTX=16384
        NUM_BATCH=1024
        NUM_GPU_LAYERS=-1
    elif [ "$GPU_MEMORY_GB" -ge 15 ]; then
        NUM_CTX=8192
        NUM_BATCH=512
        NUM_GPU_LAYERS=-1
    else
        NUM_CTX=4096
        NUM_BATCH=256
        NUM_GPU_LAYERS=40   # Conservative offload
    fi
else
    echo "💻 CPU-only mode - Optimizing for CPU capability ($${CPU_CAPABILITY})"
    OLLAMA_GPU_FLAG=""
    ENV_THREADS="-e OLLAMA_NUM_THREADS=$${OLLAMA_THREADS}"
    
    if [ "$CPU_CAPABILITY" = "high" ]; then
        NUM_CTX=4096
        NUM_BATCH=512
        FLASH_ATTN="1"
    elif [ "$CPU_CAPABILITY" = "medium" ]; then
        NUM_CTX=2048
        NUM_BATCH=256
        FLASH_ATTN="1"
    else
        NUM_CTX=1024
        NUM_BATCH=128
        FLASH_ATTN="0"
    fi
    NUM_GPU_LAYERS=0
fi

echo "Final $${LLM_FRAMEWORK} settings → CTX=$${NUM_CTX}, BATCH=$${NUM_BATCH}, GPU_LAYERS=$${NUM_GPU_LAYERS}, FLASH=$${FLASH_ATTN}"

image_name="ollama/ollama:latest"
# Pull image via the cache
docker pull $${DOCKERHUB_ECR_URL}/$${image_name}

echo "Launching $${LLM_FRAMEWORK} container engine..."
docker run -d \
  --name ollama-engine \
  $OLLAMA_GPU_FLAG \
  --network agent-framework-net \
  --restart unless-stopped \
  -p 11434:11434 \
  -v /data/ollama/models:/root/.ollama/models \
  -e OLLAMA_HOST=0.0.0.0 \
  -e OLLAMA_FLASH_ATTENTION="$${FLASH_ATTN}" \
  -e OLLAMA_KV_CACHE_TYPE=q8_0 \
  -e OLLAMA_NUM_PARALLEL=1 \
  -e OLLAMA_MAX_LOADED_MODELS=1 \
  -e OLLAMA_NUM_CTX=$${NUM_CTX} \
  -e OLLAMA_NUM_BATCH=$${NUM_BATCH} \
  -e OLLAMA_NUM_GPU_LAYERS=$${NUM_GPU_LAYERS} \
  $ENV_THREADS \
  $${DOCKERHUB_ECR_URL}/$${image_name}

echo "Waiting for containerized $${LLM_FRAMEWORK} API endpoint to stabilize..."
for i in {1..30}; do
  if curl -s http://localhost:11434/api/version > /dev/null; then
    echo "✅ Containerized $${LLM_FRAMEWORK} is up!"
    break
  fi
  sleep 2
done

current_time=`date +%s`
runtime=$((current_time-start))
echo "Elapsed time: $${runtime} seconds"

echo "Pulling model $${LLM_MODEL} inside container..."
for i in {1..5}; do
   if docker exec ollama-engine ollama pull "$${LLM_MODEL}"; then
     echo "✅ Successfully pulled model: $${LLM_MODEL}"

# Upload to S3 cache if this was a fresh download
     if [ "$SHOULD_UPLOAD" = true ]; then
       echo "Uploading model cache to S3 for future fast startups..."
       aws s3 sync "$${LOCAL_OLLAMA_MODELS}" "$${S3_CACHE_PATH}" --no-progress || true
       echo "✅ Model successfully cached to S3"
     fi
     break
   fi
   echo "Pull failed, retrying ($i/5)..."
   sleep 10
done

# Warm up the model
docker exec ollama-engine ollama run "$${LLM_MODEL}" "Respond with only the word 'yes'." --format json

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
NUM_CTX=32768
NUM_BATCH_VAL=128
GPU_LAYERS=0 

if [ "$HAS_GPU" = true ]; then
  echo "Configuring OpenClaw for GPU Acceleration..."
  NUM_BATCH_VAL=2048 
  GPU_LAYERS=-1
  NUM_CTX=32768     
else
  NUM_BATCH_VAL=$${NUM_BATCH} 
fi

# Check for "thinking" or "reasoning" support
# Inspect model info / modelfile metadata for keywords like "think" or "reason"
MODEL_INFO=$(curl -s -X POST "localhost:11434/api/show" -d "{\"name\": \"$LLM_MODEL\"}")

# Default fallback settings
REASONING_ENABLED=false
THINKING_LEVEL="off"

MODEL_FAMILY=$(echo "$MODEL_INFO" | jq -r '.details.family // ""')
MODEL_PARENT=$(echo "$MODEL_INFO" | jq -r '.details.parent_model // ""')

if echo "$LLM_MODEL $MODEL_FAMILY $MODEL_PARENT" | grep -qiE "r1|reasoning|thinking"; then
    REASONING_ENABLED=true
    THINKING_LEVEL="medium"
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
      "ollama": {
        "baseUrl": "http://ollama-engine:11434",
        "apiKey": "ollama-local",
        "api": "ollama",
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
            },
            "params": {
              "num_ctx": $${NUM_CTX},
              "num_batch": $${NUM_BATCH_VAL},
              "num_gpu": $${GPU_LAYERS},
              "repeat_penalty": 1.1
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
        "primary": "ollama/$${LLM_MODEL}"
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
# Ensure Correct Ollama Auth Profile
# =============================================
echo "Ensuring OpenClaw Ollama auth profile is correct..."
mkdir -p /data/openclaw/agents/main/agent
cat > /data/openclaw/agents/main/agent/auth-profiles.json << EOF
{
  "version": 1,
  "profiles": {
    "ollama:default": {
      "type": "api_key",
      "provider": "ollama",
      "key": "ollama-local"
    }
  }
}
EOF

chown -R 1000:1000 /data/openclaw
chmod -R u+rwX,go+rX /data/openclaw
GATEWAY_TOKEN=$(openssl rand -hex 32)

echo "Tuning OpenClaw container resources based on hw..."
if [ "$HAS_GPU" = true ]; then
    echo "🎯 GPU Detected - Allocating generous resources for OpenClaw"
    GPU_FLAG="--gpus all"
    MEMORY_LIMIT="8g"           # More memory when GPU present 
    SHM_SIZE="2g"               # Larger shared memory for browser/chromium
    CPU_SHARES=2048
else
    echo "💻 CPU-only mode - Using conservative resources"
    GPU_FLAG=""
    if [ "$CPU_CAPABILITY" = "high" ]; then
        MEMORY_LIMIT="6g"
        SHM_SIZE="1g"
        CPU_SHARES=1536
    else
        MEMORY_LIMIT="4g"
        SHM_SIZE="1g"
        CPU_SHARES=1024
    fi
fi

echo "OpenClaw settings → Memory=$${MEMORY_LIMIT}, Shm=$${SHM_SIZE}, CPU Shares=$${CPU_SHARES}"

image_name="openclaw/openclaw:latest"
# Pull image via the cache
docker pull $${GITHUB_ECR_URL}/$${image_name}

echo "Starting OpenClaw..."
docker run -d \
  --name openclaw \
  $GPU_FLAG \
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
  -e LLM_IDLE_TIMEOUT_MS=600000 \
  -e LLM_REQUEST_TIMEOUT_MS=600000 \
  -e FETCH_TIMEOUT_MS=600000 \
  -e SSR_GUARD_FETCH_TIMEOUT_MS=600000 \
  --add-host=host.docker.internal:host-gateway \
  $${GITHUB_ECR_URL}/$${image_name}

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

echo "openclaw gateway token: $${GATEWAY_TOKEN}"

current_time=`date +%s`
runtime=$((current_time-start))
echo "Elapsed time: $${runtime} seconds"

echo "=== Spot Instance initialization complete (ollama) ==="
tail -f /dev/null
