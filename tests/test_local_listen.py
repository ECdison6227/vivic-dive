"""Deterministic offline tests for v0.7.0 local open-source continuous listening,
utterance wake/filler/connector helpers, SHA-256 model manifest, and speech-onset hold."""

from __future__ import annotations

import asyncio
import hashlib
import math
import struct
from pathlib import Path
from types import SimpleNamespace

import pytest

from freefall.audio.utterance import (
    ends_with_connector,
    is_filler_or_noise,
    is_partial_stop,
    is_stop,
    strip_wake_word,
)
from freefall.config import Config
from freefall.live import LIVE_VENDORS
from freefall.live.local_listen import (
    ROUTER_TIMEOUT_S,
    SAMPLE_RATE,
    VAD_WINDOW,
    LocalListenBackend,
    RouteDecision,
    _parse_route_json,
)
from freefall.live.local_models import (
    ASR_PACKS,
    VAD_PACK,
    default_asr_key,
    file_ready,
    resolve_asr_key,
)


def _tone_pcm16(seconds: float, amp: float = 0.25, rate: int = SAMPLE_RATE) -> bytes:
    n = int(seconds * rate)
    samples = [int(max(-1.0, min(1.0, amp * math.sin(2 * math.pi * 240 * i / rate))) * 32767) for i in range(n)]
    return struct.pack(f"<{n}h", *samples)


class FakeVAD:
    def __init__(self, speech_frames: int = 20, emit_after: int = 24) -> None:
        self.frames = 0
        self.speech_frames = speech_frames
        self.emit_after = emit_after
        self._buf: list[float] = []
        self._segs: list[list[float]] = []

    def accept(self, samples) -> None:
        self.frames += 1
        if 1 <= self.frames <= self.speech_frames:
            self._buf.extend(samples)
        if self.frames == self.emit_after and self._buf:
            self._segs.append(list(self._buf))
            self._buf.clear()

    def is_speech(self) -> bool:
        return 1 <= self.frames <= self.speech_frames

    def pop_segment(self):
        return self._segs.pop(0) if self._segs else None

    def reset(self) -> None:
        self.frames = 0
        self._buf.clear()
        self._segs.clear()


class FakeASR:
    def __init__(self, text: str) -> None:
        self.text = text
        self.calls = 0

    def decode(self, samples) -> str:
        self.calls += 1
        return self.text


class FakeSession:
    def __init__(self, *, busy: bool = False, app: str = "系统设置", active_title: str = "") -> None:
        self.busy = busy
        self.state = {"frontmost_app": app}
        self.target_app = None
        self.current = None
        self.holds: list[bool] = []
        self.hold_event = asyncio.Event()
        self.hold_event.set()
        self.auras: list[tuple[str, str]] = []
        self._active = SimpleNamespace(title=active_title) if active_title else None
        self.live_queue = SimpleNamespace(active=lambda: self._active)

    def turn_busy(self) -> bool:
        return self.busy

    def set_speech_hold(self, active: bool, *, timeout_s: float = 1.5) -> None:
        self.holds.append(active)
        if active:
            self.hold_event.clear()
        else:
            self.hold_event.set()

    async def emit_aura(self, phase: str, *, intensity: float = 0.5, detail: str = "") -> None:
        self.auras.append((phase, detail))


def test_utterance_cjk_stop_wake_filler_and_connector():
    # Qwen3-ASR inserts commas inside combined Chinese stop phrases.
    assert is_stop("停下，别动。")
    assert is_partial_stop("停下，别动。")
    assert is_stop("请停一下")
    assert not is_partial_stop("暂停")
    assert not is_stop("暂停音乐")

    assert strip_wake_word("小V，帮我打开微信") == (True, "帮我打开微信")
    assert strip_wake_word("Vivic 打开计算器") == (True, "打开计算器")
    assert strip_wake_word("嗨小微！") == (True, "")
    assert strip_wake_word("今天天气不错") == (False, "今天天气不错")

    for filler in ("嗯", "哈哈哈哈", "哦", "喂妈", "好的", "哎呀"):
        assert is_filler_or_noise(filler), filler
    assert not is_filler_or_noise("打开微信")
    assert not is_filler_or_noise("停")

    assert ends_with_connector("打开浏览器然后")
    assert ends_with_connector("帮我看看那个")
    assert not ends_with_connector("打开浏览器")


