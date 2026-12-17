"""Continuous listening via DeepSeek ASR. Only energy-gated speech leaves the
brain. Routing, stop detection and deterministic tools share LiveAgent's queue.
"""

from __future__ import annotations

import asyncio
import json
import math
import re
import time
import uuid
from collections import Counter
from dataclasses import dataclass
from typing import Any, AsyncIterator, Awaitable, Callable, Coroutine, Sequence

from ..audio.stt import DeepSeekTranscription
from ..audio.utterance import (
    clean_transcript,
    ends_with_connector,
    is_filler_or_noise,
    is_idle_chatter,
    is_partial_stop,
    is_stop,
    strip_wake_word,
)
from ..audio.vad import rms_dbfs
from ..config import Config
from ..providers.base import Message
from ..redact import redact
from ..types import Frame, ToolSpec
from .base import LiveEvent, resample_pcm16

SAMPLE_RATE = 16_000
VAD_WINDOW = 512  # 32 ms of PCM16
MIN_SPEECH_S = 0.35
MIN_STOP_S = 0.14
PARTIAL_INTERVAL_S = 0.70
PARTIAL_LIMIT_S = 2.0
CONNECTOR_WAIT_S = 0.60
FOLLOWUP_WINDOW_S = 12.0
ACTIVE_THRESHOLD = 0.60
ROUTER_TIMEOUT_S = 6.5
SPEECH_HOLD_S = ROUTER_TIMEOUT_S + 2.0
TranscribeFn = Callable[[bytes, int], Awaitable[str]]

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


