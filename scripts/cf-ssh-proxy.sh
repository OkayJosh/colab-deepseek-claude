#!/usr/bin/env bash
set -euo pipefail

# SSH ProxyCommand wrapper for colab-llm passing Cloudflare WAF edge gate header (and optional Access Service Token)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/../.env"
HOST="${1:?hostname required}"

if [ -f "$ENV_FILE" ]; then
  set -a
  # shellcheck source=/dev/null
  source "$ENV_FILE"
  set +a
fi

ARGS=(access ssh --hostname "$HOST")

if [ -n "${PROXY_API_KEY:-}" ]; then
  ARGS+=(--header "x-api-key: ${PROXY_API_KEY}")
fi

if [ -n "${CF_ACCESS_CLIENT_ID:-}" ] && [ -n "${CF_ACCESS_CLIENT_SECRET:-}" ]; then
  ARGS+=(--id "$CF_ACCESS_CLIENT_ID" --secret "$CF_ACCESS_CLIENT_SECRET")
fi

CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-$(command -v cloudflared || echo "${HOME}/.local/bin/cloudflared")}"
if [ ! -x "$CLOUDFLARED_BIN" ]; then
  echo "ERROR: cloudflared not found in PATH or \$HOME/.local/bin/cloudflared. Set CLOUDFLARED_BIN or install cloudflared." >&2
  exit 1
fi

exec "$CLOUDFLARED_BIN" "${ARGS[@]}"
