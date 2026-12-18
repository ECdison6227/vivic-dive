"""Qwen Omni realtime backend: the optional 极速实时档 (Alibaba Cloud Model
Studio / DashScope, `qwen3.8-omni-flash-realtime`).

The app offers it as an opt-in switch next to the standard DeepSeek setup.
The planner (DeepSeek, DashScope or a custom gateway) still does delegated
multi-step work, and the app falls back to standard listening when this
connection drops.

Handshake, in the order the live API answers:

1. connect `wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=...`
   (Beijing) with `Authorization: Bearer $DASHSCOPE_API_KEY`. A configured
   DashScope base URL (the planner's `/compatible-mode/v1`) is normalised to
   the same host's `/api-ws/v1`;
2. wait for `session.created`;
3. send `session.update`: text replies unless `speak=True`, semantic VAD
   (`semantic_vad_ec`), tools in DashScope's nested
   `{"type": "function", "function": {...}}` form, without `check`;
4. wait for `session.updated`;
5. append 100 ms of silence: images are only accepted after some audio, so
   the first screen image goes through at once.

Screen images (`input_image_buffer.append`, one JPEG of at most 180 KB and
1280x720) are event driven, never a blind timer: one when the user starts
speaking, one before every tool result (after the UI had ~180 ms to settle),
and changed frames at most `max_fps` while the user is speaking. Silence sends
none, so video tokens stay low.

Context grows with every reply. After 10 replies, 180 s idle with history, or
one reply billed >= 6000 video tokens, a new connection is opened and
handshaken in the background, the last 3 turns are summarised into its
instructions, and it replaces the old one between turns. Audio that arrives
during the switch is held and replayed to the new connection, not dropped.
"""

from __future__ import annotations

import asyncio
import base64
import json
import ssl
import time
from collections import deque
from contextlib import suppress
from io import BytesIO
from typing import Any, AsyncIterator, Callable, Sequence
from urllib.parse import urlencode, urlsplit, urlunsplit

import certifi
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed

from ..config import ws_proxy
from ..providers.base import ProviderError
from ..types import Frame, ToolSpec
from .base import LiveEvent, Usage, resample_pcm16

