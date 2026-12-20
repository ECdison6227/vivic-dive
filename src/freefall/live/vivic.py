"""Vivic Live full-duplex realtime voice backend (`/v1/realtime`, MOSS-Live compatible).

Connects to either a hosted Vivic Live gateway (set `VIVIC_VOICE_URL`, e.g. `wss://example.com/duplex/v1/realtime`)
or a local self-hosted Vivic Live server (`ws://127.0.0.1:18790/v1/realtime`).

Architecture role in Vivic Dive:
- Owns full-duplex voice interaction: 16 kHz PCM16 uplink, 24 kHz PCM16 downlink,
  instant barge-in (`response.audio.stop` / `response.interrupted`), backchannel &
  self-echo filtering, voice switching (`change_voice`), structured cards (`response.card`),
  and exact client playhead receipts (`playback.chunk.completed` / `playback.completed`
  / `playback.stopped`).
- Because Vivic Live's LLM is text-first (ignores binary `0x01` video frames), it does
  NOT receive raw screen pixels. Instead, `VivicDiveOrchestrator` injects ultra-compact
  desktop/queue/hub context via `session.thinking.append` (silent, never triggers chatter)
  and feeds task progress/outcomes back via `session.commentary.append` & tool results.
"""

from __future__ import annotations

import asyncio
import json
import os
import time
import uuid
from typing import Any, AsyncIterator, Sequence
from urllib.parse import urlencode, urlsplit, urlunsplit

import websockets

from ..config import _is_loopback, check_base_url, ws_proxy
from ..types import Frame, ToolSpec
from .base import LiveEvent, resample_pcm16

DEFAULT_VIVIC_URL = "wss://example.com/duplex/v1/realtime"
DEFAULT_VIVIC_MODEL = "duplex-live-1"
FRAME_BYTES_16K = 640  # 20 ms mono 16 kHz PCM16
HEARTBEAT_INTERVAL_S = 15.0


def normalize_vivic_ws_url(raw_url: str, model: str, user: str = "vivic-dive") -> str:
    """Turn an HTTP(S)/WS(S) Vivic Live base or full endpoint URL into a valid
    `/v1/realtime?model=...&user=...` WebSocket URL."""
    raw = (raw_url or DEFAULT_VIVIC_URL).strip()
    parts = urlsplit(raw)
    scheme = parts.scheme.lower()
    if scheme == "https":
        scheme = "wss"
    elif scheme == "http":
        scheme = "ws"
    elif scheme not in ("ws", "wss"):
        raise ValueError(f"Vivic Live URL 必须使用 wss:// 或本机 ws://，收到: {scheme!r}")
    if not parts.hostname:
        raise ValueError("Vivic Live URL 缺少主机名")
    if scheme == "ws" and not _is_loopback(parts.hostname):
        raise ValueError("非本机 Vivic Live 地址必须使用加密连接 wss://")

    path = parts.path.rstrip("/")
    if not path.endswith("/v1/realtime"):
        path = (path + "/v1/realtime") if path else "/v1/realtime"

    query = urlencode({"model": model or DEFAULT_VIVIC_MODEL, "user": user})
    return urlunsplit((scheme, parts.netloc, path, query, ""))


