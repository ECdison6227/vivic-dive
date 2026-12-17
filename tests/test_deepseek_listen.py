"""Offline audio, interruption, routing and agent integration for continuous listening."""

from __future__ import annotations

import asyncio
import json
import math
import struct
import time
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
from freefall.live import LIVE_VENDORS, make_backend
from freefall.live.deepseek_listen import (
    ROUTER_TIMEOUT_S,
    SAMPLE_RATE,
    VAD_WINDOW,
    DeepSeekListenBackend,
    RouteDecision,
    _parse_route_json,
)


def _tone_pcm16(seconds: float, amp: float = 0.25, rate: int = SAMPLE_RATE) -> bytes:
    n = int(seconds * rate)
    samples = [int(max(-1.0, min(1.0, amp * math.sin(2 * math.pi * 240 * i / rate))) * 32767) for i in range(n)]
    return struct.pack(f"<{n}h", *samples)


class FakeASR:
    def __init__(self, text: str) -> None:
        self.text = text
        self.calls: list[bytes] = []

    async def __call__(self, pcm: bytes, rate: int) -> str:
        assert rate == SAMPLE_RATE
        self.calls.append(pcm)
        return self.text


def _frames(n, value=8192):
    return struct.pack("<h", value) * (VAD_WINDOW * n)


async def _drain(backend):
    while tasks := list(backend._bg_tasks):
        done, pending = await asyncio.wait(tasks, timeout=2)
        assert not pending
        for task in done:
            if not task.cancelled():
                task.result()
        await asyncio.sleep(0)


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
    # ASR sometimes inserts commas inside combined Chinese stop phrases.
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


@pytest.mark.parametrize("vendor", ["deepseek-listen", "cloud-listen"])
def test_key_required_before_listening_and_injection_works(monkeypatch, vendor):
    from freefall.cli import _key_vendor

    monkeypatch.delenv("DEEPSEEK_API_KEY", raising=False)
    spec = vendor + ":asr"
    assert "local" not in LIVE_VENDORS and _key_vendor(spec) == "deepseek"
    b = make_backend(spec, Config())
    with pytest.raises(RuntimeError, match="请先在「连接设置」填入 DeepSeek API Key（用于云端语音识别）"):
        asyncio.run(b.connect("", []))
    assert b._events_q.empty() and not b._bg_tasks
    injected = make_backend(spec, Config(), transcribe_fn=FakeASR(""))
    asyncio.run(injected.connect("", []))


def test_gateway_uses_deepseek_transcription_and_resamples(monkeypatch):
    from freefall.audio.stt import DeepSeekTranscription

    seen = []

    async def transcribe(self, pcm, rate):
        seen.append((self.base_url, self._key, rate, len(pcm)))
        return "检查状态"

    monkeypatch.setenv("DEEPSEEK_API_KEY", "asr-only")
    monkeypatch.setenv("FREEFALL_DEEPSEEK_BASE_URL", "https://asr.example.org/")
    monkeypatch.setattr(DeepSeekTranscription, "transcribe", transcribe)

    async def run():
        b = make_backend("cloud-listen:asr", Config(provider="openai-compatible:qwen4-max"))
        await b.connect("", [])
        await b.send_audio(_tone_pcm16(0.64, rate=24000) + bytes(48000), 24000)
        await _drain(b)
        assert seen == [("https://asr.example.org", "asr-only", 16000, len(_frames(38)))]
        await b.close()

    asyncio.run(run())


def test_parse_route_json():
    d = _parse_route_json('```json\n{"for_me": 0.92, "op": "amend", "task": "把系统设置切到深色"}\n```', "换成深色")
    assert d == RouteDecision(for_me=0.92, op="amend", task="把系统设置切到深色")
    d2 = _parse_route_json('{"for_me": false, "op": "ignore", "task": ""}', "哈哈")
    assert d2 == RouteDecision(for_me=0.0, op="ignore", task="")
    assert _parse_route_json("not json", "x") is None