DEFAULT_BASE_URL = "wss://dashscope.aliyuncs.com/api-ws/v1"
DEFAULT_MODEL = "qwen3.8-omni-flash-realtime"
DEFAULT_SILENCE_MS = 350
AUDIO_RATE = 16_000
SILENCE_SEED = b"\0" * (AUDIO_RATE // 10 * 2)  # 100 ms of PCM16 mono
MAX_IMAGE_BYTES = 180_000
MAX_IMAGE_SIZE = (1280, 720)
MIN_IMAGE_GAP_S = 0.5  # the API takes at most two images per second
TOOL_FRAME_DELAY_S = 0.18  # let the UI redraw before the after-action frame
ROTATE_AFTER_REPLIES = 10
ROTATE_IDLE_S = 180.0
ROTATE_VIDEO_TOKENS = 6000
ROTATE_RETRY_S = 30.0  # after a failed rotation, keep the old connection this long
SUMMARY_TURNS = 3
HANDSHAKE_TIMEOUT_S = 10.0
QUIET_WAIT_S = 30.0  # longest wait for a pause between turns before a switch
PENDING_CALL_TTL_S = 60.0
OMITTED_TOOLS = frozenset({"check"})  # answered by the local decider; misleads here
DISCONNECTED = "千问实时连接已断开，请重试或在设置中切回标准档"


def realtime_url(base_url: str | None, model: str) -> str:
    """The realtime WebSocket URL for a DashScope base URL.

    Accepts the default, a planner URL (`https://.../compatible-mode/v1`),
    an `/api-ws/v1` URL with or without `/realtime`, and plain hosts. Only
    the host (and any proxy prefix before `/compatible-mode`) is kept.
    """
    parts = urlsplit((base_url or DEFAULT_BASE_URL).strip())
    scheme = {"https": "wss", "http": "ws"}.get(parts.scheme.lower(), parts.scheme.lower() or "wss")
    host = parts.netloc or urlsplit(DEFAULT_BASE_URL).netloc
    path = parts.path.rstrip("/")
    if path.endswith("/realtime"):
        path = path[: -len("/realtime")]
    if "/compatible-mode" in path:
        path = path.split("/compatible-mode", 1)[0] + "/api-ws/v1"
    elif not path.endswith("/api-ws/v1"):
        path = (path[: -len("/v1")] if path.endswith("/v1") else path) + "/api-ws/v1"
    return urlunsplit((scheme, host, path + "/realtime", urlencode({"model": model}), ""))


def usage_from(u: dict[str, Any]) -> Usage:
    """DashScope `response.done` usage -> Usage.

    `input_tokens_details` holds text, audio and video tokens (the screen
    images are billed as video); `output_tokens_details` holds text and audio.
    """
    i = u.get("input_tokens_details") or u.get("input_token_details") or {}
    o = u.get("output_tokens_details") or u.get("output_token_details") or {}
    out = Usage(
        in_text=int(i.get("text_tokens") or 0),
        in_audio=int(i.get("audio_tokens") or 0),
        in_image=int(i.get("image_tokens") or 0),
        in_video=int(i.get("video_tokens") or 0),
        out_text=int(o.get("text_tokens") or 0),
        out_audio=int(o.get("audio_tokens") or 0),
    )
    if not i and u.get("input_tokens"):
        out.in_text = int(u["input_tokens"])
    if not o and u.get("output_tokens"):
        out.out_text = int(u["output_tokens"])
    return out


def encode_image(jpeg: bytes, *, max_bytes: int = MAX_IMAGE_BYTES, max_size: tuple[int, int] = MAX_IMAGE_SIZE) -> bytes:
    """One JPEG of at most `max_bytes` that fits in `max_size`."""
    from PIL import Image

    with Image.open(BytesIO(jpeg)) as im:
        if len(jpeg) <= max_bytes and im.width <= max_size[0] and im.height <= max_size[1]:
            return jpeg
        img = im.convert("RGB")
    img.thumbnail(max_size)
    data = b""
    for quality in (80, 70, 60, 50, 40):
        buf = BytesIO()
        img.save(buf, "JPEG", quality=quality, optimize=True)
        data = buf.getvalue()
        if len(data) <= max_bytes:
            return data
    while len(data) > max_bytes and min(img.size) > 64:
        img = img.resize((max(1, img.width * 3 // 4), max(1, img.height * 3 // 4)))
        buf = BytesIO()
        img.save(buf, "JPEG", quality=40, optimize=True)
        data = buf.getvalue()
    return data


def _brief(name: str, args: dict[str, Any]) -> str:
    """A few words about one tool call, for the hand-over summary."""
    if name in ("act", "draw"):
        lines = args.get("lines")
        text = "；".join(str(x) for x in lines) if isinstance(lines, list) else str(lines or "")
    elif name == "task":
        text = f"{args.get('op', '')} {args.get('text', '')}".strip()
    else:
        text = str(args.get("text") or args.get("target") or args.get("question") or "")
    return f"{name}({text[:60]})" if text else name


class QwenOmniBackend:
    max_fps = 1.0  # changed frames while the user speaks; silence sends none
    audio_rate = AUDIO_RATE
    prefers_crops = False
    supports_vision = True
    vendor = "qwen"

    def __init__(
        self,
        model: str = DEFAULT_MODEL,
        *,
        api_key: str | None,
        base_url: str | None = DEFAULT_BASE_URL,
        silence_ms: int = DEFAULT_SILENCE_MS,
        speak: bool = False,
        transcribe: str | None = None,
        dial: Callable[[str], Any] | None = None,
    ):
        if not api_key:
            raise ProviderError("no DashScope API key (set DASHSCOPE_API_KEY)")
        self.model = model or DEFAULT_MODEL
        self.name = f"qwen:{self.model}"
        self._key = api_key
        self.base_url = base_url or DEFAULT_BASE_URL
        self.silence_ms = silence_ms
        self.speak = speak
        self.transcribe = transcribe
        self._dial = dial  # tests: url -> async context manager yielding a websocket
        self._cm: Any = None
        self._ws: Any = None
        self._lock = asyncio.Lock()
        self._system = ""
        self._tools: list[ToolSpec] = []
        self._session: Any = None
        self._ring: Any = None
        self.frames_sent = 0
        self.reconnects = 0
        self.rotations = 0
        self.rotation_errors: list[str] = []
        self.disconnect_reason = ""
        self._last_image_t = -1e9
        self._speaking = False
        self._responding = False
        self._pending: dict[str, float] = {}
        self._calls: dict[str, tuple[str, dict[str, Any]]] = {}
        self._call_names: dict[str, str] = {}
        self._replies = 0
        self._reply_text = ""
        self._last_activity = time.monotonic()
        self._rotate_after = 0.0
        self._turns: deque[dict[str, Any]] = deque(maxlen=SUMMARY_TURNS)
        self._rotating: asyncio.Task | None = None
        self._buffering = False
        self._held_audio: list[bytes] = []
        self._bg: set[asyncio.Task] = set()
        self._closed = False

    # ------------------------------------------------------------ connection
    def url(self) -> str:
        return realtime_url(self.base_url, self.model)

    def session_update(self, system: str, tools: Sequence[ToolSpec]) -> dict:
        session: dict[str, Any] = {
            "modalities": ["text", "audio"] if self.speak else ["text"],
            "instructions": system,
            "input_audio_format": "pcm16",
            "turn_detection": {
                "type": "semantic_vad_ec",
                "threshold": 0.3,
                "silence_duration_ms": self.silence_ms,
            },
        }
        if self.speak:
            session["output_audio_format"] = "pcm24"
        if self.transcribe:
            session["input_audio_transcription"] = {"model": self.transcribe}
        nested = [
            {"type": "function", "function": {"name": t.name, "description": t.description, "parameters": t.parameters}}
            for t in tools
            if t.name not in OMITTED_TOOLS
        ]
        if nested:
            session["tools"] = nested
        return {"type": "session.update", "session": session}

    def bind_session(self, session: Any) -> None:
        """Called by Session.live_start: the frame ring for event-driven images."""
        self._session = session
        self._ring = getattr(session, "ring", None)

    async def connect(self, system: str, tools: Sequence[ToolSpec]) -> None:
        self._system = system
        self._tools = list(tools)
        self._closed = False
        self.disconnect_reason = ""
        self._cm, self._ws = await self._open(system)
        self._replies = 0
        self._last_activity = time.monotonic()

    async def _open(self, instructions: str) -> tuple[Any, Any]:
        """Connect and finish the handshake (created -> update -> updated -> seed)."""
        url = self.url()
        if self._dial is not None:
            cm = self._dial(url)
        else:
            cm = connect(
                url,
                ssl=ssl.create_default_context(cafile=certifi.where()),
                additional_headers={"Authorization": f"Bearer {self._key}"},
                max_size=16 << 20,
                proxy=ws_proxy(url),
            )
        ws = await cm.__aenter__()
        try:
            async with asyncio.timeout(HANDSHAKE_TIMEOUT_S):
                await self._expect(ws, "session.created")
                await ws.send(json.dumps(self.session_update(instructions, self._tools)))
                await self._expect(ws, "session.updated")
            seed = {"type": "input_audio_buffer.append", "audio": base64.b64encode(SILENCE_SEED).decode()}
            await ws.send(json.dumps(seed))
        except BaseException:
            with suppress(Exception):
                await cm.__aexit__(None, None, None)
            raise
        return cm, ws

    @staticmethod
    async def _expect(ws: Any, kind: str) -> dict:
        while True:
            try:
                ev = json.loads(await ws.recv())
            except ValueError:
                continue
            t = ev.get("type")
            if t == kind:
                return ev
            if t == "error":
                err = ev.get("error") or {}
                why = err.get("code") or err.get("message") or "error"
                raise ProviderError(f"DashScope realtime handshake failed at {kind}: {why}"[:200])

    async def _send(self, payload: dict) -> None:
        async with self._lock:
            ws = self._ws
            if ws is None:
                raise ProviderError("Qwen realtime WebSocket is not connected")
            await ws.send(json.dumps(payload))

    # ------------------------------------------------------------------ input
    async def send_audio(self, pcm: bytes, rate: int) -> None:
        if self._closed or self._ws is None:
            return
        data = resample_pcm16(pcm, rate, AUDIO_RATE)
        if self._buffering:
            self._held_audio.append(data)
            return
        self._maybe_rotate_idle()
        with suppress(ConnectionClosed):  # events() reports the disconnect
            await self._send({"type": "input_audio_buffer.append", "audio": base64.b64encode(data).decode()})

    async def send_frame(self, frame: Frame, note: str = "") -> bool:
        """LiveAgent's change-gated frames: only while the user is speaking,
        at most `max_fps`. Silence sends nothing (the frames that matter go
        out on speech start and before each tool result)."""
        if not self._speaking or time.monotonic() - self._last_image_t < 1.0 / max(self.max_fps, 0.05):
            return False
        return await self._send_image(frame)

    async def _send_image(self, frame: Frame, *, wait: bool = False) -> bool:
        gap = MIN_IMAGE_GAP_S - (time.monotonic() - self._last_image_t)
        if gap > 0:
            if not wait:
                return False
            await asyncio.sleep(gap)
        self._last_image_t = time.monotonic()
        data = await asyncio.to_thread(encode_image, frame.jpeg)
        await self._send({"type": "input_image_buffer.append", "image": base64.b64encode(data).decode()})
        self.frames_sent += 1
        return True

    async def push_latest(self) -> bool:
        """Send the newest screen frame now (speech start, after an action)."""
        ring = self._ring
        frame = ring.newest() if ring is not None else None
        if frame is None or self._closed:
            return False
        try:
            return await self._send_image(frame, wait=True)
        except (ProviderError, ConnectionClosed, OSError, ValueError):
            return False

    async def send_text(self, text: str) -> None:
        self._touch()
        await self._send(
            {
                "type": "conversation.item.create",
                "item": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]},
            }
        )
        self._responding = True
        await self._send({"type": "response.create"})

    async def send_tool_result(self, call_id: str, name: str, result: dict) -> None:
        self._touch()
        self._note_result(call_id, name, result)
        await asyncio.sleep(TOOL_FRAME_DELAY_S)
        await self.push_latest()
        try:
            await self._send(
                {
                    "type": "conversation.item.create",
                    "item": {
                        "type": "function_call_output",
                        "call_id": call_id,
                        "output": json.dumps(result, ensure_ascii=False),
                    },
                }
            )
            self._responding = True
            await self._send({"type": "response.create"})
        finally:
            self._pending.pop(call_id, None)

    # ----------------------------------------------------------------- output
    async def events(self) -> AsyncIterator[LiveEvent]:
        while True:
            ws = self._ws
            if ws is None:
                yield LiveEvent("closed")
                return
            try:
                raw = await ws.recv()
            except ConnectionClosed:
                if self._ws is not None and self._ws is not ws:
                    continue  # rotated: read the new connection
                if not self._closed:
                    self.disconnect_reason = DISCONNECTED
                    yield LiveEvent("error", text=self.disconnect_reason)
                yield LiveEvent("closed")
                return
            try:
                ev = json.loads(raw)
            except ValueError:
                continue
            for out in self._handle(ev):
                yield out

    def _handle(self, ev: dict[str, Any]) -> list[LiveEvent]:
        kind = ev.get("type", "")
        out: list[LiveEvent] = []
        if kind in (
            "response.text.delta",
            "response.output_text.delta",
            "response.audio_transcript.delta",
            "response.output_audio_transcript.delta",
        ):
            delta = ev.get("delta") or ""
            self._reply_text += delta
            out.append(LiveEvent("transcript_out", text=delta))
        elif kind in ("response.audio.delta", "response.output_audio.delta"):
            if self.speak:
                out.append(LiveEvent("audio_out", audio=base64.b64decode(ev.get("delta") or "")))
        elif kind == "conversation.item.input_audio_transcription.delta":
            out.append(LiveEvent("transcript_in", text=ev.get("delta") or ""))
        elif kind == "conversation.item.input_audio_transcription.completed":
            text = ev.get("transcript") or ""
            self._turns.append({"user": text.strip()[:60], "acts": [], "reply": ""})
            out.append(LiveEvent("transcript_in", text=text, final=True))
        elif kind == "input_audio_buffer.speech_started":
            self._speaking = True
            self._touch()
            self._spawn(self.push_latest())
            out.append(LiveEvent("activity", active=True))
        elif kind == "input_audio_buffer.speech_stopped":
            self._speaking = False
            self._touch()
            out.append(LiveEvent("activity", active=False))
        elif kind == "response.created":
            self._responding = True
        elif kind in ("response.output_item.added", "response.output_item.done"):
            item = ev.get("item") or {}
            if item.get("type") == "function_call" and item.get("call_id") and item.get("name"):
                self._call_names[str(item["call_id"])] = str(item["name"])
        elif kind == "response.function_call_arguments.done":
            try:
                args = json.loads(ev.get("arguments") or "{}")
            except ValueError:
                args = {"_raw": ev.get("arguments")}
            if not isinstance(args, dict):
                args = {"_raw": args}
            call_id = str(ev.get("call_id") or "")
            name = str(ev.get("name") or self._call_names.get(call_id, ""))
            if call_id:
                self._pending[call_id] = time.monotonic()
                self._calls[call_id] = (name, args)
            self._touch()
            out.append(LiveEvent("tool_call", call_id=call_id, name=name, args=args))
        elif kind == "response.done":
            resp = ev.get("response") or {}
            self._responding = False
            self._replies += 1
            self._touch()
            if resp.get("status") == "cancelled":
                out.append(LiveEvent("interrupted"))
            video = 0
            if resp.get("usage"):
                usage = usage_from(resp["usage"])
                video = usage.in_video
                out.append(LiveEvent("usage", usage=usage, meta={"video_tokens": video}))
            if self._reply_text.strip() and self._turns:
                self._turns[-1]["reply"] = self._reply_text.strip()[:60]
            self._reply_text = ""
            out.append(LiveEvent("turn_complete"))
            reason = self.rotation_due(video)
            if reason:
                self._start_rotation(reason)
        elif kind == "error":
            err = ev.get("error") or {}
            out.append(LiveEvent("error", text=str(err.get("code") or err.get("message") or "error")))
        return out

    # --------------------------------------------------------------- rotation
    def _touch(self) -> None:
        self._last_activity = time.monotonic()

    def _note_result(self, call_id: str, name: str, result: dict) -> None:
        if not self._turns:
            self._turns.append({"user": "", "acts": [], "reply": ""})
        _, args = self._calls.pop(call_id, (name, {}))
        ok = "成功" if result.get("ok", True) else "失败"
        self._turns[-1]["acts"].append(f"{_brief(name, args)}{ok}")

    def history_summary(self) -> str:
        """The last turns in a few Chinese lines, for the next session's instructions."""
        if not self._turns:
            return ""
        lines = ["[会话接续] 之前最近几轮的简要记录（只作参考，屏幕以最新画面为准，已做完的操作不要重复）："]
        for i, turn in enumerate(self._turns, 1):
            part = f"{i}. 用户：「{turn['user'] or '（未识别到文字）'}」"
            if turn["acts"]:
                part += "；执行：" + "，".join(turn["acts"][-4:])
            if turn["reply"]:
                part += f"；回复：{turn['reply']}"
            lines.append(part)
        return "\n".join(lines)

    def rotation_due(self, video_tokens: int = 0) -> str | None:
        if self._closed or time.monotonic() < self._rotate_after:
            return None
        if video_tokens >= ROTATE_VIDEO_TOKENS:
            return "video"
        if self._replies >= ROTATE_AFTER_REPLIES:
            return "replies"
        return None

    def _maybe_rotate_idle(self) -> None:
        if (
            self._replies > 0
            and self._rotating is None
            and time.monotonic() - self._last_activity >= ROTATE_IDLE_S
            and time.monotonic() >= self._rotate_after
            and self._quiet()
        ):
            self._start_rotation("idle")

    def _quiet(self) -> bool:
        """Between turns: nobody speaking, no reply streaming, no tool result owed."""
        now = time.monotonic()
        owed = any(now - t < PENDING_CALL_TTL_S for t in self._pending.values())
        return not (self._speaking or self._responding or owed)

    def _start_rotation(self, reason: str) -> None:
        if self._rotating is not None or self._closed:
            return
        self._rotating = asyncio.create_task(self._rotate(reason))

    async def _rotate(self, reason: str) -> None:
        """Open and handshake a new session, then swap it in between turns."""
        try:
            summary = self.history_summary()
            instructions = f"{self._system}\n\n{summary}" if summary else self._system
            try:
                cm, ws = await self._open(instructions)
            except Exception as exc:
                self.rotation_errors.append(f"{reason}: {type(exc).__name__}: {exc}"[:200])
                self._rotate_after = time.monotonic() + ROTATE_RETRY_S
                return
            try:
                deadline = time.monotonic() + QUIET_WAIT_S
                while not self._quiet():
                    if self._closed or time.monotonic() > deadline:
                        raise TimeoutError("no pause between turns")
                    await asyncio.sleep(0.05)
                await self._swap(cm, ws)
            except BaseException as exc:
                with suppress(Exception):
                    await cm.__aexit__(None, None, None)
                if isinstance(exc, Exception):
                    self.rotation_errors.append(f"{reason}: {type(exc).__name__}: {exc}"[:200])
                    self._rotate_after = time.monotonic() + ROTATE_RETRY_S
                    return
                raise
        finally:
            self._rotating = None

    async def _swap(self, cm: Any, ws: Any) -> None:
        """Make `ws` the connection. Audio sent meanwhile is held, then
        replayed in order, so no word is lost; the old one closes after."""
        if self._closed:
            raise ProviderError("closed")
        self._buffering = True
        try:
            async with self._lock:
                if self._closed or not self._quiet():
                    raise TimeoutError("session became busy before swap")
                old_cm = self._cm
                self._cm, self._ws = cm, ws
                while self._held_audio:
                    chunk = self._held_audio.pop(0)
                    await ws.send(
                        json.dumps({"type": "input_audio_buffer.append", "audio": base64.b64encode(chunk).decode()})
                    )
                self._buffering = False  # no await since the last check: nothing held is left behind
        finally:
            self._buffering = False
        self._replies = 0
        self._pending.clear()
        self._calls.clear()
        self.rotations += 1
        self._touch()
        if old_cm is not None:
            self._spawn(self._close_cm(old_cm))

    @staticmethod
    async def _close_cm(cm: Any) -> None:
        with suppress(Exception):
            await cm.__aexit__(None, None, None)

    def _spawn(self, coro) -> None:
        task = asyncio.create_task(coro)
        self._bg.add(task)
        task.add_done_callback(lambda t: (self._bg.discard(t), t.cancelled() or t.exception()))

    async def close(self) -> None:
        self._closed = True
        pending = [t for t in (self._rotating, *self._bg) if t is not None and not t.done()]
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
        cm, self._cm, self._ws = self._cm, None, None
        if cm is not None:
            with suppress(Exception):
                await cm.__aexit__(None, None, None)


def create(model: str, config, **kw) -> QwenOmniBackend:
    from ..config import Config

    # The config default (300 ms) is tuned for plain server VAD. Semantic VAD
    # answers better at 350 ms; a value the user set on purpose is kept.
    silence = kw.pop("silence_ms", None)
    if silence is None or silence == Config.__dataclass_fields__["live_silence_ms"].default:
        silence = DEFAULT_SILENCE_MS
    kw.setdefault("speak", False)
    return QwenOmniBackend(
        model or DEFAULT_MODEL,
        api_key=config.api_key("dashscope"),
        base_url=config.base_url("dashscope") or DEFAULT_BASE_URL,
        silence_ms=silence,
        **kw,
    )
