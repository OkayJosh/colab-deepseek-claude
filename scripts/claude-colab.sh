#!/usr/bin/env bash
set -euo pipefail

# Local Claude Code launcher targeting Colab DeepSeek-V4.1-Flash via Cloudflare Tunnel
# Applies Fix #4 (trim prompt bloat & disable background side-calls) + auth/CF Access headers.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${PROJECT_DIR}/.env"

if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: Missing $ENV_FILE. Run Phase 1 setup first." >&2
  exit 1
fi

set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a

if [ -z "${PROXY_API_KEY:-}" ]; then
  echo "ERROR: PROXY_API_KEY is not set in $ENV_FILE" >&2
  exit 1
fi

if [ -z "${ANTHROPIC_BASE_URL:-}" ]; then
  echo "ERROR: ANTHROPIC_BASE_URL is not set in $ENV_FILE (e.g. https://llm.yourdomain.com)" >&2
  exit 1
fi

export ANTHROPIC_BASE_URL
export ANTHROPIC_API_KEY="${PROXY_API_KEY}"
export ANTHROPIC_AUTH_TOKEN="${PROXY_API_KEY}"

MODEL_NAME="${COLAB_MODEL_NAME:-deepseek-v4.1-flash-1214}"
export ANTHROPIC_MODEL="${MODEL_NAME}"
export ANTHROPIC_DEFAULT_SONNET_MODEL="${MODEL_NAME}"
export ANTHROPIC_DEFAULT_OPUS_MODEL="${MODEL_NAME}"
export ANTHROPIC_DEFAULT_HAIKU_MODEL="${MODEL_NAME}"

# Fix #4: Disable non-essential background model calls & prompt suggestions
export DISABLE_NON_ESSENTIAL_MODEL_CALLS=1
export CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false
export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1

# Pass Cloudflare Access Service Token headers when configured in .env
if [ -n "${CF_ACCESS_CLIENT_ID:-}" ] && [ -n "${CF_ACCESS_CLIENT_SECRET:-}" ]; then
  export ANTHROPIC_CUSTOM_HEADERS="$(printf 'CF-Access-Client-Id: %s\nCF-Access-Client-Secret: %s' "$CF_ACCESS_CLIENT_ID" "$CF_ACCESS_CLIENT_SECRET")"
fi

# Prefer native Claude Code installation in ~/.local/bin when present
if [ -d "${HOME}/.local/bin" ]; then
  export PATH="${HOME}/.local/bin:${PATH}"
fi

EXTRA_FLAGS=()
CLAUDE_HELP="$(claude --help 2>&1 || true)"
if echo "$CLAUDE_HELP" | grep -q -- "--bare"; then
  EXTRA_FLAGS+=(--bare)
fi
if echo "$CLAUDE_HELP" | grep -q -- "--prompt-suggestions"; then
  EXTRA_FLAGS+=(--prompt-suggestions false)
fi

exec claude "${EXTRA_FLAGS[@]}" "$@"
