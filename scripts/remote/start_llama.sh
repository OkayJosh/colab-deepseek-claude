#!/usr/bin/env bash
set -euo pipefail

# Launch llama-server on 127.0.0.1:8081 (--jinja --fit on -c 32768 -np 1 -fa on --mmap)
ENV_FILE="/content/workspace/llama_env.sh"
MODEL_DIR="${MODEL_DIR:-/content/model}"
LLAMA_HOST="${LLAMA_HOST:-127.0.0.1}"
LLAMA_PORT="${LLAMA_PORT:-8081}"
CTX_SIZE="${LLAMA_CTX_SIZE:-32768}"
LOG_FILE="${LLAMA_LOG_FILE:-/content/llama-server.log}"

if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: $ENV_FILE not found. Run install_llama.sh first."
  exit 1
fi

# shellcheck source=/dev/null
source "$ENV_FILE"

MODEL_SHARD_1=$(find "$MODEL_DIR" -maxdepth 2 -type f -name '*-00001-of-*.gguf' | sort | head -n 1)
if [ -z "$MODEL_SHARD_1" ]; then
  MODEL_SHARD_1=$(find "$MODEL_DIR" -maxdepth 2 -type f -name '*.gguf' | sort | head -n 1)
fi
if [ -z "$MODEL_SHARD_1" ]; then
  echo "ERROR: No .gguf model files found in $MODEL_DIR"
  exit 1
fi

echo "Model entry shard: $MODEL_SHARD_1"

# Stop any running llama-server
pkill -f "llama-server.*--port ${LLAMA_PORT}" || pkill -x llama-server || true
sleep 1

EXTRA_ARGS=()
HELP_OUT=$("$LLAMA_SERVER" --help 2>&1 || true)
if echo "$HELP_OUT" | grep -q -- "--mmap"; then
  EXTRA_ARGS+=(--mmap)
fi
if echo "$HELP_OUT" | grep -q -- "--fit"; then
  EXTRA_ARGS+=(--fit on)
fi

CMD=(
  "$LLAMA_SERVER"
  -m "$MODEL_SHARD_1"
  --alias deepseek-v4.1-flash-1214
  --host "$LLAMA_HOST"
  --port "$LLAMA_PORT"
  --jinja
  -c "$CTX_SIZE"
  -np 1
  -fa on
  --metrics
  "${EXTRA_ARGS[@]}"
)

echo "Launching: ${CMD[*]}"
nohup "${CMD[@]}" > "$LOG_FILE" 2>&1 < /dev/null &
PID=$!
echo "$PID" > /content/llama-server.pid
echo "Started llama-server (PID=$PID), logging to $LOG_FILE"

echo "Waiting for llama-server to load model & report healthy on http://${LLAMA_HOST}:${LLAMA_PORT}/health ..."
for i in $(seq 1 180); do
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "ERROR: llama-server exited early! Last 40 lines of $LOG_FILE:"
    tail -n 40 "$LOG_FILE"
    exit 1
  fi
  CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://${LLAMA_HOST}:${LLAMA_PORT}/health" || true)
  if [ "$CODE" = "200" ]; then
    echo "READY: llama-server is healthy (HTTP 200) after $((i * 2))s!"
    nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv
    free -h
    exit 0
  fi
  if [ $((i % 10)) -eq 0 ]; then
    echo "  ...still loading ($((i * 2))s, HTTP=$CODE)"
  fi
  sleep 2
done

echo "WARNING: Timed out waiting 360s for HTTP 200. Check logs with: tail -f $LOG_FILE"
tail -n 25 "$LOG_FILE"
exit 1
