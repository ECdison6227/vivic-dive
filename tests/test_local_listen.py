"""Deterministic offline tests for local open-source continuous listening (v0.7.2 quiet-room direct mode),
utterance wake/filler/connector helpers, SHA-256 model manifest, and bounded speech-onset hold."""

from __future__ import annotations

import asyncio
import hashlib
import json
import math
import struct
import sys
import time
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


def test_local_listen_direct_when_idle_and_routes_when_busy():
    async def run() -> None:
        routed: list[tuple[str, dict]] = []

        async def router(text: str, ctx: dict) -> RouteDecision:
            routed.append((text, ctx))
            if "火锅" in text:
                return RouteDecision(for_me=0.1, op="ignore", task="")
            return RouteDecision(for_me=0.9, op="amend", task="用计算器算 2026 减 1024")

        # 1) Idle quiet-room direct passthrough: fillers and stray stops drop locally,
        #    normal commands pass straight through with 0 router calls.
        now = [100.0]
        backend = LocalListenBackend(
            "sensevoice",
            Config(provider="fake:demo"),
            vad_factory=lambda _: FakeVAD(),
            asr_factory=lambda _k, _d: FakeASR("帮我查一下今天日程"),
            router_fn=router,
            clock=lambda: now[0],
        )
        sess = FakeSession(busy=False)
        backend.bind_session(sess)
        await backend.connect("sys", [])
        await backend._handle_final_utterance("哈哈哈")
        await backend._handle_final_utterance("停")  # stray stop while idle is dropped
        await backend._handle_final_utterance("帮我查一下今天日程")
        await backend.close()

        evs = [ev async for ev in backend.events()]
        calls = [ev for ev in evs if ev.kind == "tool_call"]
        assert len(calls) == 1
        assert calls[0].args == {"op": "new", "intent": "帮我查一下今天日程"}
        assert routed == []  # idle direct mode never incurs an extra router round-trip

        # 2) Busy barge-in still routes: ignore drops quietly, amend rewrites with context.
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
        await backend2._handle_final_utterance("等会儿去吃火锅吧")
        assert sess2.holds[-1] is False  # released after ignored mid-task speech
        await backend2._on_speech_start()
        await backend2._handle_final_utterance("不对改成减法")
        assert sess2.holds[-1] is False  # released after routing
        await backend2.close()

        evs2 = [ev async for ev in backend2.events()]
        calls2 = [ev for ev in evs2 if ev.kind == "tool_call"]
        assert len(calls2) == 1
        assert calls2[0].name == "operate"
        assert calls2[0].args == {"op": "amend", "intent": "用计算器算 2026 减 1024"}
        assert len(routed) == 2

        # 3) Optional wake word prefix while idle is stripped cleanly with 0 router calls.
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


def test_router_timeout_is_generous_and_hints_when_busy():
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
        backend.bind_session(FakeSession(busy=True, app="系统设置", active_title="打开外观设置"))
        await backend.connect("sys", [])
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


def _local_pair(router=None):
    from freefall.live.agent import LiveAgent
    from freefall.server.session import Session

    s = Session(Config(provider="fake:demo", decider="local"))
    backend = LocalListenBackend(
        "sensevoice",
        s.cfg,
        vad_factory=lambda _: FakeVAD(),
        asr_factory=lambda *_: FakeASR(""),
        router_fn=router,
    )
    backend.bind_session(s)
    agent = LiveAgent(s, backend, None, None)
    return s, backend, agent