def test_local_model_manifest_and_ram_default(monkeypatch, tmp_path: Path):
    assert "local-listen" in LIVE_VENDORS and "local" in LIVE_VENDORS
    assert set(ASR_PACKS) == {"sensevoice", "qwen3-asr"}
    for pack in (VAD_PACK, *ASR_PACKS.values()):
        for mf in pack.files:
            assert mf.size > 0
            assert len(mf.sha256) == 64

    monkeypatch.delenv("FREEFALL_LOCAL_ASR", raising=False)
    monkeypatch.setattr("freefall.live.local_models.total_memory_gb", lambda: 16.0)
    assert default_asr_key() == "qwen3-asr"
    monkeypatch.setattr("freefall.live.local_models.total_memory_gb", lambda: 8.0)
    assert default_asr_key() == "sensevoice"
    assert resolve_asr_key("hq") == "qwen3-asr"
    assert resolve_asr_key("lite") == "sensevoice"
    with pytest.raises(ValueError):
        resolve_asr_key("nonexistent")

    # Verify strict size + hash check rejects tampered files.
    mf = VAD_PACK.files[0]
    p = tmp_path / VAD_PACK.folder / mf.local_rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(b"short")
    assert not file_ready(VAD_PACK, mf, tmp_path)
    p.write_bytes(b"\x00" * mf.size)
    assert hashlib.sha256(p.read_bytes()).hexdigest() != mf.sha256
    assert not file_ready(VAD_PACK, mf, tmp_path, verify_hash=True)


def test_parse_route_json():
    d = _parse_route_json('```json\n{"for_me": 0.92, "op": "amend", "task": "把系统设置切到深色"}\n```', "换成深色")
    assert d == RouteDecision(for_me=0.92, op="amend", task="把系统设置切到深色")
    d2 = _parse_route_json('{"for_me": false, "op": "ignore", "task": ""}', "哈哈")
    assert d2 == RouteDecision(for_me=0.0, op="ignore", task="")
    assert _parse_route_json("not json", "x") is None


def test_local_listen_holds_on_speech_and_drops_idle_chat():
    async def run() -> None:
        routed: list[tuple[str, dict]] = []

        async def router(text: str, ctx: dict) -> RouteDecision:
            routed.append((text, ctx))
            if "火锅" in text:
                return RouteDecision(for_me=0.1, op="ignore", task="")
            return RouteDecision(for_me=0.9, op="amend", task="用计算器算 2026 减 1024")

        # 1) Idle side-talk is dropped silently without emitting transcript_in or tool_call.
        now = [100.0]
        backend = LocalListenBackend(
            "sensevoice",
            Config(provider="fake:demo"),
            vad_factory=lambda _: FakeVAD(),
            asr_factory=lambda _k, _d: FakeASR("等会儿去吃火锅吧"),
            router_fn=router,
            clock=lambda: now[0],
        )
        sess = FakeSession(busy=False)
        backend.bind_session(sess)
        await backend.connect("sys", [])
        await backend._handle_final_utterance("等会儿去吃火锅吧")
        await backend._handle_final_utterance("哈哈哈")
        await backend._handle_final_utterance("停")  # stray stop while idle is dropped
        await backend.close()

        evs = [ev async for ev in backend.events()]
        assert not any(ev.kind in ("transcript_in", "tool_call") for ev in evs)
        assert len(routed) == 1  # filler and stray idle stop never called router

        # 2) Busy amend rewrites task with context and emits operate(op="amend").
        backend2 = LocalListenBackend(
            "qwen3-asr",
            Config(provider="fake:demo"),
            vad_factory=lambda _: FakeVAD(),
            asr_factory=lambda _k, _d: FakeASR("不对改成减法"),
            router_fn=router,
            clock=lambda: now[0],
        )
        sess2 = FakeSession(busy=True, app="计算器", active_title="计算 2026 加 1024")
        backend2.bind_session(sess2)
        await backend2.connect("sys", [])
        await backend2._on_speech_start()
        assert sess2.holds[-1] is True
        await backend2._handle_final_utterance("不对改成减法")
        assert sess2.holds[-1] is False  # released after routing
        await backend2.close()

        evs2 = [ev async for ev in backend2.events()]
        calls = [ev for ev in evs2 if ev.kind == "tool_call"]
        assert len(calls) == 1
        assert calls[0].name == "operate"
        assert calls[0].args == {"op": "amend", "intent": "用计算器算 2026 减 1024"}

        # 3) Wake word while idle bypasses router completely (0 ms gate).
        routed.clear()
        backend3 = LocalListenBackend(
            "sensevoice",
            Config(provider="fake:demo"),
            vad_factory=lambda _: FakeVAD(),
            asr_factory=lambda _k, _d: FakeASR("小V，帮我检查一下设置"),
            router_fn=router,
            clock=lambda: now[0],
        )
        backend3.bind_session(FakeSession(busy=False))
        await backend3.connect("sys", [])
        await backend3._handle_final_utterance("小V，帮我检查一下设置")
        await backend3.close()
        assert routed == []
        calls3 = [ev for ev in [e async for e in backend3.events()] if ev.kind == "tool_call"]
        assert calls3 and calls3[0].args == {"op": "new", "intent": "帮我检查一下设置"}

    asyncio.run(run())


