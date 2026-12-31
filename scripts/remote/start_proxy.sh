#!/usr/bin/env bash
set -euo pipefail

# Launch authenticated aiohttp reverse proxy on 127.0.0.1:8082 (Fix #2 keepalive + Fix #3 thinking cap=64)
PROXY_SCRIPT="/content/workspace/proxy/proxy.py"
ENV_FILE="/content/.env"
LOG_FILE="/content/proxy.log"

if [ ! -f "$PROXY_SCRIPT" ]; then
  echo "ERROR: $PROXY_SCRIPT not found. Sync proxy/ first."
  exit 1
fi

if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: $ENV_FILE not found (must contain PROXY_API_KEY)."
  exit 1
fi

echo "[1/3] Ensuring aiohttp is installed..."
python3 -c "import aiohttp" 2>/dev/null || python3 -m pip install -q aiohttp

echo "[2/3] Restarting authenticated keepalive proxy on 127.0.0.1:${PROXY_PORT:-8082}..."
pkill -f "proxy/proxy.py" || true
sleep 1

set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a

export LLAMA_UPSTREAM_URL="${LLAMA_UPSTREAM_URL:-http://127.0.0.1:8081}"
export PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
export PROXY_PORT="${PROXY_PORT:-8082}"
export KEEPALIVE_INTERVAL="${KEEPALIVE_INTERVAL:-10}"
export THINKING_BUDGET_TOKENS="${THINKING_BUDGET_TOKENS:-64}"

nohup python3 "$PROXY_SCRIPT" > "$LOG_FILE" 2>&1 < /dev/null &
PID=$!
echo "$PID" > /content/proxy.pid
sleep 2

if ! kill -0 "$PID" 2>/dev/null; then
  echo "ERROR: proxy.py failed to start. Logs:"
  cat "$LOG_FILE"
  exit 1
fi

echo "[3/3] Verifying proxy listener & auth gate..."
python3 -c "import socket; s=socket.create_connection(('127.0.0.1', int('${PROXY_PORT}')), timeout=3); s.close(); print('Listening on 127.0.0.1:${PROXY_PORT}')"
UNAUTH_CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${PROXY_PORT}/v1/messages" || true)
echo "Unauthenticated local probe returned HTTP ${UNAUTH_CODE} (expected 401)"
tail -n 10 "$LOG_FILE"
