#!/usr/bin/env python3
"""
Authenticated aiohttp reverse proxy for llama-server on Google Colab.

Fixes implemented:
- Auth gate: validates x-api-key or Authorization: Bearer <key> against PROXY_API_KEY
  using constant-time comparison (hmac.compare_digest).
- Fix #2 (Cloudflare HTTP 524 prevention): for SSE streaming requests, immediately opens
  the HTTP 200 text/event-stream response and emits `: keepalive\n\n` SSE comment lines
  every KEEPALIVE_INTERVAL seconds (default 10s) — including during long initial prefills
  before llama-server sends its first byte.
- Fix #3 (Thinking budget cap): caps Anthropic `thinking.budget_tokens` (and converts
  unbounded `thinking: {"type": "adaptive"}`) to THINKING_BUDGET_TOKENS (default 64)
  so DeepSeek-V4.1-Flash streams visible answers immediately instead of burning 200+
  hidden reasoning tokens.
"""

import asyncio
import hmac
import json
import logging
import os
import time
from pathlib import Path
from typing import Any, Optional

import aiohttp
from aiohttp import web

logging.basicConfig(
    level=os.environ.get("PROXY_LOG_LEVEL", "INFO"),
    format="%(asctime)s [%(levelname)s] %(message)s",
)
log = logging.getLogger("colab-proxy")


def load_api_key() -> str:
    key = os.environ.get("PROXY_API_KEY", "").strip()
    if key:
        return key
    for candidate in (Path("/content/.env"), Path(".env")):
        if candidate.is_file():
            for line in candidate.read_text().splitlines():
                line = line.strip()
                if line.startswith("PROXY_API_KEY="):
                    val = line.split("=", 1)[1].strip().strip('"').strip("'")
                    if val:
                        return val
    raise RuntimeError("PROXY_API_KEY not found in environment or /content/.env")


PROXY_API_KEY = load_api_key()
UPSTREAM_URL = os.environ.get("LLAMA_UPSTREAM_URL", "http://127.0.0.1:8081").rstrip("/")
LISTEN_HOST = os.environ.get("PROXY_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("PROXY_PORT", "8082"))
KEEPALIVE_INTERVAL = float(os.environ.get("KEEPALIVE_INTERVAL", "10.0"))
THINKING_BUDGET_CAP = int(os.environ.get("THINKING_BUDGET_TOKENS", "64"))
UPSTREAM_TIMEOUT = float(os.environ.get("UPSTREAM_TIMEOUT", "900.0"))

HOP_BY_HOP_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
}


def extract_client_key(request: web.Request) -> Optional[str]:
    api_key = request.headers.get("x-api-key")
    if api_key:
        return api_key.strip()
    auth = request.headers.get("authorization", "")
    if auth.lower().startswith("bearer "):
        return auth[7:].strip()
    return None


def is_authorized(request: web.Request) -> bool:
    provided = extract_client_key(request)
    if not provided:
        return False
    return hmac.compare_digest(provided.encode("utf-8"), PROXY_API_KEY.encode("utf-8"))


def apply_thinking_cap(payload: dict[str, Any]) -> tuple[dict[str, Any], bool]:
    """
    Fix #3: Cap Anthropic thinking budget_tokens to THINKING_BUDGET_CAP.
    Converts `thinking: {"type": "adaptive"}` or uncapped/high `budget_tokens`
    to `{"type": "enabled", "budget_tokens": cap}`.
    """
    if THINKING_BUDGET_CAP <= 0:
        return payload, False

    thinking = payload.get("thinking")
    if thinking is None:
        return payload, False

    modified = False
    max_tokens = payload.get("max_tokens")
    effective_cap = THINKING_BUDGET_CAP
    if isinstance(max_tokens, int) and max_tokens > 1:
        effective_cap = min(effective_cap, max(1, max_tokens - 1))

    if isinstance(thinking, dict):
        t_type = thinking.get("type")
        if t_type == "adaptive":
            payload["thinking"] = {
                "type": "enabled",
                "budget_tokens": effective_cap,
            }
            modified = True
        elif t_type == "enabled":
            cur_budget = thinking.get("budget_tokens")
            if not isinstance(cur_budget, int) or cur_budget > effective_cap:
                payload["thinking"] = {
                    **thinking,
                    "budget_tokens": effective_cap,
                }
                modified = True
    elif isinstance(thinking, str) and thinking.lower() in ("adaptive", "enabled"):
        payload["thinking"] = {
            "type": "enabled",
            "budget_tokens": effective_cap,
        }
        modified = True

    return payload, modified