def test_local_listen_worker_pipeline_and_backpressure():
    async def run() -> None:
        asr = FakeASR("小V，检查状态")
        backend = LocalListenBackend(
            "sensevoice",
            Config(provider="fake:demo"),
            vad_factory=lambda _: FakeVAD(speech_frames=16, emit_after=18),
            asr_factory=lambda _k, _d: asr,
            router_fn=lambda _t, _c: asyncio.sleep(0, result=None),  # type: ignore[arg-type]
        )
        sess = FakeSession(busy=False)
        backend.bind_session(sess)
        await backend.connect("sys", [])
        pcm = _tone_pcm16((VAD_WINDOW * 20) / SAMPLE_RATE, amp=0.3, rate=SAMPLE_RATE)
        await backend.send_audio(pcm, SAMPLE_RATE)

        found = None

        async def _wait():
            nonlocal found
            async for ev in backend.events():
                if ev.kind == "tool_call":
                    found = ev
                    return

        await asyncio.wait_for(_wait(), timeout=2.0)
        assert found is not None and found.args["intent"] == "检查状态"
        assert asr.calls >= 1
        await backend.close()

    asyncio.run(run())


def test_router_timeout_is_generous_and_hints_when_followup():
    assert ROUTER_TIMEOUT_S >= 6.0

    async def run() -> None:
        async def slow_none(_t: str, _c: dict):
            return None

        backend = LocalListenBackend(
            "sensevoice",
            Config(provider="fake:demo"),
            vad_factory=lambda _: FakeVAD(),
            asr_factory=lambda _k, _d: FakeASR("换成深色的"),
            router_fn=slow_none,
        )
        backend.bind_session(FakeSession(busy=False))
        await backend.connect("sys", [])
        backend.touch_interaction()  # inside follow-up window
        await backend._handle_final_utterance("换成深色的")
        await backend.close()
        evs = [e async for e in backend.events()]
        assert any(e.kind == "activity" and e.meta.get("detail") == "没听清，再说一次" for e in evs)

    asyncio.run(run())


def test_live_agent_forwards_quiet_hint_while_task_is_busy():
    from freefall.live.agent import LiveAgent
    from freefall.live.base import LiveEvent

    async def run() -> None:
        emitted: list[tuple[str, dict]] = []
        auras: list[tuple[str, str]] = []

        class BusySess:
            clock = SimpleNamespace(now=lambda: 1.0)
            state = {}
            target_app = None

            def turn_busy(self) -> bool:
                return True

            async def emit(self, typ: str, **kw) -> None:
                emitted.append((typ, kw))

            async def emit_aura(self, phase: str, *, intensity: float = 0.5, detail: str = "") -> None:
                auras.append((phase, detail))

        class StubBackend:
            name = "local-listen:sensevoice"
            is_orchestrated_voice = True
            is_local_only_voice = True
            supports_vision = False
            max_fps = 0.0
            audio_rate = 16000
            prefers_crops = False

            async def events(self):
                yield LiveEvent(
                    "activity", text="user", active=False, meta={"quiet": True, "detail": "没听清，再说一次"}
                )
                yield LiveEvent("activity", text="user", active=False, meta={"quiet": True})

        agent = LiveAgent(BusySess(), StubBackend(), None, None, speak=False)  # type: ignore[arg-type]
        await agent._events()
        # Explicit hint MUST surface under the cloud even while busy without flipping phase back to listening.
        assert auras == [("acting", "没听清，再说一次")]
        assert len([e for e in emitted if e[0] == "live.activity"]) == 2

    asyncio.run(run())