@pytest.mark.parametrize("phrase", ["小V打开微信", "小微打开微信"])
def test_wake_word_without_separator_bypasses_router(phrase):
    async def run():
        async def unexpected(*_):
            pytest.fail("wake word sent to the router")

        s, backend, _ = _local_pair(unexpected)
        assert strip_wake_word(phrase) == (True, "打开微信")
        assert not strip_wake_word("vivicurious")[0]
        await backend._handle_final_utterance(phrase)
        event = backend._events_q.get_nowait()
        assert event.text == "打开微信" and not event.meta["routed_locally"]
        await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(
    "phrase",
    [
        "小微企业贷款现在很难",
        "维维豆奶很好喝",
        "小微发展很难",
        "维维回来了没",
        "小维找到工作了",
        "威威把杯子打碎了",
        "小微请假了",
    ],
)
def test_everyday_chinese_prefix_is_not_mangled_and_routes_when_busy(phrase):
    async def run():
        seen: list[str] = []

        async def router(text, _ctx):
            seen.append(text)
            return RouteDecision(0.05, "ignore")

        s, backend, _ = _local_pair(router)
        # Everyday words starting with 小微/维维/小维/威威 must never be stripped as a wake word,
        # and during an active task they still go through the router rather than amending blindly.
        assert strip_wake_word(phrase) == (False, phrase)
        s.job = asyncio.create_task(asyncio.sleep(20))
        try:
            await backend._handle_final_utterance(phrase)
            assert seen == [phrase]
            events = []
            while not backend._events_q.empty():
                events.append(backend._events_q.get_nowait())
            assert all(ev.kind == "activity" and not ev.active for ev in events)
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("phrase", ["维维，停下", "小微停下", "小V停下"])
def test_wake_stop_bypasses_router_and_cancels_typed_job(phrase):
    async def run():
        async def unexpected(*_):
            pytest.fail("emergency stop sent to the router")

        s, backend, agent = _local_pair(unexpected)
        s.live = agent
        try:
            await s.start("给表格改名字", user=True)
            old = s.current
            await backend._on_speech_start()
            await backend._handle_final_utterance(phrase)
            while not backend._events_q.empty():
                await agent._on_event(backend._events_q.get_nowait())
            assert old in s.stopped and s.job.done() and s.current is None
            assert s._speech_hold_event.is_set()
            assert not agent.tasks and not s.live_queue.snapshot()["items"]
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("op", ["amend", "cancel"])
@pytest.mark.parametrize("queued", [False, True])
def test_voice_changes_current_typed_job_and_preserves_waiting_manual_work(op, queued):
    async def run():
        s, backend, agent = _local_pair()
        try:
            title = "把会议改到周一"
            if queued:
                active = await s.enqueue_task(title, origin="user")
                await asyncio.sleep(0)
            else:
                await s.start(title, user=True)
            old, job = s.current, s.job
            assert old is not None
            ctx = backend._context_snapshot()
            assert ctx["active_task"] == ctx["recent_task"] == title
            manual = s.live_queue.add("保留后续任务", origin="user")
            s.ledger.bind_task(manual.id)
            result = await agent.tool_operate(op=op, intent="把会议改到周二")
            assert result["ok"] and job.done() and old in s.stopped
            assert s.describe(s.tasks.get(old))["state"] == "stopped"
            if queued:
                assert active.status == "cancelled"
            assert manual.status in ("active", "queued") and s.ledger.is_task_valid(manual.id, manual.epoch)
            if op == "amend":
                replacement = s.live_queue.get(result["task_id"])
                assert replacement.title == "把会议改到周二" and replacement.origin == "voice"
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("interrupt", ["stop", "cancel", "amend", "live.stop", "spoken_stop"])
def test_late_router_cannot_revive_stopped_task(interrupt):
    async def run():
        entered, release = asyncio.Event(), asyncio.Event()

        async def router(*_):
            entered.set()
            await release.wait()
            return RouteDecision(1.0, "new", "迟到的操作")

        s, backend, agent = _local_pair(router)
        s.live = agent
        try:
            await s.start("正在执行的任务", user=True)
            before = s.voice_generation
            old = asyncio.create_task(backend._handle_final_utterance("帮我看看"))
            await entered.wait()
            if interrupt == "stop":
                await s.stop()
            elif interrupt == "live.stop":
                await s.live_stop()
            elif interrupt == "spoken_stop":
                await backend._handle_final_utterance("维维，停下")
                while not backend._events_q.empty():
                    await agent._on_event(backend._events_q.get_nowait())
            else:
                await agent.tool_operate(op=interrupt)
            assert s.voice_generation > before
            release.set()
            await old
            while not backend._events_q.empty():
                ev = backend._events_q.get_nowait()
                assert ev is None or ev.kind == "activity"
            assert not s.live_queue.snapshot()["items"] and (interrupt == "live.stop" or s.current is None)
        finally:
            release.set()
            await s.close()

    asyncio.run(asyncio.wait_for(run(), 2))


def test_stop_discards_already_routed_tool_and_instant_events():
    async def run():
        s, backend, agent = _local_pair()
        await backend._handle_final_utterance("小微打开微信")
        instant = backend._events_q.get_nowait()
        await backend._handle_final_utterance("小V打开深色模式")
        transcript, tool = backend._events_q.get_nowait(), backend._events_q.get_nowait()
        assert tool.kind == "tool_call"
        await s.stop()
        for ev in (instant, transcript, tool):
            await agent._on_event(ev)
        await agent._tool(tool)
        assert not agent.tasks and not s.tasks.list() and not s.live_queue.snapshot()["items"]
        await s.close()

    asyncio.run(run())


