#!/usr/bin/env bash
set -euo pipefail

# Download DeepSeek-V4.1-Flash-1214 uncensored GGUF (IQ2_XXS-Engram-Q3_K, ~207.6 GiB / 222.9 GB)
REPO_ID="${MODEL_REPO_ID:-AtomicChat/DeepSeek-V4.1-Flash-1214-Uncensored-GSQ-RCO-GGUF}"
PATTERN="${MODEL_PATTERN:-DeepSeek-V4.1-Flash-1214-GSQ-RCO-IQ2_XXS-Engram-Q3_K-*.gguf}"
MODEL_DIR="${MODEL_DIR:-/content/model}"

mkdir -p "$MODEL_DIR"

echo "[1/3] Checking available disk space on /content..."
df -h /content
AVAIL_KB=$(df -k /content | awk 'NR==2 {print $4}')
AVAIL_GB=$((AVAIL_KB / 1024 / 1024))
echo "Available space on /content: ${AVAIL_GB} GiB"
if [ "$AVAIL_GB" -lt 215 ]; then
  echo "WARNING: Less than 215 GiB free on /content (${AVAIL_GB} GiB). Model shards need ~208 GiB!"
fi

echo "[2/3] Ensuring huggingface_hub + hf_xet are installed..."
python3 -m pip install -q --upgrade "huggingface_hub[hf_xet]" hf_xet 2>/dev/null || python3 -m pip install -q --upgrade huggingface_hub

echo "[3/3] Downloading ${REPO_ID} (${PATTERN}) into ${MODEL_DIR} (no cache duplication)..."
export HF_XET_HIGH_PERFORMANCE=1
export HF_HUB_ENABLE_HF_TRANSFER=1
export HF_HOME="/content/.hf_cache"

python3 - "$REPO_ID" "$PATTERN" "$MODEL_DIR" <<'EOF'
import sys
from huggingface_hub import snapshot_download

repo_id, pattern, local_dir = sys.argv[1], sys.argv[2], sys.argv[3]
path = snapshot_download(
    repo_id=repo_id,
    allow_patterns=[pattern],
    local_dir=local_dir,
)
print(f"Downloaded to: {path}")
EOF

echo "Verifying shards in ${MODEL_DIR}:"
ls -lh "$MODEL_DIR"/$PATTERN
SHARD_COUNT=$(ls -1 "$MODEL_DIR"/$PATTERN | wc -l)
echo "Total shard count: ${SHARD_COUNT}"
du -sh "$MODEL_DIR"
df -h /content