class VivicLiveBackend:
    """Full-duplex MOSS-Live `/v1/realtime` client implementing `LiveBackend`."""

    max_fps: float = 0.0  # text-first full-duplex voice front-end; vision handled by orchestrator
    audio_rate: int = 16_000  # Vivic Live uplink expects 16 kHz mono PCM16
    output_rate: int = 24_000  # matches Freefall VoicePlayer natively
    prefers_crops: bool = False
    supports_vision: bool = False
    is_orchestrated_voice: bool = True

    def __init__(
        self,
        model: str = DEFAULT_VIVIC_MODEL,
        *,
        api_key: str | None = None,
        base_url: str | None = None,
        speaker: str | None = None,
        speak: bool = True,
        user: str = "vivic-dive",
        cards: bool = True,
        delegation_announce: str = "auto",
        connect_timeout_s: float = 15.0,
    ) -> None:
        self.model = (model or DEFAULT_VIVIC_MODEL).strip()
        self.silent_output = self.model == "vivic-live-dive" or speak is False
        self.name = f"vivic:{self.model}"
        self.base_url = (base_url or os.environ.get("VIVIC_VOICE_URL") or DEFAULT_VIVIC_URL).strip()
        self._api_key = (api_key or "").strip()
        self.speaker = (speaker or os.environ.get("VIVIC_VOICE_SPEAKER") or "").strip()
        self.user = user
        self.cards = cards
        self.delegation_announce = delegation_announce
        self.connect_timeout_s = connect_timeout_s

        parts = urlsplit(self.base_url)
        if not self._api_key and not _is_loopback(parts.hostname):
            raise ValueError(
                "缺少 Vivic Live 语音密钥：请在设置里填写 VIVIC_VOICE_KEY，或将地址指向本机 Vivic Live 服务。"
            )

        self._ws: Any = None
        self._send_lock = asyncio.Lock()
        self._heartbeat_task: asyncio.Task | None = None
        self._pending_pings: list[int] = []
        self._remainder = bytearray()
        self._closed = False
        self._connected_at: float | None = None
        self._last_send_at: float | None = None
        self._active_run_id: str | None = None
        self._last_chunk_id: str | None = None
        self._active_audio_text: str = ""
        self._delegation_calls: set[str] = set()
        self._pending_delegations: dict[int, str] = {}
        self._pending_tool_calls: dict[int, str] = {}
        self._early_completions: dict[int, tuple[str, str, bool]] = {}
        self.session_id: str | None = None
        self.frames_sent: int = 0

    @property
    def idle_s(self) -> float:
        if self._last_send_at is None:
            return 0.0
        return max(0.0, time.monotonic() - self._last_send_at)

    def _ws_url(self) -> str:
        return normalize_vivic_ws_url(self.base_url, self.model, user=self.user)

    async def _send_json(self, payload: dict[str, Any]) -> None:
        if self._closed or self._ws is None:
            return
        async with self._send_lock:
            if self._closed or self._ws is None:
                return
            await self._ws.send(json.dumps(payload, ensure_ascii=False))
            self._last_send_at = time.monotonic()

    async def _send_binary(self, chunk: bytes) -> None:
        if self._closed or self._ws is None or not chunk:
            return
        async with self._send_lock:
            if self._closed or self._ws is None:
                return
            await self._ws.send(chunk)
            self._last_send_at = time.monotonic()

    async def connect(self, system: str, tools: Sequence[ToolSpec]) -> None:
        url = self._ws_url()
        headers: dict[str, str] = {}
        if self._api_key:
            headers["Authorization"] = f"Bearer {self._api_key}"

        proxy = ws_proxy(url)
        try:
            self._ws = await asyncio.wait_for(
                websockets.connect(
                    url,
                    additional_headers=headers or None,
                    max_size=4 << 20,
                    compression=None,
                    proxy=proxy,
                ),
                timeout=self.connect_timeout_s,
            )
        except websockets.exceptions.InvalidStatus:
            # Server replied (e.g. HTTP 401/403 bad key): do not waste time retrying direct.
            raise
        except Exception:
            if proxy is None:
                raise
            # Local VPN/Clash proxy may reject domestic/custom WS endpoints: retry once direct.
            self._ws = await asyncio.wait_for(
                websockets.connect(
                    url,
                    additional_headers=headers or None,
                    max_size=4 << 20,
                    compression=None,
                    proxy=None,
                ),
                timeout=self.connect_timeout_s,
            )
        self._connected_at = time.monotonic()
        self._last_send_at = self._connected_at

        # 1. Attach session with client delegation enabled
        await self._send_json(
            {
                "action": "attach_session",
                "delegation": {"type": "client"},
                "memory_scope": "session",
            }
        )
        await self._wait_for_action("session_attached")

        # Client-paced playback makes the gateway wait for speaker receipts.
        if not self.silent_output:
            await self._send_json(
                {
                    "action": "media.configure",
                    "output_audio": {"format": "pcm16", "sample_rate": self.output_rate},
                    "playback": "client",
                }
            )
            if self.speaker:
                await self.change_voice(self.speaker)

        # 4. Register persona + tools
        vivic_tools = []
        reserved = {"delegate_task", "cancel_task", "show_card", "change_voice"}
        for t in tools:
            if t.name in reserved:
                continue
            vivic_tools.append(
                {
                    "name": t.name,
                    "description": t.description,
                    "parameters": t.parameters,
                    "execution_mode": "sync",
                }
            )

        await self._send_json(
            {
                "action": "session.update",
                "session": {
                    "persona": {"name": "Vivic Dive", "prompt": system[:7800]},
                    "tools": vivic_tools,
                    "cards": self.cards,
                    "delegation_announce": self.delegation_announce,
                    **({"output_voice": "off"} if self.silent_output else {}),
                },
            }
        )
        updated = await self._wait_for_action("session.updated")
        err = (updated.get("data") or {}).get("error")
        if err:
            raise RuntimeError(f"Vivic Live 会话配置失败: {err}")

        self._heartbeat_task = asyncio.create_task(self._heartbeat_loop())

    async def _wait_for_action(self, wanted: str) -> dict[str, Any]:
        deadline = time.monotonic() + self.connect_timeout_s
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"Vivic Live 握手等待 {wanted} 超时")
            raw = await asyncio.wait_for(self._ws.recv(), timeout=rem)
            if isinstance(raw, bytes):
                continue
            msg = json.loads(raw)
            action = msg.get("action")
            data = msg.get("data") or {}
            if action == "session_attached":
                self.session_id = data.get("session_id")
            if action == "media.configured":
                sr = (data.get("output_audio") or {}).get("sample_rate")
                if sr in (16_000, 24_000, 48_000):
                    self.output_rate = int(sr)
            if action == "error":
                err = data.get("error") or {}
                code = err.get("code", "")
                detail = err.get("message", "Vivic Live 连接出错")
                # Non-fatal when older servers do not support media.configure or requested speaker
                if code in ("unsupported_action", "invalid_public_request") and wanted == "session.updated":
                    continue
                raise RuntimeError(f"Vivic Live 错误 ({code}): {detail}")
            if action == wanted:
                return msg

    async def _heartbeat_loop(self) -> None:
        try:
            while not self._closed:
                await asyncio.sleep(HEARTBEAT_INTERVAL_S)
                if self._closed:
                    return
                if len(self._pending_pings) >= 3:
                    await self.close()
                    return
                ts = int(time.time() * 1000)
                self._pending_pings.append(ts)
                await self._send_json({"action": "ping", "timestamp": ts})
        except asyncio.CancelledError:
            return
        except Exception:
            return

    # ------------------------------------------------------------------ uplink
    async def send_audio(self, pcm: bytes, rate: int) -> None:
        if self._closed or not pcm:
            return
        pcm16 = resample_pcm16(pcm, rate, self.audio_rate)
        self._remainder.extend(pcm16)
        while len(self._remainder) >= FRAME_BYTES_16K:
            frame = bytes(self._remainder[:FRAME_BYTES_16K])
            del self._remainder[:FRAME_BYTES_16K]
            await self._send_binary(frame)

    async def send_frame(self, frame: Frame, note: str = "") -> bool:
        """Vivic Live's cascaded voice gateway does not consume raw JPEG frames.
        Only optional compact text notes are forwarded silently as thinking facts."""
        if note.strip():
            await self.push_thinking(note.strip()[:500])
            self.frames_sent += 1
            return True
        return False

    async def send_text(self, text: str) -> None:
        """Speakable application update pushed to Vivic Live."""
        clean = text.strip()
        if not clean:
            return
        await self.push_commentary(clean, status="completed")

    async def push_thinking(self, content: str, *, delegation_id: str | None = None) -> None:
        """Silent context fact (never triggers the assistant to speak)."""
        clean = content.strip()[:1900]
        if not clean:
            return
        payload: dict[str, Any] = {
            "action": "session.thinking.append",
            "event_id": "ev_" + uuid.uuid4().hex[:16],
            "content": clean,
        }
        if delegation_id:
            payload["delegation_id"] = delegation_id
        await self._send_json(payload)

    async def push_commentary(
        self,
        content: str,
        *,
        delegation_id: str | None = None,
        task_id: int | None = None,
        status: str = "completed",
        silent: bool = False,
    ) -> None:
        """Progress or completion update that Vivic Live may concisely voice (or settle silently)."""
        clean = content.strip()[:1800]
        if not clean:
            return
        settle_silently = self.silent_output or (silent and status == "completed")
        pending_cid: str | None = None
        pending_tid: int | None = None
        if delegation_id is None and status in ("completed", "failed", "cancelled"):
            if task_id is not None and task_id in self._pending_tool_calls:
                pending_tid = task_id
                pending_cid = self._pending_tool_calls[task_id]
            elif task_id is None and len(self._pending_tool_calls) == 1:
                pending_tid, pending_cid = next(iter(self._pending_tool_calls.items()))
        if pending_cid:
            next_hint = (
                "操作已结束，无需语音播报。"
                if settle_silently
                else "操作已结束并核实，请直接用一句简短自然的话告诉用户结果，无需再次调用 look 或 operate。"
            )
            out = json.dumps(
                {
                    "ok": status == "completed",
                    "cancelled": status == "cancelled",
                    "silent": settle_silently,
                    "summary": clean[:1600],
                    "next": next_hint,
                },
                ensure_ascii=False,
            )
            await self._send_json(
                {
                    "action": "conversation.item.create",
                    "item": {
                        "id": f"item_out_{pending_cid}",
                        "type": "function_call_output",
                        "call_id": pending_cid,
                        "output": out,
                    },
                }
            )
            if status != "cancelled" and not settle_silently:
                await self._send_json({"action": "response.create", "response": {"call_ids": [pending_cid]}})
            if pending_tid is not None:
                self._pending_tool_calls.pop(pending_tid, None)
            return
        payload: dict[str, Any] = {
            "action": "session.commentary.append",
            "event_id": "ev_" + uuid.uuid4().hex[:16],
            "status": "failed" if status == "cancelled" else status,
            "content": clean,
        }
        resolved_dlg = delegation_id
        resolved_dlg_tid: int | None = None
        if resolved_dlg is None and status in ("completed", "failed", "cancelled"):
            if task_id is not None and task_id in self._pending_delegations:
                resolved_dlg_tid = task_id
                resolved_dlg = self._pending_delegations[task_id]
            elif task_id is None and len(self._pending_delegations) == 1:
                resolved_dlg_tid, resolved_dlg = next(iter(self._pending_delegations.items()))
            elif task_id is not None:
                # Task finished before send_tool_result bound call_id: cache briefly to prevent dangling calls.
                self._early_completions[task_id] = (status, clean, settle_silently)
                if len(self._early_completions) > 32:
                    self._early_completions.pop(next(iter(self._early_completions)))
        if resolved_dlg:
            payload["delegation_id"] = resolved_dlg
            if self.silent_output:
                payload["silent"] = True
        elif settle_silently:
            # Cache early completion above even if the tool call has not bound its id yet.
            await self.push_thinking(clean)
            return
        await self._send_json(payload)
        if resolved_dlg_tid is not None:
            self._pending_delegations.pop(resolved_dlg_tid, None)

    def resolve_task_id(self, call_id: str) -> int | None:
        """Look up the local queued task_id associated with a remote tool or delegation call_id."""
        if not call_id:
            return None
        for tid, cid in self._pending_delegations.items():
            if cid == call_id:
                return tid
        for tid, cid in self._pending_tool_calls.items():
            if cid == call_id:
                return tid
        return None

    async def release_task_call(self, task_id: int, *, status: str = "cancelled", summary: str = "任务已取消") -> None:
        """Ensure a cancelled/superseded queued task never leaves a pending tool call dangling."""
        if task_id in self._pending_tool_calls or task_id in self._pending_delegations:
            await self.push_commentary(summary, task_id=task_id, status=status)

    async def change_voice(self, voice_name: str) -> None:
        if not self.silent_output and voice_name.strip():
            await self._send_json({"action": "change_voice", "voice_name": voice_name.strip()})

    async def send_tool_result(self, call_id: str, name: str, result: dict) -> None:
        if self._closed:
            return
        async_started = name == "operate" and bool(result.get("ok")) and result.get("status") in ("queued", "active")
        tid_raw = result.get("task_id")
        tid = int(tid_raw) if isinstance(tid_raw, int) else None
        if call_id in self._delegation_calls:
            self._delegation_calls.discard(call_id)
            ok = bool(result.get("ok", True))
            summary = str(
                result.get("summary")
                or result.get("note")
                or result.get("error")
                or json.dumps(result, ensure_ascii=False)
            )[:1600]
            if async_started and tid is not None:
                early = self._early_completions.pop(tid, None)
                if early is not None:
                    await self.push_commentary(early[1], delegation_id=call_id, status=early[0], silent=early[2])
                else:
                    self._pending_delegations[tid] = call_id
                    await self.push_thinking(summary, delegation_id=call_id)
            else:
                await self.push_commentary(summary, delegation_id=call_id, status="completed" if ok else "failed")
            return
        if async_started and tid is not None:
            # Hold sync tool call keyed by task_id until the queued task finishes/cancels so Vivic Live speaks once.
            self._pending_tool_calls[tid] = call_id
            early = self._early_completions.pop(tid, None)
            if early is not None:
                await self.push_commentary(early[1], task_id=tid, status=early[0], silent=early[2])
            return
        safe_res = dict(result)
        if self.silent_output:
            safe_res["silent"] = True
        if isinstance(safe_res.get("summary"), str):
            safe_res["summary"] = safe_res["summary"][:1800]
        output = json.dumps(safe_res, ensure_ascii=False)
        if len(output) > 7600:
            output = json.dumps(
                {
                    "ok": bool(result.get("ok", True)),
                    "summary": str(result.get("summary") or "")[:1800],
                    "silent": bool(safe_res.get("silent")),
                },
                ensure_ascii=False,
            )
        await self._send_json(
            {
                "action": "conversation.item.create",
                "item": {
                    "id": f"item_out_{call_id}",
                    "type": "function_call_output",
                    "call_id": call_id,
                    "output": output,
                },
            }
        )
        if not safe_res.get("silent"):
            await self._send_json({"action": "response.create", "response": {"call_ids": [call_id]}})

    # ------------------------------------------------------- playback receipts
    async def ack_chunk(self, run_id: str, chunk_id: str) -> None:
        if self.silent_output or not run_id or not chunk_id:
            return
        await self._send_json({"action": "playback.chunk.completed", "run_id": run_id, "chunk_id": chunk_id})

    async def report_playback_completed(self, run_id: str) -> None:
        if self.silent_output or not run_id:
            return
        await self._send_json({"action": "playback.completed", "run_id": run_id})

    async def report_playback_stopped(self, run_id: str, played_audio_ms: float) -> None:
        if self.silent_output or not run_id:
            return
        await self._send_json(
            {
                "action": "playback.stopped",
                "run_id": run_id,
                "played_audio_ms": max(0, int(round(played_audio_ms))),
            }
        )

    # ---------------------------------------------------------------- downlink
    async def events(self) -> AsyncIterator[LiveEvent]:
        if self._ws is None:
            yield LiveEvent(kind="closed")
            return
        try:
            async for raw in self._ws:
                if isinstance(raw, bytes):
                    if self.silent_output:
                        continue
                    pcm24 = resample_pcm16(raw, self.output_rate, 24_000) if self.output_rate != 24_000 else raw
                    yield LiveEvent(
                        kind="audio_out",
                        audio=pcm24,
                        meta={"run_id": self._active_run_id or "", "chunk_id": self._last_chunk_id or ""},
                    )
                    continue
                try:
                    msg = json.loads(raw)
                except json.JSONDecodeError:
                    continue
                for ev in self._translate(msg):
                    yield ev
        except websockets.ConnectionClosed:
            pass
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            yield LiveEvent(kind="error", text=f"Vivic Live 连接异常: {exc}")
        finally:
            yield LiveEvent(kind="closed")

    def _translate(self, msg: dict[str, Any]) -> list[LiveEvent]:
        action = msg.get("action")
        data = msg.get("data") or {}
        if action == "pong":
            ts = data.get("client_timestamp")
            if ts in self._pending_pings:
                idx = self._pending_pings.index(ts)
                del self._pending_pings[: idx + 1]
            return []
        if action == "input.speech.started":
            return [LiveEvent(kind="activity", active=True)]
        if action == "input.speech.stopped":
            return [LiveEvent(kind="activity", active=False)]
        if action == "input.transcript.updated":
            return [LiveEvent(kind="transcript_in", text=str(data.get("text") or ""), final=False)]
        if action in ("input.transcript.done", "input.transcript.revised"):
            return [
                LiveEvent(
                    kind="transcript_in",
                    text=str(data.get("text") or ""),
                    final=True,
                    meta={"turn": data.get("turn", ""), "revised": action == "input.transcript.revised"},
                )
            ]
        if self.silent_output and action in ("response.audio.started", "response.audio.context"):
            return []
        if action == "response.audio.started":
            self._active_run_id = str(data.get("run_id") or "")
            self._active_audio_text = ""
            return [
                LiveEvent(kind="run_started", meta={"run_id": self._active_run_id, "turn_id": data.get("turn_id", "")})
            ]
        if action == "response.audio.context":
            run_id = str(data.get("run_id") or self._active_run_id or "")
            chunk_id = str(data.get("chunk_id") or "")
            self._active_run_id = run_id or self._active_run_id
            self._last_chunk_id = chunk_id
            try:
                duration_ms = float(data.get("duration_ms") or 0)
            except (TypeError, ValueError):
                duration_ms = 0.0
            return [
                LiveEvent(
                    kind="audio_context",
                    meta={
                        "run_id": run_id,
                        "chunk_id": chunk_id,
                        "duration_ms": duration_ms,
                        "char_offset": data.get("char_offset"),
                    },
                )
            ]
        if action == "output.transcript.updated":
            snap = str(data.get("text") or "")
            run_id = str(data.get("run_id") or "")
            silent = self.silent_output or data.get("silent_output") is True
            if silent and run_id and run_id != self._active_run_id:
                self._active_run_id = run_id
                self._active_audio_text = ""
            delta = snap[len(self._active_audio_text) :] if snap.startswith(self._active_audio_text) else snap
            self._active_audio_text = snap
            if not delta:
                return []
            return [
                LiveEvent(
                    kind="transcript_out",
                    text=delta,
                    final=False,
                    meta={"run_id": run_id, "full": snap, "silent_output": silent},
                )
            ]
        if action == "output.transcript.done":
            snap = str(data.get("text") or "")
            self._active_audio_text = ""
            return [LiveEvent(kind="turn_complete", text=snap, final=True, meta={"run_id": data.get("run_id", "")})]
        if action == "response.audio.stop":
            run_id = str(data.get("run_id") or self._active_run_id or "")
            self._active_audio_text = ""
            return [LiveEvent(kind="interrupted", meta={"run_id": run_id, "reason": data.get("reason", "barge_in")})]
        if action == "response.interrupted":
            run_id = str(data.get("run_id") or self._active_run_id or "")
            self._active_audio_text = ""
            return [
                LiveEvent(
                    kind="interrupted",
                    text=str(data.get("text") or ""),
                    meta={"run_id": run_id, "reason": data.get("reason", "user_speech")},
                )
            ]
        if action == "response.ended":
            self._active_audio_text = ""
            return [
                LiveEvent(
                    kind="run_ended", meta={"run_id": data.get("run_id", ""), "status": data.get("status", "completed")}
                )
            ]
        if action == "response.function_call_arguments.done":
            name = str(data.get("name") or "")
            call_id = str(data.get("call_id") or "")
            raw_args = data.get("arguments") or "{}"
            try:
                args = json.loads(raw_args) if isinstance(raw_args, str) else dict(raw_args)
            except Exception:
                args = {}
            if not isinstance(args, dict):
                args = {}
            return [LiveEvent(kind="tool_call", call_id=call_id, name=name, args=args)]
        if action == "session.delegation.created":
            dlg = data.get("delegation") or {}
            dlg_id = str(dlg.get("id") or "")
            objective = str(data.get("objective") or "").strip()
            if dlg_id and objective:
                self._delegation_calls.add(dlg_id)
                return [
                    LiveEvent(
                        kind="tool_call",
                        call_id=dlg_id,
                        name="operate",
                        args={"intent": objective, "op": "new"},
                    )
                ]
            return []
        if action == "session.delegation.cancelled":
            dlg_id = str((data.get("delegation") or {}).get("id") or data.get("delegation_id") or "")
            return [LiveEvent(kind="tool_cancel", args={"ids": [dlg_id] if dlg_id else []})]
        if action == "response.card":
            card = data.get("card")
            if isinstance(card, dict):
                return [LiveEvent(kind="card", args=card, meta={"card_id": data.get("card_id", "")})]
            return []
        if action == "voice_changed":
            return [
                LiveEvent(kind="voice_changed", text=str(data.get("label") or data.get("name") or ""), meta=dict(data))
            ]
        if action == "session.closing":
            reason = str(data.get("reason") or data.get("code") or "语音会话已结束")
            return [LiveEvent(kind="error", text=reason)]
        if action == "error":
            err = data.get("error") or {}
            return [LiveEvent(kind="error", text=str(err.get("message") or err.get("code") or "Vivic Live 错误"))]
        return []

    async def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        if self._heartbeat_task is not None:
            hb = self._heartbeat_task
            self._heartbeat_task = None
            if hb is not asyncio.current_task():
                hb.cancel()
                try:
                    await hb
                except asyncio.CancelledError:
                    pass
        ws, self._ws = self._ws, None
        if ws is not None:
            try:
                await ws.close()
            except Exception:
                pass


def create(model: str, config, **kw) -> VivicLiveBackend:
    env_url = os.environ.get("VIVIC_VOICE_URL", "").strip()
    raw_url = env_url or config.base_url_unchecked("vivic") or DEFAULT_VIVIC_URL
    check_base_url("vivic", raw_url)
    return VivicLiveBackend(
        model or DEFAULT_VIVIC_MODEL,
        api_key=config.api_key("vivic"),
        base_url=raw_url,
        speaker=os.environ.get("VIVIC_VOICE_SPEAKER", ""),
        speak=kw.get("speak", True),
    )
