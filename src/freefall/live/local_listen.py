"""Local always-on open-source voice backend (`sherpa-onnx` + Silero VAD +
SenseVoice-Small / Qwen3-ASR-0.6B).

Plugs directly into `LiveAgent` (`LiveBackend`) over the existing WebSocket
`kind=2` PCM16 stream so the wire protocol, `<1 ms` emergency stop bypass,
`instant` fast-path, and `operate` (`new` / `amend` / `cancel` / `stop`)
queue orchestration are all reused without duplication.

Audio stays strictly on this Mac: local VAD, minimum duration/energy, and
filler filtering run on-device. When idle, recognized commands pass straight
through with zero extra router round-trip (Skydive quiet-room experience);
only mid-task barge-in utterances are routed with text-only context to decide
`amend` / `cancel` / `stop` / `ignore`. Ignored utterances are dropped silently
with zero logging or telemetry.
"""

from __future__ import annotations

import asyncio
import json
import math
import queue
import sys
import threading
import time
import uuid
from collections import Counter
from contextlib import suppress
from dataclasses import dataclass
from pathlib import Path
from typing import Any, AsyncIterator, Awaitable, Callable, Protocol, Sequence

from ..audio.utterance import (
    clean_transcript,
    ends_with_connector,
    is_filler_or_noise,
    is_partial_stop,
    is_stop,
    strip_wake_word,
)
from ..config import Config
from ..providers.base import Message
from ..types import Frame, ToolSpec
from .base import LiveEvent, resample_pcm16
from .local_models import ASR_PACKS, ensure_downloaded, is_installed, resolve_asr_key

SAMPLE_RATE = 16_000
VAD_WINDOW = 512  # 32 ms at 16 kHz (Silero VAD)
MIN_SPEECH_S = 0.35
MIN_RMS_DBFS = -42.0  # drops faint distant TV / room murmur before ASR
PARTIAL_INTERVAL_S = 0.35  # mid-task streaming emergency-stop peek cadence
CONNECTOR_WAIT_S = 0.60
FOLLOWUP_WINDOW_S = 12.0
ACTIVE_THRESHOLD = 0.60
ROUTER_TIMEOUT_S = 6.5
SPEECH_HOLD_S = ROUTER_TIMEOUT_S + 2.0
MAX_QUEUE_CHUNKS = 64  # ~2.5 s of 40 ms chunks; drop oldest when overloaded

_ROUTER_SYSTEM = (
    "你是桌面操控助手的语音门控路由器。判断用户刚说的话是否在对助手说话，以及应执行的操作。\n"
    "只输出一行 JSON，不要任何解释：\n"
    '{"for_me":0.0到1.0,"op":"new|amend|cancel|stop|ignore","task":"改写后的完整任务"}\n'
    "规则：\n"
    "- 自言自语、刷视频感叹、跟别人聊天、打电话、背景电视声 -> for_me<=0.2, op=ignore, task=''。\n"
    "- 正在执行或刚结束任务时，说「不对、换一个、点上面那个、改成深色」等纠偏 -> for_me>=0.85, op=amend，"
    "并在 task 中把上一个任务和当前新要求合并成一句完整自包含指令。\n"
    "- 说「停、别动、算了、取消」-> op=stop 或 cancel。\n"
    "- 明确的电脑操作或提问 -> op=new，task 保留原意（纠偏时合并上下文）。"
)


@dataclass
class RouteDecision:
    for_me: float
    op: str  # new | amend | insert | cancel | stop | ignore
    task: str = ""


class VADEngine(Protocol):
    def accept(self, samples: Any) -> None: ...
    def is_speech(self) -> bool: ...
    def pop_segment(self) -> Any | None: ...
    def reset(self) -> None: ...


class ASREngine(Protocol):
    def decode(self, samples: Any) -> str: ...