class EnergyVAD:
    """Fixed-threshold gate. Durations count audio samples, independent of packet timing."""

    def __init__(
        self,
        rms_threshold: float = 0.015,
        onset_ms: int = 100,
        hangover_ms: int = 550,
        preroll_ms: int = 300,
        max_utterance_s: float = 110.0,
    ) -> None:
        if not 0 < rms_threshold <= 1:
            raise ValueError("invalid RMS threshold")
        self.threshold_db = 20 * math.log10(rms_threshold)
        self.onset = onset_ms * SAMPLE_RATE // 1000
        self.hangover = hangover_ms * SAMPLE_RATE // 1000
        self.preroll = preroll_ms * SAMPLE_RATE // 1000
        self.limit = int(max_utterance_s * SAMPLE_RATE)
        self.reset()

    def reset(self) -> None:
        self.pcm = bytearray()
        self.active = False
        self.elapsed = self.silence = 0

    def feed(self, frame: bytes) -> bool:
        """Append one frame and report a boundary. Caller takes pcm before reset."""
        voiced = rms_dbfs(frame) >= self.threshold_db
        self.pcm.extend(frame)
        if not self.active and not voiced:
            self.elapsed = 0
            del self.pcm[: max(0, len(self.pcm) - 2 * self.preroll)]
            return False
        self.elapsed += VAD_WINDOW
        self.active = self.elapsed >= self.onset
        self.silence = 0 if voiced else self.silence + VAD_WINDOW
        return self.active and (self.silence >= self.hangover or len(self.pcm) // 2 + VAD_WINDOW > self.limit)

    @property
    def duration(self) -> float:
        # Neither pre-roll nor hangover may promote a short noise to a command.
        # Exclude digital silence in boundary frames too (e.g. 139 vs 140 ms).
        start = len(self.pcm) - 2 * self.elapsed
        end = len(self.pcm) - 2 * self.silence
        while start < end and not (self.pcm[start] or self.pcm[start + 1]):
            start += 2
        while start < end and not (self.pcm[end - 1] or self.pcm[end - 2]):
            end -= 2
        return (end - start) / (2 * SAMPLE_RATE)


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


# Match whole requests. In particular, a question or a negation must never
# become a clear command, and an operation after a question must not be lost.
_LOCAL_OPS = (
    (r"(?:查看|看看|看一下|显示)?任务(?:列表|队列)|(?:现在|当前)?还有(?:几个|多少|哪些)任务", "tasks", "list"),
    (r"清空任务(?:列表|队列)", "tasks", "clear"),
    (r"(?:查看|看看|看一下|显示)中转站|中转站(?:里)?有(?:什么|哪些文件|多少项)", "hub", "list"),
    (r"清空中转站", "hub", "clear"),
    (r"(?:收起|关掉|清除)便签", "sticky", "clear"),
)
_SCREEN_QUESTION = re.compile(
    r"(?:看看|看一下|看下|读一下)?(?:当前|现在的?)?屏幕(?:上|里)?"
    r"(?:写(?:了|的)?(?:是)?什么|有(?:什么|哪些)(?:报错|错误|提示|内容|文字)?|有没有(?:报错|错误)|是什么|"
    r"显示(?:了|的)?(?:是)?什么|报错(?:是什么|是什么意思)|的报错是什么意思)"
)


def _local_tool(text: str) -> tuple[str, dict[str, str]] | None:
    request = re.sub(r"^请?(?:帮我)?\s*", "", text.strip())
    command = request.rstrip("。！!，,").strip()
    question = command.rstrip("?？").strip()
    for pattern, name, op in _LOCAL_OPS:
        if re.fullmatch(pattern, question if op == "list" else command):
            return name, {"op": op}
    note = re.fullmatch(r"(?:贴|记)(?:一?个|一?张)便签[\s,，:：]*(.+)", command)
    if note and (body := note[1].strip(" ,，:：")):
        return "sticky", {"op": "show", "text": body}
    if _SCREEN_QUESTION.fullmatch(question):
        return "look", {"question": text}
    if re.match(r"^(?:教我怎么.+|指给我看|在哪里点)", question) and not re.search(
        r"(?:帮我|替我|给我|然后|顺便|接着)(?:直接)?(?:点|打开|输入|按|关|删|发|操作)|(?:然后|顺便|接着|再)帮我",
        question,
    ):
        return "guide", {"instruction": text}
    return None


class DeepSeekListenBackend:
    """Speech-only live backend. The planner remains independent of the ASR key."""

    name = "deepseek-listen:asr"
    is_orchestrated_voice = True
    routes_locally = True
    supports_vision = False
    max_fps = 0.0
    audio_rate = SAMPLE_RATE
    prefers_crops = False

    def __init__(
        self,
        model: str,
        config: Config,
        *,
        transcribe_fn: TranscribeFn | None = None,
        router_fn: RouterFn | None = None,
        rms_threshold: float = 0.015,
        onset_ms: int = 100,
        hangover_ms: int = 550,
        preroll_ms: int = 300,
        max_utterance_s: float = 110.0,
        min_speech_s: float = MIN_SPEECH_S,
        partial_interval_s: float = PARTIAL_INTERVAL_S,
        connector_wait_s: float = CONNECTOR_WAIT_S,
        followup_window_s: float = FOLLOWUP_WINDOW_S,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.model = model or "asr"
        self.cfg = config
        self._transcribe = transcribe_fn
        self._router_fn = router_fn
        self._vad = EnergyVAD(rms_threshold, onset_ms, hangover_ms, preroll_ms, max_utterance_s)
        self._min_speech_s = min_speech_s
        self._partial_interval_s = partial_interval_s
        self._connector_wait_s = connector_wait_s
        self._followup_window_s = followup_window_s
        self._clock = clock

        self._session: Any = None
        self._events_q: asyncio.Queue[LiveEvent | None] = asyncio.Queue()
        self._closed = False
        self._ring = b""
        self._audio_generation = 0
        self._next_partial = 0.0
        self._last_hold = 0.0
        self._partial: asyncio.Task[None] | None = None
        self._asr_lock = asyncio.Lock()
        self._pending_text = ""
        self._connector: asyncio.Task[None] | None = None
        self._provider: Any = None
        self._last_interaction_t: float = -1e9
        self._last_task_title: str = ""
        self._last_task_t: float = -1e9
        self._partial_stop_sent: bool = False
        self._bg_tasks: set[asyncio.Task[Any]] = set()
        self._speaking_generation: int | None = None
        self._routing: Counter[int] = Counter()
        self._handoff_generation: int | None = None
        self._transcribing: Counter[int] = Counter()

    def bind_session(self, session: Any) -> None:
        self._session = session

    def touch_interaction(self) -> None:
        """Open/extend the short follow-up window (e.g. when the user taps the top cloud)."""
        self._last_interaction_t = self._clock()

    async def connect(self, system: str, tools: Sequence[ToolSpec]) -> None:
        if self._transcribe is None:
            key = (self.cfg.api_key("deepseek") or "").strip()
            if not key:
                raise RuntimeError("请先在「连接设置」填入 DeepSeek API Key（用于云端语音识别）")
            self._transcribe = DeepSeekTranscription(key, self.cfg.base_url("deepseek")).transcribe

    def _spawn(self, coro: Coroutine[Any, Any, None]) -> asyncio.Task[None]:
        task = asyncio.create_task(coro)
        self._bg_tasks.add(task)
        task.add_done_callback(self._bg_tasks.discard)
        return task

    async def send_audio(self, pcm: bytes, rate: int) -> None:
        if self._closed or not pcm or self._transcribe is None:
            return
        generation = self._generation
        if generation != self._audio_generation:
            self._audio_generation = generation
            self._ring = b""
            self._pending_text = ""
            self._speaking_generation = None
            for task in self._bg_tasks:
                task.cancel()
            # After a partial stop, discard the rest of that same utterance.
            if not self._partial_stop_sent:
                self._vad.reset()
        data = self._ring + resample_pcm16(pcm, rate, SAMPLE_RATE)
        size = 2 * VAD_WINDOW
        end = len(data) // size * size
        self._ring = data[end:]
        for i in range(0, end, size):
            if self._closed or generation != self._generation:
                return
            vad = self._vad
            active = vad.active
            finished = vad.feed(data[i : i + size])
            if not vad.active:
                continue
            if not active:
                self._next_partial = self._partial_interval_s
                self._last_hold = self._clock()
                await self._on_speech_start(generation)
            if finished:
                await self._finish_speech(generation)
                vad.reset()
                self._partial_stop_sent = False
                continue
            if self._partial_stop_sent:
                continue
            if self._clock() - self._last_hold >= SPEECH_HOLD_S / 2:
                self._last_hold = self._clock()
                self._refresh_hold(generation)
            elapsed = vad.elapsed / SAMPLE_RATE
            if not vad.silence and self._next_partial <= elapsed <= PARTIAL_LIMIT_S:
                self._next_partial += self._partial_interval_s
                # Never queue snapshots or slide the prefix past a negation.
                if self._is_busy() and not self._asr_lock.locked() and (self._partial is None or self._partial.done()):
                    self._partial = self._spawn(self._peek(bytes(vad.pcm), generation))
                    await asyncio.sleep(0)

    async def _peek(self, pcm: bytes, generation: int) -> None:
        assert self._transcribe is not None
        try:
            async with self._asr_lock:
                text = clean_transcript(await self._transcribe(pcm, SAMPLE_RATE))
        except Exception:
            return  # A failed peek must not suppress the final transcript.
        _, body = strip_wake_word(text)
        if (
            generation == self._generation
            and self._partial is asyncio.current_task()
            and self._is_busy()
            and is_partial_stop(body)
        ):
            self._partial_stop_sent = True
            self._speaking_generation = None
            await self._on_stop(body, generation, final=False)

    async def _finish_speech(self, generation: int) -> None:
        self._speaking_generation = None
        if self._partial is not None:
            self._partial.cancel()
            self._partial = None
        if self._partial_stop_sent:
            return
        duration = self._vad.duration
        short = duration < self._min_speech_s
        if duration < MIN_STOP_S or (short and not self._is_busy()):
            await self._on_quiet_release(generation)
            return
        # A slow service cannot build an unbounded backlog of recorded commands.
        if self._transcribing[generation] >= 3:
            await self._on_quiet_release(generation, "语音识别繁忙，请再说一次")
            return
        self._refresh_hold(generation)
        self._transcribing[generation] += 1
        self._spawn(self._recognize(bytes(self._vad.pcm), duration, generation))

    async def _recognize(self, pcm: bytes, duration: float, generation: int) -> None:
        assert self._transcribe is not None
        try:
            async with self._asr_lock:
                if generation != self._generation or self._closed:
                    return
                try:
                    text = clean_transcript(await self._transcribe(pcm, SAMPLE_RATE))
                except Exception:
                    await self._on_quiet_release(generation, "语音识别失败，请检查 DeepSeek 密钥或网络")
                    return
            if generation != self._generation or self._closed:
                return
            stop = is_stop(text) or is_stop(strip_wake_word(text)[1])
            if not text or (duration < self._min_speech_s and not stop):
                await self._on_quiet_release(generation)
                return
            if self._pending_text:
                if not stop:
                    text = f"{self._pending_text} {text}"
                self._pending_text = ""
                if self._connector is not None:
                    self._connector.cancel()
            if ends_with_connector(text) and not self._is_busy() and duration < 12 and self._connector_wait_s > 0:
                self._pending_text = text
                self._connector = self._spawn(self._flush_connector(generation))
                return
            await self._handle_final_utterance(text, generation=generation)
        finally:
            self._transcribing[generation] -= 1
            if not self._transcribing[generation]:
                del self._transcribing[generation]
            self._release_if_quiet(generation)

    async def _flush_connector(self, generation: int) -> None:
        await asyncio.sleep(self._connector_wait_s)
        while generation == self._generation and (self._vad.active or self._transcribing[generation]):
            await asyncio.sleep(0.05)
        if self._pending_text and generation == self._generation:
            text, self._pending_text = self._pending_text, ""
            await self._handle_final_utterance(text, generation=generation)

    async def send_frame(self, frame: Frame, note: str = "") -> bool:
        return False

    async def send_text(self, text: str) -> None:
        clean = clean_transcript(text)
        if clean:
            self.touch_interaction()
            await self._handle_final_utterance(clean, woke_override=True)

    async def send_tool_result(self, call_id: str, name: str, result: dict) -> None:
        if result.get("ok") is False:
            text = redact(str(result.get("error") or "操作未完成"))
        elif name == "look":
            text = result.get("answer")
        elif name in ("tasks", "hub") and isinstance(result.get("items"), list):
            items = result["items"]
            label = "当前任务" if name == "tasks" else "中转站"
            titles = "、".join(str(item.get("title") or "")[:32] for item in items[:4])
            text = f"{label}共 {len(items)} 项" + (f"：{titles}" if titles else "")
        elif name == "tasks" and "cancelled" in result:
            text = f"已清空 {len(result['cancelled'])} 个排队任务"
        elif name in ("tasks", "hub", "sticky"):
            text = result.get("summary")
        else:
            return
        if text:
            self._post(LiveEvent("transcript_out", text=str(text)[:400], final=True))

    def events(self) -> AsyncIterator[LiveEvent]:
        return self._iter_events()

    async def _iter_events(self) -> AsyncIterator[LiveEvent]:
        while True:
            ev = await self._events_q.get()
            if ev is None:
                return
            yield ev

    async def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        for t in list(self._bg_tasks):
            t.cancel()
        if self._bg_tasks:
            await asyncio.gather(*self._bg_tasks, return_exceptions=True)
            self._bg_tasks.clear()
        self._release_hold()
        self._events_q.put_nowait(None)
        self._vad.reset()
        self._ring = b""
        self._transcribe = None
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
        if generation != self._generation or self._closed:
            return
        if self._is_busy() and hasattr(self._session, "set_speech_hold"):
            self._session.set_speech_hold(True, timeout_s=SPEECH_HOLD_S)

    def _release_if_quiet(self, generation: int) -> None:
        if (
            generation == self._generation
            and generation != self._speaking_generation
            and generation != self._handoff_generation
            and not self._routing[generation]
            and not self._transcribing[generation]
        ):
            self._release_hold()

    def _post(self, event: LiveEvent) -> None:
        # The agent can be awaiting a socket write when a stop invalidates
        # already-routed events. Carry the generation across that queue too.
        event.meta["voice_generation"] = self._generation
        self._events_q.put_nowait(event)

    async def _on_speech_start(self, generation: int | None = None) -> None:
        generation = self._generation if generation is None else generation
        if generation != self._generation or self._closed:
            return
        self._speaking_generation = generation
        self._refresh_hold(generation)
        self._post(LiveEvent("activity", text="user", active=True))

    async def _on_quiet_release(self, generation: int, detail: str = "") -> None:
        if generation != self._generation or self._closed or generation == self._speaking_generation:
            return
        self._release_if_quiet(generation)
        self._post(LiveEvent("activity", text="user", active=False, meta={"quiet": True, "detail": detail}))

    async def _on_stop(self, text: str, generation: int, *, final: bool) -> None:
        if generation != self._generation or self._closed:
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
        spec = self.cfg.voice_router.strip() or (self.cfg.provider or "").strip()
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
        if generation != self._generation or self._closed or getattr(self._session, "stopping", False):
            return
        if not self._vad.active:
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
            if is_filler_or_noise(text) or (not busy and not woke and is_idle_chatter(text)):
                await self._on_quiet_release(generation)
                return

            if tool := _local_tool(text):
                self.touch_interaction()
                self._post_tool(text, *tool)
                return

            # Only ambiguous mid-task barge-in needs a router round-trip.
            if not busy:
                self.touch_interaction()
                await self._dispatch_intent(text, op="new", task=text, allow_instant=True)
                return

            router = self._router_fn or self._default_route
            self._refresh_hold(generation)
            decision = await router(text, ctx)
            if generation != self._generation or self._closed:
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
                self._post_tool(text, "operate", {"op": decision.op})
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

            try:
                fast = _instant.match_session(spoken, self._session)
            except Exception:
                fast = None
            if fast is not None:
                self._post(
                    LiveEvent(
                        "transcript_in",
                        text=spoken,
                        final=True,
                        meta={"replace": True, "routed_locally": False, "fallback_intent": spoken},
                    )
                )
                return

        # Keep the old job paused across the transcript/tool queue until
        # the agent actually cancels it. A timeout still bounds the handoff.
        if op == "amend" and getattr(self._session, "live", None) is not None:
            self._handoff_generation = self._generation
        self._last_task_title = task[:120]
        self._last_task_t = self._clock()
        self._post_tool(spoken, "operate", {"op": op, "intent": task})

    def _post_tool(self, spoken: str, name: str, args: dict[str, str]) -> None:
        self._post(LiveEvent("transcript_in", text=spoken, final=True, meta={"replace": True, "routed_locally": True}))
        self._post(
            LiveEvent(
                "tool_call",
                call_id=f"loc_{uuid.uuid4().hex[:10]}",
                name=name,
                args=args,
            )
        )


def create(model: str, config: Config, **kw: Any) -> DeepSeekListenBackend:
    kw.pop("silence_ms", None)  # duplex endpoint setting, independent of the energy gate
    return DeepSeekListenBackend(model, config, **kw)
