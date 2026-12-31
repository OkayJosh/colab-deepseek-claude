# colab-deepseek-claude

Run **DeepSeek-V4.1-Flash-1214 (763B MoE + Engram, `IQ2_XXS-Engram-Q3_K` GGUF)** on **Google Colab A100 High-RAM**, expose it privately over a **Cloudflare Named Tunnel**, and use it as a live backend for **Claude Code** on your local machine.

![Claude Code v2.1.358 running Read(proxy/proxy.py) tool-use audit against DeepSeek-V4.1-Flash-1214 on Google Colab A100](assets/demo.gif)

*Sped-up live interactive Claude Code session invoking `Read(proxy/proxy.py)` and streaming a line-numbered security audit over a 9m 05s uninterrupted SSE connection (0 Cloudflare 524 timeouts). Full 30 fps MP4: [`assets/demo.mp4`](assets/demo.mp4).*

## Architecture

```text
Local Machine                         Cloudflare Edge                    Google Colab (A100 High-RAM)
─────────────────────────────         ──────────────────────────         ────────────────────────────────────
scripts/claude-colab.sh               llm.yourdomain.com                 cloudflared Named Tunnel
  └─ claude --bare ...   ──HTTPS──▶   (WAF / Access Gate)   ──tunnel──▶    ├─ 127.0.0.1:8082  proxy/proxy.py
                                                                           │     ├─ x-api-key / Bearer auth
ssh colab-llm                         colab-ssh.yourdomain.com             │     ├─ SSE `: keepalive` heartbeat
  └─ scripts/cf-ssh-proxy.sh ─────▶   (WAF / Access Gate)   ──tunnel──▶    │     └─ thinking.budget_tokens cap
                                                                           │           │
                                                                           │           ▼
                                                                           │  127.0.0.1:8081  llama-server
                                                                           │     └─ DeepSeek-V4.1-Flash-1214
                                                                           └─ 127.0.0.1:22    sshd (key-only)
```

## Built-in Fixes

Running a 763B MoE GGUF behind Cloudflare into Claude Code hits four practical failure modes. All four are handled out of the box:

1. **Fix #1 — CUDA & `cudart` library discovery (`scripts/remote/install_llama.sh`)**: Downloads matching `llama.cpp` Ubuntu CUDA + `cudart` release tarballs, generates `/content/workspace/llama_env.sh` with `LD_LIBRARY_PATH` including `cudart`, `ggml-cuda`, and `/usr/lib64-nvidia`, and verifies `llama-server --list-devices` detects the GPU.
2. **Fix #2 — Cloudflare HTTP 524 timeout prevention (`proxy/proxy.py`)**: For streaming SSE requests, immediately opens `HTTP 200 text/event-stream` and emits `: keepalive\n\n` every `KEEPALIVE_INTERVAL` seconds (default `10s`) — including during long initial prefills before `llama-server` emits its first token.
3. **Fix #3 — Anthropic thinking budget cap (`proxy/proxy.py`)**: Caps `thinking.budget_tokens` (and converts `thinking: {"type": "adaptive"}`) to `THINKING_BUDGET_TOKENS` (default `64`) on `/v1/messages` so DeepSeek streams visible responses and tool calls quickly instead of spending hundreds of hidden reasoning tokens.
4. **Fix #4 — Claude Code prompt-bloat suppression (`scripts/claude-colab.sh`)**: Sets `DISABLE_NON_ESSENTIAL_MODEL_CALLS=1`, `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, and passes `--bare` and `--prompt-suggestions false` when supported by your installed `claude` CLI.

## Repository Layout

```text
.
├── colab/
│   └── bootstrap_ssh_tunnel.ipynb   # Thin Colab notebook: installs sshd + cloudflared from Colab Secrets
├── proxy/
│   ├── proxy.py                     # Authenticated aiohttp SSE keepalive + thinking-cap reverse proxy
│   └── requirements.txt             # Python dependency (aiohttp)
├── scripts/
│   ├── cf-ssh-proxy.sh              # SSH ProxyCommand wrapper passing WAF/Access headers to cloudflared
│   ├── claude-colab.sh              # Local Claude Code launcher targeting your Cloudflare Tunnel URL
│   └── remote/
│       ├── install_llama.sh         # Installs latest llama.cpp CUDA release + cudart (Fix #1)
│       ├── download_model.sh        # Downloads DeepSeek-V4.1-Flash-1214 IQ2_XXS-Engram-Q3_K GGUF (~208 GiB)
│       ├── start_llama.sh           # Launches llama-server on 127.0.0.1:8081 with --jinja --fit on --mmap
│       └── start_proxy.sh           # Launches proxy/proxy.py on 127.0.0.1:8082 -> 127.0.0.1:8081
├── .env.example                     # Template for local configuration
└── LICENSE                          # MIT
```

## Quickstart

### 1. Local Prerequisites

- [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) (`claude`)
- [`cloudflared`](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/) on your `PATH` (or `~/.local/bin/cloudflared`)
- `ssh`, `scp`, `curl`, `openssl`

Copy `.env.example` to `.env` and generate a shared secret:

```bash
cp .env.example .env
chmod 600 .env
openssl rand -hex 24
```

Fill in `ANTHROPIC_BASE_URL` (e.g. `https://llm.yourdomain.com`) and `PROXY_API_KEY` in `.env`.

Create a dedicated SSH keypair for Colab and add a host entry to `~/.ssh/config`:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/colab_llm_ed25519 -N ""
```

```sshconfig
Host colab-llm
  HostName colab-ssh.yourdomain.com
  User root
  IdentityFile ~/.ssh/colab_llm_ed25519
  IdentitiesOnly yes
  StrictHostKeyChecking accept-new
  UserKnownHostsFile ~/.ssh/colab_llm_known_hosts
  ProxyCommand /absolute/path/to/colab-deepseek-claude/scripts/cf-ssh-proxy.sh %h