class _SherpaVAD:
    def __init__(self, model_path: Path) -> None:
        import sherpa_onnx

        cfg = sherpa_onnx.VadModelConfig()
        cfg.silero_vad.model = str(model_path)
        cfg.silero_vad.threshold = 0.50
        cfg.silero_vad.min_silence_duration = 0.60
        cfg.silero_vad.min_speech_duration = 0.20
        cfg.silero_vad.max_speech_duration = 20.0
        cfg.sample_rate = SAMPLE_RATE
        cfg.num_threads = 1
        cfg.provider = "cpu"
        self._vad = sherpa_onnx.VoiceActivityDetector(cfg, buffer_size_in_seconds=30)

    def accept(self, samples: Any) -> None:
        self._vad.accept_waveform(samples)

    def is_speech(self) -> bool:
        return bool(self._vad.is_speech_detected())

    def pop_segment(self) -> Any | None:
        if self._vad.empty():
            return None
        seg = list(self._vad.front.samples)
        self._vad.pop()
        return seg

    def reset(self) -> None:
        self._vad.reset()


class _SherpaASR:
    def __init__(self, asr_key: str, model_dir: Path, threads: int = 2) -> None:
        import sherpa_onnx

        if asr_key == "qwen3-asr":
            self._rec = sherpa_onnx.OfflineRecognizer.from_qwen3_asr(
                conv_frontend=str(model_dir / "conv_frontend.onnx"),
                encoder=str(model_dir / "encoder.int8.onnx"),
                decoder=str(model_dir / "decoder.int8.onnx"),
                tokenizer=str(model_dir / "tokenizer"),
                num_threads=threads,
                provider="cpu",
            )
        else:
            self._rec = sherpa_onnx.OfflineRecognizer.from_sense_voice(
                model=str(model_dir / "model.int8.onnx"),
                tokens=str(model_dir / "tokens.txt"),
                num_threads=threads,
                use_itn=True,
                language="auto",
                provider="cpu",
            )

    def decode(self, samples: Any) -> str:
        stream = self._rec.create_stream()
        stream.accept_waveform(SAMPLE_RATE, samples)
        self._rec.decode_stream(stream)
        return str(stream.result.text or "").strip()