def test_speech_hold_spans_slow_router_and_overlapping_utterances():
    async def run():
        entered, release = asyncio.Event(), asyncio.Event()

        async def router(*_):
            entered.set()
            await release.wait()
            return RouteDecision(0.1, "ignore")

        s, backend, _ = _local_pair(router)
        s.job = asyncio.create_task(asyncio.sleep(20))
        try:
            await backend._on_speech_start()
            waiter = asyncio.create_task(s.wait_speech_hold())
            await asyncio.sleep(1.6)
            assert not waiter.done()
            old = asyncio.create_task(backend._handle_final_utterance("我想想看"))
            await entered.wait()
            assert s._speech_hold_until - time.monotonic() >= ROUTER_TIMEOUT_S
            await backend._on_speech_start()
            release.set()
            await old
            assert not s._speech_hold_event.is_set()
            await backend._handle_final_utterance("嗯")
            await asyncio.wait_for(waiter, 0.3)
            await backend._on_speech_start()
            await backend._handle_final_utterance("我想想看")
            assert s._speech_hold_event.is_set()
        finally:
            await s.close()

    asyncio.run(asyncio.wait_for(run(), 4))


def test_speech_hold_waiter_honors_renewal_and_safety_timeout():
    async def run():
        s, _, _ = _local_pair()
        s.set_speech_hold(True, timeout_s=0.1)
        waiter = asyncio.create_task(s.wait_speech_hold(max_total_s=0.5))
        await asyncio.sleep(0)
        s.set_speech_hold(True, timeout_s=0.35)
        await asyncio.sleep(0.16)
        assert not waiter.done()
        await asyncio.wait_for(waiter, 0.5)
        assert s._speech_hold_event.is_set()
        await s.close()

    asyncio.run(run())


def test_speech_hold_waiter_never_deadlocks_under_continuous_background_speech():
    async def run():
        s, _, _ = _local_pair()
        s.set_speech_hold(True, timeout_s=0.2)
        waiter = asyncio.create_task(s.wait_speech_hold(max_total_s=0.35))
        renewing = True

        async def chatter():
            while renewing:
                await asyncio.sleep(0.08)
                s.set_speech_hold(True, timeout_s=0.2)

        bg = asyncio.create_task(chatter())
        try:
            await asyncio.wait_for(waiter, 0.7)
            assert s._speech_hold_event.is_set()
        finally:
            renewing = False
            bg.cancel()
            await asyncio.gather(bg, return_exceptions=True)
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("action", ["live.stop", "stop", "escape", "user-input", "close"])
def test_local_model_download_does_not_block_receive_and_can_be_cancelled(monkeypatch, action):
    from freefall.server.session import HEADER

    async def run():
        loop = asyncio.get_running_loop()
        started, cancelled = asyncio.Event(), asyncio.Event()
        calls, states = [], []

        def blocked_download(*args, cancel, **kwargs):
            calls.append(cancel)
            loop.call_soon_threadsafe(started.set)
            if cancel.wait(timeout=3):
                loop.call_soon_threadsafe(cancelled.set)
            return Path("unused"), Path("unused")

        s, _, _ = _local_pair()
        s.cfg.grounder = ""
        monkeypatch.setitem(sys.modules, "sherpa_onnx", SimpleNamespace())
        monkeypatch.setattr("freefall.live.local_listen.is_installed", lambda *_: False)
        monkeypatch.setattr("freefall.live.local_listen.ensure_downloaded", blocked_download)

        async def emit(kind, **kwargs):
            if kind == "live.state":
                states.append(kwargs)

        s.emit = emit
        start = json.dumps({"type": "live.start", "data": {"provider": "local-listen:sensevoice"}})
        try:
            await asyncio.wait_for(s.receive(start), 0.4)
            await asyncio.wait_for(started.wait(), 1)
            await s.receive(start)
            await s.receive(HEADER.pack(2, 0.0, 1) + b"\0\0" * 200)
            assert s.live is None and not s.audio and not states
            await s.receive(json.dumps({"type": "client.state", "data": {"frontmost_app": "Finder"}}))
            assert s.state["frontmost_app"] == "Finder"
            if action == "stop":
                await s.call("stop")
            elif action == "close":
                await s.close()
            elif action == "live.stop":
                await s.receive(json.dumps({"type": "live.stop", "data": {}}))
            else:
                await s.receive(json.dumps({"type": "computer.input.nack", "data": {"scope": action}}))
            await asyncio.wait_for(cancelled.wait(), 0.5)
            assert len(calls) == 1 and calls[0].is_set()
            assert s.live is None and s._live_starting is None
            assert [st["on"] for st in states] == ([] if action == "close" else [False])
        finally:
            if action != "close":
                await s.close()

    asyncio.run(asyncio.wait_for(run(), 2))