```

### 2. Cloudflare Named Tunnel & Edge Gating

Create a Cloudflare Named Tunnel with two public hostnames:

| Public Hostname | Service |
| :--- | :--- |
| `llm.yourdomain.com` | `http://127.0.0.1:8082` |
| `colab-ssh.yourdomain.com` | `ssh://127.0.0.1:22` |

> **Note:** Port `8082` is used intentionally so the proxy does not collide with Colab's internal service on `:8080`.

Protect both hostnames at the Cloudflare edge using a **WAF Custom Rule** (requiring `x-api-key` or `Authorization: Bearer <PROXY_API_KEY>`) and/or **Cloudflare Access Service Tokens** (`CF_ACCESS_CLIENT_ID` + `CF_ACCESS_CLIENT_SECRET`).

### 3. Bootstrap Google Colab

1. Upload [`colab/bootstrap_ssh_tunnel.ipynb`](colab/bootstrap_ssh_tunnel.ipynb) to Google Colab.
2. Select **Runtime -> Change runtime type -> A100 GPU + High-RAM**.
3. Open **Secrets** (key icon in the left sidebar) and add three secrets with **Notebook access ON**:
   - `CF_TUNNEL_TOKEN` — your Cloudflare Named Tunnel token
   - `SSH_PUBLIC_KEY` — contents of `~/.ssh/colab_llm_ed25519.pub`
   - `PROXY_API_KEY` — the same secret from your local `.env`
4. Run the bootstrap cell and wait for `SSH_READY` and `TUNNEL_READY`.

### 4. Provision & Start the Model over SSH

From your local machine:

```bash
# 1. Verify SSH & hardware
ssh colab-llm 'nvidia-smi && free -h && df -h /content'

# 2. Sync proxy & remote scripts to Colab
ssh colab-llm 'mkdir -p /content/workspace'
scp -r proxy scripts/remote colab-llm:/content/workspace/

# 3. Install llama.cpp CUDA + cudart (Fix #1)
ssh colab-llm 'bash /content/workspace/remote/install_llama.sh'

# 4. Download DeepSeek-V4.1-Flash-1214 GGUF (~208 GiB)
ssh colab-llm 'bash /content/workspace/remote/download_model.sh'

# 5. Start llama-server on 127.0.0.1:8081
ssh colab-llm 'bash /content/workspace/remote/start_llama.sh'

# 6. Start authenticated SSE keepalive proxy on 127.0.0.1:8082
ssh colab-llm 'bash /content/workspace/remote/start_proxy.sh'
```

## Testing Locally

### 1. Launch Interactive Claude Code

```bash
./scripts/claude-colab.sh
```

### 2. Run a One-Shot Claude Code Smoke Test

```bash
./scripts/claude-colab.sh -p "Reply with exactly: OK"
```

### 3. Direct `curl` Verification (Edge Gate + Streaming SSE)

```bash
# Load .env
set -a && source .env && set +a

# Confirm unauthenticated requests are blocked (expect HTTP 403 at Cloudflare WAF or 401 at proxy)
curl -s -o /dev/null -w "Unauth HTTP %{http_code}\n" -X POST "${ANTHROPIC_BASE_URL}/v1/messages"

# Authenticated streaming SSE test (watch for `: keepalive` heartbeats + SSE chunks)
curl -N -sS -X POST "${ANTHROPIC_BASE_URL}/v1/messages" \
  -H "content-type: application/json" \
  -H "anthropic-version: 2023-06-01" \
  -H "x-api-key: ${PROXY_API_KEY}" \
  -d '{
    "model": "deepseek-v4.1-flash-1214",
    "max_tokens": 128,
    "stream": true,
    "thinking": {"type": "adaptive"},
    "messages": [{"role": "user", "content": "Say hello in five words."}]
  }'
```

## Configuration & Tuning

| Variable | Default | Where | Description |
| :--- | :--- | :--- | :--- |
| `ANTHROPIC_BASE_URL` | *(required)* | Local `.env` | Public tunnel URL (e.g. `https://llm.yourdomain.com`) |
| `PROXY_API_KEY` | *(required)* | Local `.env` & Colab Secret | Shared secret checked via `hmac.compare_digest` |
| `COLAB_MODEL_NAME` | `deepseek-v4.1-flash-1214` | Local `.env` | Model alias passed to Claude Code |
| `LLAMA_CTX_SIZE` | `32768` | Colab env | Context window for `llama-server` |
| `LLAMA_CUDA_FLAVOR` | `12.8` | Colab env | CUDA release flavor fetched from `ggml-org/llama.cpp` |
| `KEEPALIVE_INTERVAL` | `10.0` | Colab env | Seconds between `: keepalive` SSE heartbeats |
| `THINKING_BUDGET_TOKENS` | `64` | Colab env | Max Anthropic `thinking.budget_tokens` (`0` disables cap) |
| `MODEL_REPO_ID` | `AtomicChat/DeepSeek-V4.1-Flash-1214-Uncensored-GSQ-RCO-GGUF` | Colab env | Hugging Face GGUF repository |
| `MODEL_PATTERN` | `DeepSeek-V4.1-Flash-1214-GSQ-RCO-IQ2_XXS-Engram-Q3_K-*.gguf` | Colab env | GGUF shard glob pattern |

## Teardown

When you finish a coding session, click **Runtime -> Disconnect and delete runtime** in Google Colab to immediately stop Compute Unit burn.

## License

[MIT](LICENSE)