def filter_request_headers(headers: web.Request) -> dict[str, str]:
    out: dict[str, str] = {}
    for k, v in headers.items():
        lk = k.lower()
        if lk in HOP_BY_HOP_HEADERS:
            continue
        # Do not forward Cloudflare Access or external auth headers upstream
        if lk.startswith("cf-access-"):
            continue
        out[k] = v
    return out


async def handle_streaming(
    request: web.Request,
    session: aiohttp.ClientSession,
    target_url: str,
    forward_headers: dict[str, str],
    body_bytes: bytes,
) -> web.StreamResponse:
    """
    Fix #2: Immediately open the SSE response and send `: keepalive\n\n` every
    KEEPALIVE_INTERVAL seconds while waiting for upstream headers and between chunks.
    """
    resp = web.StreamResponse(
        status=200,
        headers={
            "Content-Type": "text/event-stream; charset=utf-8",
            "Cache-Control": "no-cache, no-transform",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )
    await resp.prepare(request)

    write_lock = asyncio.Lock()
    last_write = time.monotonic()
    done_event = asyncio.Event()

    async def safe_write(chunk: bytes) -> bool:
        nonlocal last_write
        async with write_lock:
            try:
                await resp.write(chunk)
                last_write = time.monotonic()
                return True
            except (ConnectionResetError, asyncio.CancelledError, RuntimeError):
                return False

    async def heartbeat_loop() -> None:
        while not done_event.is_set():
            try:
                await asyncio.wait_for(done_event.wait(), timeout=KEEPALIVE_INTERVAL)
                break
            except asyncio.TimeoutError:
                elapsed = time.monotonic() - last_write
                if elapsed >= KEEPALIVE_INTERVAL - 0.25:
                    ok = await safe_write(b": keepalive\n\n")
                    if not ok:
                        break
                    log.debug("Sent SSE keepalive heartbeat for %s", request.path)

    hb_task = asyncio.create_task(heartbeat_loop())
    t0 = time.monotonic()
    first_chunk_logged = False

    try:
        async with session.request(
            request.method,
            target_url,
            headers=forward_headers,
            data=body_bytes,
        ) as upstream:
            if upstream.status >= 400:
                err_text = await upstream.text()
                log.warning(
                    "Upstream streaming error %s on %s: %s",
                    upstream.status,
                    request.path,
                    err_text[:300],
                )
                err_payload = json.dumps(
                    {
                        "type": "error",
                        "error": {
                            "type": "api_error",
                            "message": f"Upstream HTTP {upstream.status}: {err_text[:500]}",
                        },
                    }
                )
                await safe_write(f"event: error\ndata: {err_payload}\n\n".encode("utf-8"))
            else:
                async for chunk in upstream.content.iter_any():
                    if not chunk:
                        continue
                    if not first_chunk_logged:
                        first_chunk_logged = True
                        log.info(
                            "First SSE chunk from upstream on %s in %.2fs",
                            request.path,
                            time.monotonic() - t0,
                        )
                    ok = await safe_write(chunk)
                    if not ok:
                        log.info("Client disconnected during stream on %s", request.path)
                        break
    except asyncio.CancelledError:
        log.info("Request cancelled on %s", request.path)
        raise
    except Exception as exc:
        log.exception("Proxy error during streaming request on %s", request.path)
        err_payload = json.dumps(
            {
                "type": "error",
                "error": {
                    "type": "api_error",
                    "message": f"Proxy upstream error: {exc}",
                },
            }
        )
        await safe_write(f"event: error\ndata: {err_payload}\n\n".encode("utf-8"))
    finally:
        done_event.set()
        hb_task.cancel()
        try:
            await hb_task
        except asyncio.CancelledError:
            pass
        try:
            await resp.write_eof()
        except Exception:
            pass

    return resp


async def proxy_handler(request: web.Request) -> web.StreamResponse:
    # Require valid API key on all endpoints
    if not is_authorized(request):
        return web.json_response(
            {
                "type": "error",
                "error": {
                    "type": "authentication_error",
                    "message": "Invalid or missing API key.",
                },
            },
            status=401,
        )

    body_bytes = await request.read()
    is_stream = False
    forward_headers = filter_request_headers(request.headers)

    # Parse JSON body for Anthropic /v1/messages & /v1/chat/completions
    content_type = request.headers.get("content-type", "").lower()
    if body_bytes and ("application/json" in content_type or request.path.startswith("/v1/")):
        try:
            payload = json.loads(body_bytes.decode("utf-8"))
            if isinstance(payload, dict):
                is_stream = bool(payload.get("stream", False))
                if request.path.rstrip("/").endswith("/messages"):
                    payload, capped = apply_thinking_cap(payload)
                    if capped:
                        log.info(
                            "Capped thinking budget_tokens=%s on %s",
                            payload["thinking"].get("budget_tokens"),
                            request.path,
                        )
                        body_bytes = json.dumps(payload).encode("utf-8")
        except (ValueError, UnicodeDecodeError):
            pass

    target_url = f"{UPSTREAM_URL}{request.rel_url}"
    session: aiohttp.ClientSession = request.app["client_session"]

    if is_stream:
        return await handle_streaming(request, session, target_url, forward_headers, body_bytes)

    # Non-streaming request
    try:
        async with session.request(
            request.method,
            target_url,
            headers=forward_headers,
            data=body_bytes if body_bytes else None,
        ) as upstream:
            resp_body = await upstream.read()
            resp_headers = {
                k: v
                for k, v in upstream.headers.items()
                if k.lower() not in HOP_BY_HOP_HEADERS
            }
            return web.Response(
                status=upstream.status,
                body=resp_body,
                headers=resp_headers,
            )
    except Exception as exc:
        log.exception("Upstream error on non-streaming %s", request.path)
        return web.json_response(
            {
                "type": "error",
                "error": {
                    "type": "api_error",
                    "message": f"Upstream connection failed: {exc}",
                },
            },
            status=502,
        )


async def on_startup(app: web.Application) -> None:
    timeout = aiohttp.ClientTimeout(
        total=UPSTREAM_TIMEOUT,
        connect=30.0,
        sock_connect=30.0,
        sock_read=UPSTREAM_TIMEOUT,
    )
    connector = aiohttp.TCPConnector(limit=32, keepalive_timeout=60)
    app["client_session"] = aiohttp.ClientSession(timeout=timeout, connector=connector)
    log.info(
        "Colab proxy listening on http://%s:%d -> %s (keepalive=%.1fs, thinking_cap=%d)",
        LISTEN_HOST,
        LISTEN_PORT,
        UPSTREAM_URL,
        KEEPALIVE_INTERVAL,
        THINKING_BUDGET_CAP,
    )


async def on_cleanup(app: web.Application) -> None:
    session = app.get("client_session")
    if session:
        await session.close()


def create_app() -> web.Application:
    app = web.Application(client_max_size=64 * 1024 * 1024)
    app.on_startup.append(on_startup)
    app.on_cleanup.append(on_cleanup)
    app.router.add_route("*", "/{path:.*}", proxy_handler)
    return app


if __name__ == "__main__":
    web.run_app(create_app(), host=LISTEN_HOST, port=LISTEN_PORT, print=None)
