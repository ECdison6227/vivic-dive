"""Small shared HTTP helpers for adapters (httpx only, no vendor SDKs)."""

from __future__ import annotations

import asyncio
import json
from typing import Any, AsyncIterator

import httpx

from ..config import _is_loopback
from ..redact import redact
from .base import ProviderError, StreamTiming

DEFAULT_TIMEOUT = httpx.Timeout(connect=10.0, read=60.0, write=30.0, pool=10.0)
USER_AGENT = "freefall/0.1"

# (base URL, direct) -> (event loop, pooled client). An httpx.AsyncClient belongs to
# the loop that first used it (its pool holds loop-owned sockets and locks),
# so a client from a finished loop must never be handed to the next one: the
# CLI runs several asyncio.run() blocks in one process.
_clients: dict[tuple[str, bool], tuple[asyncio.AbstractEventLoop, httpx.AsyncClient]] = {}


def _origin(url: str) -> str:
    """Keep local and remote pools separate without caching paths or query strings."""
    target = httpx.URL(url)
    return f"{target.scheme}://{target.netloc.decode('ascii')}"


def client(base_url: str = "", *, direct: bool = False) -> httpx.AsyncClient:
    """One pooled client per base URL and event loop so TLS sessions are reused."""
    loop = asyncio.get_running_loop()
    key = (base_url, direct)
    entry = _clients.get(key)
    if entry is None or entry[0] is not loop or entry[1].is_closed:
        # Match doctor: a local model should not require NO_PROXY to be reachable.
        use_env = (not direct) and (not _is_loopback(httpx.URL(base_url).host))
        c = httpx.AsyncClient(
            timeout=DEFAULT_TIMEOUT,
            headers={"user-agent": USER_AGENT},
            trust_env=use_env,
        )
        _clients[key] = (loop, c)
    else:
        c = entry[1]
    return c


async def aclose_all() -> None:
    """Close this loop's pooled clients. Clients from another loop cannot be
    closed safely from here; they are dropped and reclaimed by the GC."""
    loop = asyncio.get_running_loop()
    for key in [k for k, (owner, _) in _clients.items() if owner is loop]:
        await _clients.pop(key)[1].aclose()


def _safe_error_text(body: bytes, limit: int = 400) -> str:
    """Error message only, with credentials scrubbed. Drops account ids and
    other echoed fields; keeps the error code when the body has one."""
    text = body.decode("utf-8", "replace")
    try:
        data = json.loads(text)
        err = data.get("error", data) if isinstance(data, dict) else data
        if isinstance(err, list) and err and isinstance(err[0], dict):
            err = err[0].get("error", err[0])
        if isinstance(err, dict):
            text = str(err.get("message") or err.get("type") or err.get("status") or err)
            code = err.get("code") or err.get("status")
            if isinstance(code, (str, int)) and str(code) not in text:
                # After the message, not before: "invalid_api_key: Incorrect..."
                # reads to redact() as "api_key: <value>" and loses a word.
                text = f"{text} ({code})"
        else:
            text = str(err)
    except (ValueError, AttributeError):
        pass
    # Scrub before cutting, so a key is never left half-visible at the limit.
    return redact(text)[:limit]


async def _sse_data(resp: httpx.Response) -> AsyncIterator[str | None]:
    """Mark event boundaries with None, including a missing final blank line."""
    async for line in resp.aiter_lines():
        if not line:
            yield None
        elif line.startswith("data:"):
            data = line[5:].strip()
            if data == "[DONE]":
                break
            if data:
                yield data
    yield None


def _client_for(pool_key: str, direct: bool) -> httpx.AsyncClient:
    """Call `client(pool_key)` with a single positional arg on the default path
    so 1-arg test monkeypatches of `_http.client` continue to work."""
    if not direct:
        return client(pool_key)
    try:
        return client(pool_key, direct=True)
    except TypeError:
        return client(pool_key)


async def sse_json(
    url: str,
    *,
    headers: dict[str, str],
    payload: dict[str, Any],
    timing: StreamTiming | None = None,
    base_url: str = "",
) -> AsyncIterator[dict[str, Any]]:
    """POST `payload` and yield each SSE `data:` JSON object as it arrives.

    If a system HTTP proxy fails to connect (common on machines running local VPN/Clash
    proxies against domestic or custom gateways), retries once with a direct connection.
    """
    pool_key = base_url or _origin(url)
    attempts = (False, True) if not _is_loopback(httpx.URL(pool_key).host) else (False,)
    for idx, direct in enumerate(attempts):
        c = _client_for(pool_key, direct)
        yielded = False
        try:
            async with c.stream("POST", url, headers=headers, json=payload) as resp:
                if timing:
                    timing.mark_headers()
                if resp.status_code >= 400:
                    body = await resp.aread()
                    raise ProviderError(f"HTTP {resp.status_code} from {httpx.URL(url).host}: {_safe_error_text(body)}")
                pending: list[str] = []
                async for data in _sse_data(resp):
                    if data is None:
                        if not pending:
                            continue
                        raw = "\n".join(pending)
                        pending.clear()
                    elif pending:
                        pending.append(data)
                        continue
                    else:
                        # Some compatible servers omit separators between complete objects.
                        raw = data
                    try:
                        event = json.loads(raw)
                    except json.JSONDecodeError as exc:
                        # Only an incomplete first line can continue after a newline.
                        if data is not None and exc.pos == len(raw):
                            pending.append(data)
                        continue
                    if isinstance(event, dict):
                        yielded = True
                        yield event
                return
        except (httpx.ProxyError, httpx.ConnectError):
            if yielded or idx + 1 >= len(attempts):
                raise


async def post_json(
    url: str, *, headers: dict[str, str], payload: dict[str, Any], base_url: str = "", timeout: float | None = None
) -> dict[str, Any]:
    pool_key = base_url or _origin(url)
    attempts = (False, True) if not _is_loopback(httpx.URL(pool_key).host) else (False,)
    last_exc: Exception | None = None
    for idx, direct in enumerate(attempts):
        c = _client_for(pool_key, direct)
        try:
            resp = await c.post(url, headers=headers, json=payload, timeout=timeout or DEFAULT_TIMEOUT)
            if resp.status_code >= 400:
                raise ProviderError(
                    f"HTTP {resp.status_code} from {httpx.URL(url).host}: {_safe_error_text(resp.content)}"
                )
            return resp.json()
        except (httpx.ProxyError, httpx.ConnectError) as exc:
            last_exc = exc
            if idx + 1 >= len(attempts):
                raise
    raise last_exc or ProviderError("request failed")