def test_deepseek_listen_direct_when_idle_and_routes_when_busy():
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
        backend = DeepSeekListenBackend(
            "asr",
            Config(provider="fake:demo"),
            transcribe_fn=FakeASR("帮我查一下今天日程"),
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
        backend2 = DeepSeekListenBackend(
            "asr",
            Config(provider="fake:demo"),
            transcribe_fn=FakeASR("不对改成减法"),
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
        backend3 = DeepSeekListenBackend(
            "asr",
            Config(provider="fake:demo"),
            transcribe_fn=FakeASR("小V，帮我检查一下设置"),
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


def test_deepseek_listen_audio_pipeline():
    async def run() -> None:
        asr = FakeASR("小V，检查状态")
        backend = DeepSeekListenBackend(
            "asr",
            Config(provider="fake:demo"),
            transcribe_fn=asr,
            router_fn=lambda _t, _c: asyncio.sleep(0, result=None),  # type: ignore[arg-type]
        )
        sess = FakeSession(busy=False)
        backend.bind_session(sess)
        await backend.connect("sys", [])
        pcm = _tone_pcm16((VAD_WINDOW * 20) / SAMPLE_RATE, amp=0.3, rate=SAMPLE_RATE)
        await backend.send_audio(pcm + _frames(18, 0), SAMPLE_RATE)

        found = None

        async def _wait():
            nonlocal found
            async for ev in backend.events():
                if ev.kind == "tool_call":
                    found = ev
                    return

        await asyncio.wait_for(_wait(), timeout=2.0)
        assert found is not None and found.args["intent"] == "检查状态"
        assert len(asr.calls) == 1
        await backend.close()

    asyncio.run(run())


def test_router_timeout_is_generous_and_hints_when_busy():
    assert ROUTER_TIMEOUT_S >= 6.0

    async def run() -> None:
        async def slow_none(_t: str, _c: dict):
            return None

        backend = DeepSeekListenBackend(
            "asr",
            Config(provider="fake:demo"),
            transcribe_fn=FakeASR("换成深色的"),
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
            name = "deepseek-listen:asr"
            is_orchestrated_voice = True
            routes_locally = True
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
    backend = DeepSeekListenBackend(
        "asr",
        s.cfg,
        transcribe_fn=FakeASR(""),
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
def test_startup_is_cancellable_and_drops_audio(monkeypatch, action):
    from freefall.server.session import HEADER

    async def run():
        started, cancelled = asyncio.Event(), asyncio.Event()
        calls, states = [], []

        async def blocked_connect(self, *args):
            calls.append(self)
            started.set()
            try:
                await asyncio.Event().wait()
            finally:
                cancelled.set()

        s, _, _ = _local_pair()
        s.cfg.grounder = ""
        monkeypatch.setattr(DeepSeekListenBackend, "connect", blocked_connect)

        async def emit(kind, **kwargs):
            if kind == "live.state":
                states.append(kwargs)

        s.emit = emit
        start = json.dumps({"type": "live.start", "data": {"provider": "deepseek-listen:asr"}})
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
            assert len(calls) == 1 and calls[0]._closed
            assert s.live is None and s._live_starting is None
            assert [st["on"] for st in states] == ([] if action == "close" else [False])
        finally:
            if action != "close":
                await s.close()

    asyncio.run(asyncio.wait_for(run(), 2))


def test_instant_uses_session_target_platform_and_scroll_in_both_stages(monkeypatch):
    from freefall import instant

    async def run():
        s, backend, agent = _local_pair()
        s.platform = "windows"
        s.state["frontmost_app"] = "Mail"
        s.target_app = "Google Chrome"
        s.last_scroll = (s.clock.now(), 0, 250)
        calls = []
        monkeypatch.setattr(s, "start_instant", lambda text, intent, **kw: calls.append(intent))
        for phrase in ("reload", "继续"):
            await backend._handle_final_utterance(phrase)
            ev = backend._events_q.get_nowait()
            assert not ev.meta["routed_locally"] and ev.meta["fallback_intent"] == phrase
            await agent._on_event(ev)
            assert backend._events_q.empty()
        assert calls == [instant.Intent("press", keys=("control", "r")), instant.Intent("repeat", dy=250)]
        assert agent._claimed_fast_rev == s.ledger.utterance_rev
        s.target_app, s.state["frontmost_app"] = "Mail", "Safari"
        await backend._handle_final_utterance("reload")
        assert backend._events_q.get_nowait().meta["routed_locally"]
        assert backend._events_q.get_nowait().args == {"op": "new", "intent": "reload"}
        await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("race", ["focus", "busy", "during_aura", "match_error", "start_error", "stop", "success"])
def test_local_instant_handoff_executes_exactly_once_or_is_invalidated(monkeypatch, race):
    from freefall import instant

    async def run():
        s, backend, agent = _local_pair()
        s.state["frontmost_app"] = "Safari"
        await backend._handle_final_utterance("reload")
        ev = backend._events_q.get_nowait()
        assert backend._events_q.empty() and not ev.meta["routed_locally"]
        started = []
        monkeypatch.setattr(s, "_ensure_queue_pump", lambda: None)

        def fail(*args, **kwargs):
            raise ValueError("instant unavailable")

        def start(text, *args, **kwargs):
            started.append(text)
            return {"task_id": 7}

        async def aura(phase, **kw):
            if phase == "acting":
                if race == "during_aura":
                    s.acting = True
                if race == "stop":
                    s.invalidate_voice()

        monkeypatch.setattr(s, "emit_aura", aura)
        monkeypatch.setattr(s, "start_instant", fail if race == "start_error" else start)
        if race == "match_error":
            monkeypatch.setattr(instant, "match", fail)
        if race == "busy":
            s.acting = True
        if race == "focus":
            s.state["frontmost_app"] = "Mail"
        await agent._on_event(ev)
        await asyncio.gather(*agent.tasks)
        assert started == (["reload"] if race == "success" else [])
        queued = s.live_queue.snapshot()["items"]
        assert [it["title"] for it in queued] == ([] if race in ("stop", "success") else ["reload"])
        assert all(it["origin"] == "voice" for it in queued)
        await s.close()

    asyncio.run(run())


@pytest.mark.parametrize(
    "text,busy,duration,amplitude,decodes,stops",
    [
        ("停", True, 0.14, 0.2, 1, 1),
        ("小V，停", True, 0.32, 0.2, 1, 1),
        ("停", False, 0.2, 0.2, 0, 0),
        ("停", True, 0.139, 0.2, 0, 0),
        ("停", True, 0.3, 0.001, 0, 0),
        ("打开微信", False, 0.34, 0.2, 0, 0),
        ("打开微信", True, 0.34, 0.2, 1, 0),
        ("不要停下", True, 0.2, 0.2, 1, 0),
    ],
)
def test_short_segments_only_admit_exact_stops(text, busy, duration, amplitude, decodes, stops):
    async def run():
        async def unexpected(*args):
            pytest.fail("short speech must never reach the router")

        s, b, agent = _local_pair(unexpected)
        s.acting = busy
        generation = s.voice_generation
        asr = FakeASR(text)
        b._transcribe = asr
        pcm = struct.pack("<h", int(32767 * amplitude)) * int(duration * SAMPLE_RATE)
        await b.send_audio(_frames(12, 0) + pcm + _frames(20, 0), SAMPLE_RATE)
        await _drain(b)
        assert len(asr.calls) == decodes
        events = []
        while not b._events_q.empty():
            ev = b._events_q.get_nowait()
            events.append(ev)
            await agent._on_event(ev)
        assert sum(ev.kind == "transcript_in" for ev in events) == stops
        assert not any(ev.kind == "tool_call" for ev in events)
        assert s._speech_hold_event.is_set()
        assert (s.voice_generation > generation) == bool(stops)
        await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("router", ["", "   ", "local:quick"])
def test_voice_router_selects_text_provider_and_defaults_to_planner(monkeypatch, router):
    sent = []

    class Provider:
        async def stream(self, messages, *, images, max_tokens):
            assert not images and max_tokens == 96
            yield '{"for_me":1,"op":"new"}'

    def get_provider(spec, cfg):
        sent.append(spec)
        return Provider()

    monkeypatch.setattr("freefall.providers.get_provider", get_provider)
    b = DeepSeekListenBackend("asr", Config(provider="local:vision", voice_router=router))
    b.bind_session(FakeSession(busy=True))
    asyncio.run(b._handle_final_utterance("把字体调大"))
    assert sent == [router.strip() or "local:vision"]


def test_idle_chatter_matches_only_whole_phrases():
    from freefall.audio.utterance import is_idle_chatter

    for phrase in (
        "真麻烦",
        "搞什么啊？",
        "算了，算了。",
        "奇怪了",
        "今天吃什么",
        "好累啊",
        "我去喝口水",
        "等会儿回来",
        "喂，你好！",
        "早上好",
        "喂，哪位？",
        "今晚我们吃什么",
    ):
        assert is_idle_chatter(phrase), phrase
    for phrase in (
        "计算器算一下",
        "看看报错",
        "把字体调大",
        "打开微信",
        "真麻烦，帮我关掉",
        "好累啊，打开音乐",
        "今天吃什么.com",
        "~/今天吃什么",
        "/真麻烦",
        "https://example.com",
        "微信",
        "小V，奇怪了",
        "停",
        "点一下",
        "往下滑",
        "继续",
        "输入你好",
        "看看今天吃什么",
        "奇怪了，Safari",
    ):
        assert not is_idle_chatter(phrase), phrase
    for phrase in ("好", "对", "行", "是的"):
        assert is_filler_or_noise(phrase)


def test_idle_chatter_gate_preserves_wake_and_busy_routing():
    async def run():
        routed = []

        async def router(text, ctx):
            routed.append(text)
            return RouteDecision(0, "ignore")

        s, b, _ = _local_pair(router)
        await b._handle_final_utterance("真麻烦")
        assert b._events_q.get_nowait().meta["quiet"]
        assert b._events_q.empty()
        await b._handle_final_utterance("小V，真麻烦")
        assert b._events_q.get_nowait().text == "真麻烦"
        assert b._events_q.get_nowait().args == {"op": "new", "intent": "真麻烦"}
        assert not routed
        s.acting = True
        await b._handle_final_utterance("真麻烦")
        assert routed == ["真麻烦"]
        await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("busy", [False, True])
def test_unambiguous_local_tools_bypass_router_even_while_busy(busy):
    async def run():
        async def unexpected(*_):
            pytest.fail("deterministic tool routed as an amendment")

        s, b, _ = _local_pair(unexpected)
        s.acting = busy
        for phrase, name, args in (
            ("任务列表", "tasks", {"op": "list"}),
            ("还有几个任务？", "tasks", {"op": "list"}),
            ("清空任务队列", "tasks", {"op": "clear"}),
            ("看看中转站", "hub", {"op": "list"}),
            ("中转站有什么", "hub", {"op": "list"}),
            ("清空中转站", "hub", {"op": "clear"}),
            ("收起便签", "sticky", {"op": "clear"}),
            ("关掉便签", "sticky", {"op": "clear"}),
            ("清除便签", "sticky", {"op": "clear"}),
            ("贴个便签：明天交报告", "sticky", {"op": "show", "text": "明天交报告"}),
            ("记个便签 买牛奶", "sticky", {"op": "show", "text": "买牛奶"}),
            *((q, "look", {"question": q}) for q in ("帮我看看屏幕上写了什么", "屏幕上有什么报错", "当前屏幕是什么？")),
            *((q, "guide", {"instruction": q}) for q in ("教我怎么打开设置", "指给我看保存按钮", "在哪里点确定")),
        ):
            await b._on_speech_start()
            await b._handle_final_utterance("小V，" + phrase)
            assert b._events_q.get_nowait().kind == "activity"
            transcript, tool = b._events_q.get_nowait(), b._events_q.get_nowait()
            assert transcript.text == phrase and transcript.meta["routed_locally"]
            assert (tool.kind, tool.name, tool.args) == ("tool_call", name, args)
            assert b._events_q.empty() and s._speech_hold_event.is_set()
        await s.close()

    asyncio.run(run())


def test_mixed_or_negative_requests_do_not_trigger_local_tools():
    async def run():
        s, b, _ = _local_pair()
        for text in (
            "不要清空任务队列",
            "清空中转站？",
            "清空中转站之前先备份",
            "输入任务列表",
            "记个便签",
            "帮我看看屏幕上写了什么然后点击确定",
            "屏幕上有什么报错，帮我打开日志",
            "屏幕上输入密码",
            "教我怎么打开设置，再帮我点确定",
            "指给我看然后帮我打开微信",
            "把字体调大",
        ):
            await b._handle_final_utterance(text)
            assert b._events_q.get_nowait().text == text
            tool = b._events_q.get_nowait()
            assert tool.name == "operate" and tool.args == {"op": "new", "intent": text}
        await s.close()

    asyncio.run(run())


def test_local_look_streams_frame_and_displays_separate_tool_results(monkeypatch):
    from freefall.types import Frame, Message

    async def run():
        s, b, agent = _local_pair()
        frame = s.ring.push(Frame(b"frame", 640, 400, s.clock.now()))
        seen, replies = [], []

        class Vision:
            async def stream(self, messages, *, images, max_tokens):
                seen.append((messages, images, max_tokens))
                yield "文件"
                yield "未找到"

        async def emit(kind, **kw):
            if kind == "live.transcript" and kw["role"] == "agent":
                assert kw["final"]
                replies.append(kw["text"])

        monkeypatch.setattr("freefall.providers.get_provider", lambda *_: Vision())
        monkeypatch.setattr(s, "emit", emit)
        await b._handle_final_utterance("屏幕上有什么报错")
        await agent._on_event(b._events_q.get_nowait())
        await agent._tool(b._events_q.get_nowait())
        ((messages, images, limit),) = seen
        assert messages[0].role == "system" and messages[1] == Message("user", "屏幕上有什么报错")
        assert images == [frame] and limit == 260
        s.live_queue.add("整理资料")
        await b.send_tool_result("q", "tasks", await agent.tool_tasks())
        await b.send_tool_result("h", "hub", await agent.tool_hub())
        await b.send_tool_result("s", "sticky", {"ok": True, "summary": "已收起"})
        await b.send_tool_result("e", "operate", {"ok": False, "error": "出错了"})
        await b.send_tool_result("op", "operate", {"ok": True, "summary": "已开始处理"})
        while not b._events_q.empty():
            ev = b._events_q.get_nowait()
            assert ev.kind == "transcript_out"
            await agent._on_event(ev)
        assert replies == ["文件未找到", "当前任务共 1 项：整理资料", "中转站共 0 项", "已收起", "出错了"]
        await s.close()

    asyncio.run(run())


def test_busy_local_sticky_never_clobbers_planner_ack_or_clears_other_drawings():
    from freefall.types import Frame

    async def run():
        s, b, agent = _local_pair()
        s.acting, s.local, s.serial, s.cmd_id = True, False, 7, "c_000000000007"
        s.capabilities.add("draw")
        s.ring.push(Frame(b"frame", 640, 400, s.clock.now()))
        lines = []

        async def send(payload):
            msg = json.loads(payload)
            if msg["type"] == "computer.commands":
                (cmd,) = msg["data"]["cmds"]
                lines.append(cmd["line"])
                assert cmd["cmd_id"] != s.cmd_id
                await s.receive(
                    json.dumps(
                        {
                            "type": "computer.command.results",
                            "data": {"results": [{"cmd_id": cmd["cmd_id"], "ok": True}]},
                        }
                    )
                )

        s.ws = SimpleNamespace(send=send)
        assert (await agent.tool_sticky(text="下午开会"))["ok"]
        assert (await agent.tool_sticky(op="clear"))["ok"]
        assert not (await agent.tool_sticky(text="enter your password"))["ok"]
        assert len(lines) == 2 and lines[0].startswith("card ") and "下午开会" in lines[0]
        assert lines[1] == "erase @vivic_sticky"
        assert s.cmd_id == "c_000000000007" and s.serial == 7 and not s.pending and s.acting
        await s.close()

    asyncio.run(run())


def test_pending_local_operate_is_not_deduplicated_against_next_utterance(monkeypatch):
    async def run():
        s, b, agent = _local_pair()
        monkeypatch.setattr(s, "_ensure_queue_pump", lambda: None)
        started = []
        monkeypatch.setattr(s, "start_instant", lambda text, *args, **kwargs: started.append(text))
        await b._handle_final_utterance("把字体调大")
        await b._handle_final_utterance("打开微信")
        # Drain both transcripts without yielding to the scheduled tool task.
        while not b._events_q.empty():
            await agent._on_event(b._events_q.get_nowait())
        await asyncio.gather(*agent.tasks)
        assert started == ["打开微信"]
        assert [it["title"] for it in s.live_queue.snapshot()["items"]] == ["把字体调大"]
        await s.close()

    asyncio.run(run())


def test_onset_preroll_hangover_and_silence_across_packets():
    async def run():
        asr = FakeASR("检查状态")
        b = DeepSeekListenBackend("asr", Config(), transcribe_fn=asr)
        await b.connect("", [])
        # RMS just below 0.015, a 96 ms attack and a minute of silence.
        await b.send_audio(_frames(12, 491) + _frames(3) + _frames(1875, 0), SAMPLE_RATE)
        assert not asr.calls and not b._bg_tasks and b._events_q.empty()
        pre = _frames(12, 100)
        voice = _frames(16, 492)
        data = pre + voice + _frames(17, 0)
        for i in range(0, len(data), 764):
            await b.send_audio(data[i : i + 764], SAMPLE_RATE)
        assert b._events_q.get_nowait().active and not asr.calls and not b._bg_tasks
        await b.send_audio(_frames(1, 0), SAMPLE_RATE)
        await _drain(b)
        assert asr.calls == [pre[-9600:] + voice + _frames(18, 0)]
        await b.send_audio(_frames(4) + _frames(8, 0) + _frames(12) + _frames(18, 0), SAMPLE_RATE)
        await _drain(b)
        assert len(asr.calls) == 2
        await b.close()

    asyncio.run(run())


def test_configurable_threshold_and_max_length():
    async def run():
        asr = FakeASR("")
        b = DeepSeekListenBackend("asr", Config(), transcribe_fn=asr, rms_threshold=0.3)
        await b.send_audio(_frames(30) + _frames(18, 0), SAMPLE_RATE)
        assert not b._bg_tasks and b._events_q.empty()
        await b.send_audio(_frames(3500, 16384) + _frames(18, 0), SAMPLE_RATE)
        await _drain(b)
        assert len(asr.calls) == 2
        assert 109.96 < len(asr.calls[0]) / 32000 <= 110.0
        assert all(len(pcm) <= 110 * 32000 for pcm in asr.calls)
        await b.close()

    asyncio.run(run())


@pytest.mark.parametrize("partial", ["暂停", "不要停下", "别动", "小V，停下"])
def test_busy_snapshots_take_whole_prefix_only_and_stop_once(partial):
    async def run():
        asr = FakeASR(partial)
        b = DeepSeekListenBackend("asr", Config(provider="fake:demo"), transcribe_fn=asr)
        b.bind_session(FakeSession(busy=True))
        await b.send_audio(_frames(21), SAMPLE_RATE)
        assert not asr.calls
        await b.send_audio(_frames(1), SAMPLE_RATE)
        assert asr.calls == [_frames(22)]
        stop = is_partial_stop(strip_wake_word(partial)[1])
        await b.send_audio(_frames(22, 6000) + _frames(45) + _frames(18, 0), SAMPLE_RATE)
        await _drain(b)
        await b.close()
        transcripts = [(ev.text, ev.final) async for ev in b.events() if ev.kind == "transcript_in"]
        if stop:
            assert len(asr.calls) == 1 and transcripts == [(strip_wake_word(partial)[1], False)]
        else:
            assert len(asr.calls) == 3 and asr.calls[1] == _frames(22) + _frames(22, 6000)
            assert not any(not final for _, final in transcripts)

    asyncio.run(run())


def test_slow_snapshot_never_queues_more_and_final_takes_priority():
    async def run():
        calls = []
        in_flight = 0

        async def slow(pcm, rate):
            nonlocal in_flight
            in_flight += 1
            calls.append((len(pcm), in_flight))
            try:
                if len(calls) == 1:
                    await asyncio.Event().wait()
                return "停"
            finally:
                in_flight -= 1

        b = DeepSeekListenBackend("asr", Config(), transcribe_fn=slow)
        b.bind_session(FakeSession(busy=True))
        await b.send_audio(_frames(90), SAMPLE_RATE)
        assert calls == [(len(_frames(22)), 1)]
        await b.send_audio(_frames(18, 0), SAMPLE_RATE)
        await _drain(b)
        assert calls == [(len(_frames(22)), 1), (len(_frames(108)), 1)]
        await b.close()
        assert [ev.text async for ev in b.events() if ev.kind == "transcript_in"] == ["停"]

    asyncio.run(run())


def test_late_cloud_response_cannot_revive_stopped_job():
    async def run():
        entered, release = asyncio.Event(), asyncio.Event()

        async def delayed(*args):
            entered.set()
            await release.wait()
            return "打开微信"

        s, b, _ = _local_pair()
        b._transcribe = delayed
        s.acting = True
        await b.send_audio(_frames(16) + _frames(18, 0), SAMPLE_RATE)
        await entered.wait()
        assert not s._speech_hold_event.is_set()
        await s.stop()
        release.set()
        await _drain(b)
        await b.close()
        assert all(e.kind == "activity" for e in [e async for e in b.events()])
        assert s._speech_hold_event.is_set()
        await s.close()

    asyncio.run(asyncio.wait_for(run(), 2))


def test_connector_joins_two_cloud_segments():
    async def run():
        answers = iter(["打开浏览器然后", "查天气"])

        async def transcribe(*_):
            return next(answers)

        b = DeepSeekListenBackend("asr", Config(), transcribe_fn=transcribe)
        await b.send_audio((_frames(15) + _frames(18, 0)) * 2, SAMPLE_RATE)
        await _drain(b)
        await b.close()
        assert [e.args async for e in b.events() if e.kind == "tool_call"] == [
            {"op": "new", "intent": "打开浏览器然后 查天气"}
        ]

    asyncio.run(run())