def _samples_rms_dbfs(samples: Sequence[float]) -> float:
    n = len(samples)
    if n == 0:
        return -120.0
    step = max(1, n // 4000)
    acc = 0.0
    cnt = 0
    for i in range(0, n, step):
        v = float(samples[i])
        acc += v * v
        cnt += 1
    if cnt == 0 or acc <= 0.0:
        return -120.0
    return 20.0 * math.log10(math.sqrt(acc / cnt))


def _pcm16_to_floats(pcm: bytes) -> list[float]:
    import array

    a = array.array("h")
    a.frombytes(pcm[: len(pcm) // 2 * 2])
    if sys.byteorder == "big":
        a.byteswap()
    inv = 1.0 / 32768.0
    return [v * inv for v in a]


def _parse_route_json(raw: str, fallback_text: str) -> RouteDecision | None:
    text = (raw or "").strip()
    if text.startswith("```") and text.endswith("```"):
        text = text[3:-3].removeprefix("json").strip()
    lo, hi = text.find("{"), text.rfind("}")
    if lo < 0 or hi <= lo:
        return None
    try:
        obj = json.loads(text[lo : hi + 1])
    except ValueError:
        return None
    if not isinstance(obj, dict):
        return None
    raw_p = obj.get("for_me", 0.0)
    if isinstance(raw_p, bool):
        prob = 1.0 if raw_p else 0.0
    elif isinstance(raw_p, (int, float)) and math.isfinite(raw_p):
        prob = max(0.0, min(1.0, float(raw_p)))
    else:
        return None
    op = str(obj.get("op") or "ignore").strip().lower()
    if op not in ("new", "amend", "insert", "cancel", "stop", "ignore"):
        op = "ignore"
    task = str(obj.get("task") or "").strip() or (fallback_text if op in ("new", "amend", "insert") else "")
    return RouteDecision(for_me=prob, op=op, task=task)


RouterFn = Callable[[str, dict[str, Any]], Awaitable[RouteDecision | None]]


class LocalListenBackend:
    """Offline Silero VAD + SenseVoice/Qwen3-ASR backend implementing `LiveBackend`."""

    is_orchestrated_voice = True
    is_local_only_voice = True
    supports_vision = False
    max_fps = 0.0
    audio_rate = SAMPLE_RATE
    prefers_crops = False

    def __init__(
        self,
        model: str,
        config: Config,
        *,
        vad_factory: Callable[[Path], VADEngine] | None = None,
        asr_factory: Callable[[str, Path], ASREngine] | None = None,
        router_fn: RouterFn | None = None,
        models_dir: Path | None = None,
        skip_download: bool = False,
        min_rms_dbfs: float = MIN_RMS_DBFS,
        min_speech_s: float = MIN_SPEECH_S,
        partial_interval_s: float = PARTIAL_INTERVAL_S,
        connector_wait_s: float = CONNECTOR_WAIT_S,
        followup_window_s: float = FOLLOWUP_WINDOW_S,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.asr_key = resolve_asr_key(model)
        self.model = self.asr_key
        self.name = f"local-listen:{self.asr_key}"
        self.cfg = config
        self._vad_factory = vad_factory
        self._asr_factory = asr_factory
        self._router_fn = router_fn
        self._models_dir = models_dir
        self._skip_download = skip_download
        self._min_rms_dbfs = min_rms_dbfs
        self._min_speech_s = min_speech_s
        self._partial_interval_s = partial_interval_s
        self._connector_wait_s = connector_wait_s
        self._followup_window_s = followup_window_s
        self._clock = clock

        self._session: Any = None
        self._loop: asyncio.AbstractEventLoop | None = None
        self._events_q: asyncio.Queue[LiveEvent | None] = asyncio.Queue()
        self._audio_q: queue.Queue[tuple[int, list[float]] | None] = queue.Queue(maxsize=MAX_QUEUE_CHUNKS)
        self._stop_ev = threading.Event()
        self._worker: threading.Thread | None = None
        self._vad: VADEngine | None = None
        self._asr: ASREngine | None = None
        self._provider: Any = None
        self._last_interaction_t: float = -1e9
        self._last_task_title: str = ""
        self._last_task_t: float = -1e9
        self._partial_stop_sent: bool = False
        self._bg_tasks: set[asyncio.Task[Any]] = set()
        self._speaking_generation: int | None = None
        self._routing: Counter[int] = Counter()
        self._handoff_generation: int | None = None
        self.dropped_chunks: int = 0

    def bind_session(self, session: Any) -> None:
        self._session = session

    def touch_interaction(self) -> None:
        """Open/extend the short follow-up window (e.g. when the user taps the top cloud)."""
        self._last_interaction_t = self._clock()

    def _emit_aura_progress(self, detail: str, phase: str = "thinking") -> None:
        s, loop = self._session, self._loop
        if s is None or loop is None or loop.is_closed() or self._stop_ev.is_set():
            return
        with suppress(RuntimeError):
            asyncio.run_coroutine_threadsafe(s.emit_aura(phase, intensity=0.55, detail=detail), loop)

    def _prepare_models(self) -> tuple[Path, Path]:
        # Imports, disk probes and downloads all run off the socket loop.
        if self._vad_factory is None or self._asr_factory is None:
            try:
                import sherpa_onnx  # noqa: F401
            except ImportError as exc:
                raise RuntimeError(
                    "当前大脑未安装本地语音运行库（sherpa-onnx），请使用完整版安装包或重新安装依赖"
                ) from exc

            if not self._skip_download and not is_installed(self.asr_key, self._models_dir):
                pack = ASR_PACKS[self.asr_key]
                mb = max(1, pack.total_bytes // (1024 * 1024))
                self._emit_aura_progress(f"首次下载语音模型（约 {mb} MB）…")

                def on_prog(done: int, total: int, _key: str) -> None:
                    pct = int(done * 100 / max(1, total))
                    self._emit_aura_progress(f"正在下载语音模型 {pct}%…")

                return ensure_downloaded(
                    self.asr_key,
                    root=self._models_dir,
                    progress_cb=on_prog,
                    cancel=self._stop_ev,
                )
            return ensure_downloaded(self.asr_key, root=self._models_dir, cancel=self._stop_ev)
        return Path("vad.onnx"), Path("asr")

    async def connect(self, system: str, tools: Sequence[ToolSpec]) -> None:
        self._loop = asyncio.get_running_loop()
        vad_path, asr_dir = await asyncio.to_thread(self._prepare_models)
        if self._stop_ev.is_set():
            raise asyncio.CancelledError

        self._emit_aura_progress("正在加载语音模型…")
        threads = 2 if self.asr_key == "sensevoice" else 4
        vad_factory = self._vad_factory or (lambda p: _SherpaVAD(p))
        asr_factory = self._asr_factory or (lambda k, d: _SherpaASR(k, d, threads=threads))
        self._vad, self._asr = await asyncio.to_thread(
            lambda: (vad_factory(vad_path), asr_factory(self.asr_key, asr_dir))
        )

        if self._stop_ev.is_set():
            raise asyncio.CancelledError
        self._worker = threading.Thread(target=self._worker_loop, name="local-listen-asr", daemon=True)
        self._worker.start()

    async def send_audio(self, pcm: bytes, rate: int) -> None:
        if self._stop_ev.is_set() or not pcm:
            return
        if rate != SAMPLE_RATE:
            pcm = resample_pcm16(pcm, rate, SAMPLE_RATE)
        floats = _pcm16_to_floats(pcm)
        if not floats:
            return
        try:
            self._audio_q.put_nowait((self._generation, floats))
        except queue.Full:
            with suppress(queue.Empty):
                self._audio_q.get_nowait()
                self.dropped_chunks += 1
            with suppress(queue.Full):
                self._audio_q.put_nowait((self._generation, floats))

    async def send_frame(self, frame: Frame, note: str = "") -> bool:
        return False

    async def send_text(self, text: str) -> None:
        clean = clean_transcript(text)
        if clean:
            self.touch_interaction()
            await self._handle_final_utterance(clean, woke_override=True)

    async def send_tool_result(self, call_id: str, name: str, result: dict) -> None:
        return None

    def events(self) -> AsyncIterator[LiveEvent]:
        return self._iter_events()

    async def _iter_events(self) -> AsyncIterator[LiveEvent]:
        while True:
            ev = await self._events_q.get()
            if ev is None:
                return
            yield ev

    async def close(self) -> None:
        if self._stop_ev.is_set():
            return
        self._stop_ev.set()
        with suppress(queue.Full):
            self._audio_q.put_nowait(None)
        if self._worker is not None and self._worker.is_alive():
            await asyncio.to_thread(self._worker.join, 2.0)
        for t in list(self._bg_tasks):
            t.cancel()
        if self._bg_tasks:
            await asyncio.gather(*self._bg_tasks, return_exceptions=True)
            self._bg_tasks.clear()
        self._release_hold()
        with suppress(asyncio.QueueFull):
            self._events_q.put_nowait(None)
        self._vad = None
        self._asr = None
        self._provider = None

    # ---------------------------------------------------------------- helpers
    def _is_busy(self) -> bool:
        s = self._session
        if s is None:
            return False
        if getattr(s, "turn_busy", None) and s.turn_busy():
            return True
        lq = getattr(s, "live_queue", None)
        return lq is not None and lq.active() is not None

    def _release_hold(self) -> None:
        s = self._session
        if s is not None and hasattr(s, "set_speech_hold"):
            s.set_speech_hold(False)

    @property
    def _generation(self) -> int:
        return getattr(self._session, "voice_generation", 0)

    def _refresh_hold(self, generation: int) -> None:
        if generation != self._generation or self._stop_ev.is_set():
            return
        if self._is_busy() and hasattr(self._session, "set_speech_hold"):
            self._session.set_speech_hold(True, timeout_s=SPEECH_HOLD_S)

    def _release_if_quiet(self, generation: int) -> None:
        if (
            generation == self._generation
            and generation != self._speaking_generation
            and generation != self._handoff_generation
            and not self._routing[generation]
        ):
            self._release_hold()

    def _post(self, event: LiveEvent) -> None:
        # The agent can be awaiting a socket write when a stop invalidates
        # already-routed events. Carry the generation across that queue too.
        event.meta["voice_generation"] = self._generation
        self._events_q.put_nowait(event)

    def _schedule(self, coro: Awaitable[Any]) -> None:
        loop = self._loop
        if loop is None or loop.is_closed():
            return

        def _spawn() -> None:
            t = loop.create_task(coro)  # type: ignore[arg-type]
            self._bg_tasks.add(t)
            t.add_done_callback(self._bg_tasks.discard)

        with suppress(RuntimeError):
            loop.call_soon_threadsafe(_spawn)

    # ------------------------------------------------------------ worker thread
    def _worker_loop(self) -> None:
        vad, asr = self._vad, self._asr
        if vad is None or asr is None:
            return
        generation = self._generation
        last_hold_t = 0.0
        ring: list[float] = []
        speech_buf: list[float] = []
        was_speaking = False
        last_partial_t = 0.0
        pending_text = ""
        pending_deadline = 0.0

        def flush_pending() -> None:
            nonlocal pending_text, pending_deadline
            if pending_text:
                txt = pending_text
                pending_text = ""
                pending_deadline = 0.0
                self._schedule(self._handle_final_utterance(txt, generation=generation))

        while not self._stop_ev.is_set():
            timeout = 0.1
            if pending_text:
                timeout = max(0.02, min(0.1, pending_deadline - self._clock()))
            try:
                chunk = self._audio_q.get(timeout=timeout)
            except queue.Empty:
                if pending_text and self._clock() >= pending_deadline and not was_speaking:
                    flush_pending()
                continue
            if chunk is None:
                break

            incoming, samples = chunk
            if incoming != self._generation:
                continue
            if incoming != generation:
                generation = incoming
                vad.reset()
                ring.clear()
                speech_buf.clear()
                pending_text = ""
                was_speaking = self._partial_stop_sent = False
            ring.extend(samples)
            while len(ring) >= VAD_WINDOW and not self._stop_ev.is_set():
                frame = ring[:VAD_WINDOW]
                del ring[:VAD_WINDOW]
                vad.accept(frame)
                speaking = vad.is_speech()

                if speaking and not was_speaking:
                    was_speaking = True
                    self._partial_stop_sent = False
                    speech_buf = list(frame)
                    last_hold_t = last_partial_t = self._clock()
                    self._schedule(self._on_speech_start(generation))
                elif speaking:
                    speech_buf.extend(frame)
                    if len(speech_buf) > SAMPLE_RATE * 4:
                        del speech_buf[: len(speech_buf) - SAMPLE_RATE * 4]
                    now = self._clock()
                    if now - last_hold_t >= SPEECH_HOLD_S / 2 and self._loop is not None:
                        last_hold_t = now
                        self._loop.call_soon_threadsafe(self._refresh_hold, generation)
                    if (
                        not self._partial_stop_sent
                        and self._is_busy()
                        and now - last_partial_t >= self._partial_interval_s
                        and len(speech_buf) >= int(SAMPLE_RATE * 0.25)
                    ):
                        last_partial_t = now
                        try:
                            partial_txt = clean_transcript(asr.decode(speech_buf))
                        except Exception:
                            partial_txt = ""
                        _, partial_body = strip_wake_word(partial_txt)
                        if partial_body and is_partial_stop(partial_body):
                            self._partial_stop_sent = True
                            self._schedule(self._on_stop(partial_body, generation, final=False))
                elif was_speaking:
                    was_speaking = False

                while not self._stop_ev.is_set():
                    seg = vad.pop_segment()
                    if seg is None:
                        break
                    was_speaking = False
                    speech_buf = []
                    if self._partial_stop_sent:
                        self._partial_stop_sent = False
                        self._schedule(self._on_quiet_release(generation))
                        continue
                    dur = len(seg) / SAMPLE_RATE
                    if dur < self._min_speech_s or _samples_rms_dbfs(seg) < self._min_rms_dbfs:
                        self._schedule(self._on_quiet_release(generation))
                        continue
                    try:
                        raw = asr.decode(seg)
                    except Exception:
                        self._schedule(self._on_quiet_release(generation))
                        continue
                    text = clean_transcript(raw)
                    if not text:
                        self._schedule(self._on_quiet_release(generation))
                        continue
                    if pending_text:
                        if not is_stop(strip_wake_word(text)[1]):
                            text = f"{pending_text} {text}".strip()
                        pending_text = ""
                        pending_deadline = 0.0
                    if ends_with_connector(text) and not self._is_busy() and dur < 12.0 and self._connector_wait_s > 0:
                        pending_text = text
                        pending_deadline = self._clock() + self._connector_wait_s
                    else:
                        self._schedule(self._handle_final_utterance(text, generation=generation))

        if pending_text and not self._stop_ev.is_set():
            flush_pending()

    # ------------------------------------------------------------ asyncio logic
    async def _on_speech_start(self, generation: int | None = None) -> None:
        generation = self._generation if generation is None else generation
        if generation != self._generation or self._stop_ev.is_set():
            return
        self._speaking_generation = generation
        self._refresh_hold(generation)
        self._post(LiveEvent("activity", text="user", active=True))

    async def _on_quiet_release(self, generation: int) -> None:
        if generation != self._generation:
            return
        self._speaking_generation = None
        self._release_if_quiet(generation)
        self._post(LiveEvent("activity", text="user", active=False, meta={"quiet": True}))

    async def _on_stop(self, text: str, generation: int, *, final: bool) -> None:
        if generation != self._generation or self._stop_ev.is_set():
            return
        self.touch_interaction()
        if getattr(self._session, "live", None) is not None:
            self._handoff_generation = generation
        self._post(LiveEvent("transcript_in", text=text, final=final, meta={"replace": True, "routed_locally": True}))
        await self._on_quiet_release(generation)

    def _context_snapshot(self) -> dict[str, Any]:
        s = self._session
        now = self._clock()
        front = "桌面"
        active_title = ""
        if s is not None:
            st = getattr(s, "state", {}) or {}
            front = str(st.get("frontmost_app") or getattr(s, "target_app", None) or "桌面")
            lq = getattr(s, "live_queue", None)
            active = lq.active() if lq is not None else None
            if active is not None:
                active_title = str(active.title or "")[:120]
                self._last_task_title = active_title
                self._last_task_t = now
            elif getattr(s, "current", None) is not None:
                task = s.tasks.get(s.current)
                if task is not None:
                    active_title = task.title[:120]
                    self._last_task_title = active_title
                    self._last_task_t = now
        recent_title = active_title or (self._last_task_title if now - self._last_task_t <= 60.0 else "")
        busy = self._is_busy()
        last_activity = max(self._last_interaction_t, self._last_task_t)
        in_followup = busy or (now - last_activity <= self._followup_window_s)
        return {
            "frontmost_app": front,
            "busy": busy,
            "in_followup": in_followup,
            "active_task": active_title,
            "recent_task": recent_title,
        }

    async def _default_route(self, text: str, ctx: dict[str, Any]) -> RouteDecision | None:
        spec = (self.cfg.provider or "").strip()
        if not spec or spec.startswith("fake:"):
            return None
        try:
            if self._provider is None:
                from ..providers import get_provider

                self._provider = get_provider(spec, self.cfg)
            user_msg = (
                f"前台应用：{ctx['frontmost_app']}｜"
                f"状态：{'执行中' if ctx['busy'] else ('刚对话完' if ctx['in_followup'] else '空闲')}｜"
                f"当前或最近任务：{ctx['recent_task'] or '无'}｜"
                f"用户说：{text}"
            )
            messages = [Message("system", _ROUTER_SYSTEM), Message("user", user_msg)]

            async def _collect() -> str:
                parts = [chunk async for chunk in self._provider.stream(messages, images=(), max_tokens=96)]
                return "".join(parts)

            raw = await asyncio.wait_for(_collect(), timeout=ROUTER_TIMEOUT_S)
            return _parse_route_json(raw, text)
        except Exception:
            return None

    async def _handle_final_utterance(
        self, text: str, *, woke_override: bool = False, generation: int | None = None
    ) -> None:
        generation = self._generation if generation is None else generation
        if generation != self._generation or self._stop_ev.is_set() or getattr(self._session, "stopping", False):
            return
        self._speaking_generation = None
        self._routing[generation] += 1
        try:
            ctx = self._context_snapshot()
            busy = ctx["busy"]
            woke, body = strip_wake_word(text)
            woke = woke or woke_override
            if is_stop(text) or (woke and is_stop(body)):
                if busy:
                    await self._on_stop(body or text, generation, final=True)
                else:
                    # Even an idle stop must fence a previous, undecided utterance.
                    if hasattr(self._session, "invalidate_voice"):
                        self._session.invalidate_voice()
                    await self._on_quiet_release(self._generation)
                return
            if woke:
                self.touch_interaction()
                if not body:
                    self._post(LiveEvent("activity", text="user", active=False, meta={"quiet": True, "detail": "在听"}))
                    return
                text = body
            if is_filler_or_noise(text):
                await self._on_quiet_release(generation)
                return

            # Quiet-room direct passthrough (Skydive style): when idle, any non-filler
            # utterance goes straight to instant or the visual planner with zero extra
            # router round-trip. Only mid-task barge-in calls the router to distinguish
            # amend / cancel / stop / ignore.
            if not busy:
                self.touch_interaction()
                await self._dispatch_intent(text, op="new", task=text, allow_instant=True)
                return

            router = self._router_fn or self._default_route
            self._refresh_hold(generation)
            decision = await router(text, ctx)
            if generation != self._generation or self._stop_ev.is_set():
                return
            if decision is None:
                # While busy, amend directly if explicitly addressed; otherwise show a brief hint.
                if woke:
                    await self._dispatch_intent(text, op="amend", task=text, allow_instant=False)
                else:
                    self._post(
                        LiveEvent(
                            "activity", text="user", active=False, meta={"quiet": True, "detail": "没听清，再说一次"}
                        )
                    )
                return

            threshold = 0.0 if woke else ACTIVE_THRESHOLD
            if decision.op == "ignore" or decision.for_me < threshold:
                self._post(LiveEvent("activity", text="user", active=False, meta={"quiet": True}))
                return

            self.touch_interaction()
            if decision.op in ("stop", "cancel"):
                if getattr(self._session, "live", None) is not None:
                    self._handoff_generation = generation
                self._post(
                    LiveEvent("transcript_in", text=text, final=True, meta={"replace": True, "routed_locally": True})
                )
                self._post(
                    LiveEvent(
                        "tool_call",
                        call_id=f"loc_{uuid.uuid4().hex[:10]}",
                        name="operate",
                        args={"op": decision.op},
                    )
                )
                return

            rewritten = decision.task or text
            allow_instant = decision.op == "new" and not busy
            await self._dispatch_intent(text, op=decision.op, task=rewritten, allow_instant=allow_instant)
        finally:
            self._routing[generation] -= 1
            if not self._routing[generation]:
                del self._routing[generation]
            self._release_if_quiet(generation)

    async def _dispatch_intent(self, spoken: str, *, op: str, task: str, allow_instant: bool) -> None:
        if allow_instant:
            from .. import instant as _instant

            s = self._session
            app_name = None
            if s is not None:
                st = getattr(s, "state", {}) or {}
                app_name = st.get("frontmost_app") or getattr(s, "target_app", None)
            if _instant.match(spoken, app=app_name if isinstance(app_name, str) else None) is not None:
                self._post(
                    LiveEvent("transcript_in", text=spoken, final=True, meta={"replace": True, "routed_locally": False})
                )
                return

        # Keep the old job paused across the transcript/tool queue until
        # the agent actually cancels it. A timeout still bounds the handoff.
        if op == "amend" and getattr(self._session, "live", None) is not None:
            self._handoff_generation = self._generation
        self._last_task_title = task[:120]
        self._last_task_t = self._clock()
        self._post(LiveEvent("transcript_in", text=spoken, final=True, meta={"replace": True, "routed_locally": True}))
        self._post(
            LiveEvent(
                "tool_call",
                call_id=f"loc_{uuid.uuid4().hex[:10]}",
                name="operate",
                args={"op": op, "intent": task},
            )
        )


def create(model: str, config: Config, **kw: Any) -> LocalListenBackend:
    return LocalListenBackend(model, config, **{k: v for k, v in kw.items() if k in ("models_dir",)})
