"""Tests for v0.9.0 Qwen Omni Realtime backend, video token billing,
make-before-break rotation, numeric AX id regression, delegate mouse lock,
and Session.live_start DashScope grounder / fast-AX resolver wiring.
"""

from __future__ import annotations

import asyncio
import base64
import io
import json
from types import SimpleNamespace
from unittest.mock import patch

from PIL import Image

from freefall.config import Config
from freefall.live.agent import DELEGATE_BUSY, TYPE_WHILE_SPEAKING, LiveAgent
from freefall.live.base import Usage
from freefall.live.qwen import (
    DEFAULT_BASE_URL,
    DEFAULT_MODEL,
    DEFAULT_SILENCE_MS,
    MAX_IMAGE_BYTES,
    ROTATE_AFTER_REPLIES,
    QwenOmniBackend,
    encode_image,
    realtime_url,
    usage_from,
)
from freefall.live.resolve import Resolver, match_ax
from freefall.types import Frame, ToolSpec


def _make_jpeg(size=(640, 360), color=(40, 80, 120)) -> bytes:
    buf = io.BytesIO()
    Image.new("RGB", size, color).save(buf, format="JPEG", quality=75)
    return buf.getvalue()


class FakeWS:
    def __init__(self, incoming: list[dict]):
        self.sent: list[dict] = []
        self._q: asyncio.Queue[str] = asyncio.Queue()
        for item in incoming:
            self._q.put_nowait(json.dumps(item, ensure_ascii=False))
        self.closed = False

    async def send(self, raw: str) -> None:
        self.sent.append(json.loads(raw))

    async def recv(self) -> str:
        return await self._q.get()

    async def __aenter__(self):
        return self

    async def __aexit__(self, *args):
        self.closed = True


def test_realtime_url_normalizes_compatible_mode_and_default_beijing():
    assert realtime_url(None, DEFAULT_MODEL) == (
        "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime"
    )
    assert realtime_url("https://dashscope.aliyuncs.com/compatible-mode/v1", DEFAULT_MODEL) == (
        "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime"
    )
    assert realtime_url("https://dashscope-intl.aliyuncs.com/compatible-mode/v1/", "qwen3.5-omni-plus-realtime") == (
        "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?model=qwen3.5-omni-plus-realtime"
    )
    assert DEFAULT_BASE_URL.startswith("wss://dashscope.aliyuncs.com/")


def test_usage_from_and_video_token_billing():
    u = usage_from(
        {
            "input_tokens": 1521,
            "output_tokens": 37,
            "input_tokens_details": {"text_tokens": 906, "audio_tokens": 21, "video_tokens": 594},
            "output_tokens_details": {"text_tokens": 37},
        }
    )
    assert u.in_text == 906
    assert u.in_audio == 21
    assert u.in_video == 594
    assert u.out_text == 37
    cost = u.cost("qwen3.8-omni-flash-realtime")
    expected = (906 * 0.23 + 21 * 0.93 + 594 * 0.23 + 37 * 0.70) / 1e6
    assert abs(cost - expected) < 1e-12
    assert cost > 0

    # Video tokens must still be billed even if a model omits an explicit in_video rate.
    u2 = Usage(in_video=1_000_000)
    assert u2.cost("gemini-4-live") == 1.00


def test_encode_image_respects_size_and_byte_cap():
    # High-entropy noise image that would exceed 180 KB at high quality
    img = Image.effect_noise((1920, 1080), 80).convert("RGB")
    raw_buf = io.BytesIO()
    img.save(raw_buf, format="JPEG", quality=95)
    out = encode_image(raw_buf.getvalue())
    assert len(out) <= MAX_IMAGE_BYTES
    with Image.open(io.BytesIO(out)) as im:
        assert im.width <= 1280 and im.height <= 720


def test_qwen_handshake_nested_tools_and_speech_frame_push():
    async def run():
        ws = FakeWS(
            [
                {"type": "session.created", "session": {"id": "s1"}},
                {"type": "session.updated", "session": {"id": "s1"}},
                {"type": "input_audio_buffer.speech_started"},
                {"type": "response.text.delta", "delta": "CA1832"},
                {
                    "type": "response.function_call_arguments.done",
                    "name": "act",
                    "call_id": "call_1",
                    "arguments": '{"lines": ["click @\\"搜索\\""]}',
                },
                {
                    "type": "response.done",
                    "response": {
                        "status": "completed",
                        "usage": {
                            "input_tokens_details": {"text_tokens": 900, "audio_tokens": 25, "video_tokens": 594},
                            "output_tokens_details": {"text_tokens": 30},
                        },
                    },
                },
            ]
        )

        backend = QwenOmniBackend(api_key="test-key", silence_ms=DEFAULT_SILENCE_MS)
        frame = Frame(_make_jpeg(), 640, 360, 1.0, seq=1)
        fake_session = SimpleNamespace(ring=SimpleNamespace(newest=lambda: frame))
        backend.bind_session(fake_session)

        tools = [
            ToolSpec("act", "run lines", {"type": "object", "properties": {"lines": {"type": "array"}}}),
            ToolSpec("check", "verify", {"type": "object", "properties": {}}),
            ToolSpec("say", "show text", {"type": "object", "properties": {"text": {"type": "string"}}}),
        ]

        with patch("freefall.live.qwen.connect", return_value=ws):
            await backend.connect("sys", tools)

        # 1) session.update sent with nested function schema, semantic_vad_ec, `check` omitted,
        # and NO extra input_audio_transcription ASR enabled by default.
        assert ws.sent[0]["type"] == "session.update"
        sess_cfg = ws.sent[0]["session"]
        assert sess_cfg["modalities"] == ["text"]
        assert "input_audio_transcription" not in sess_cfg
        assert sess_cfg["turn_detection"]["type"] == "semantic_vad_ec"
        assert sess_cfg["turn_detection"]["silence_duration_ms"] == 350
        tool_names = [t["function"]["name"] for t in sess_cfg["tools"]]
        assert "act" in tool_names and "say" in tool_names and "check" not in tool_names
        assert all(t["type"] == "function" and "function" in t for t in sess_cfg["tools"])

        # 2) initial 100ms silence audio seed sent immediately after session.updated
        assert ws.sent[1]["type"] == "input_audio_buffer.append"
        assert len(base64.b64decode(ws.sent[1]["audio"])) == 3200

        # 3) Consume events: speech_started triggers frame push, text delta & tool call & video usage parsed
        evs = []
        gen = backend.events()
        for _ in range(5):
            evs.append(await asyncio.wait_for(gen.__anext__(), timeout=2.0))
        await asyncio.sleep(0.05)

        kinds = [e.kind for e in evs]
        assert "activity" in kinds
        assert "transcript_out" in kinds
        assert "tool_call" in kinds
        assert "usage" in kinds
        usage_ev = next(e for e in evs if e.kind == "usage")
        assert usage_ev.usage is not None and usage_ev.usage.in_video == 594
        assert any(m.get("type") == "input_image_buffer.append" for m in ws.sent)

        await backend.close()

    asyncio.run(run())


def test_qwen_rotates_session_after_reply_limit():
    async def run():
        first_events = [
            {"type": "session.created"},
            {"type": "session.updated"},
        ]
        for _ in range(ROTATE_AFTER_REPLIES):
            first_events.append(
                {
                    "type": "response.done",
                    "response": {
                        "status": "completed",
                        "usage": {"input_tokens_details": {"text_tokens": 100, "video_tokens": 594}},
                    },
                }
            )
        ws1 = FakeWS(first_events)
        ws2 = FakeWS([{"type": "session.created"}, {"type": "session.updated"}])
        sockets = iter([ws1, ws2])

        backend = QwenOmniBackend(api_key="test-key")
        with patch("freefall.live.qwen.connect", side_effect=lambda *a, **kw: next(sockets)):
            await backend.connect("base sys", [])
            gen = backend.events()
            # Drain 10 turns (each produces usage + turn_complete)
            for _ in range(ROTATE_AFTER_REPLIES * 2):
                await asyncio.wait_for(gen.__anext__(), timeout=2.0)
            # Wait briefly for background make-before-break rotation to finish
            for _ in range(40):
                if backend.rotations >= 1:
                    break
                await asyncio.sleep(0.02)
            assert backend.rotations >= 1
            assert ws2.sent[0]["type"] == "session.update"
            await backend.close()

    asyncio.run(run())


def test_resolve_numeric_target_does_not_match_element_index_id():
    candidates = [
        {"id": 1, "role": "AXButton", "title": "关闭", "x": 335, "y": 48, "w": 30, "h": 30},
        {"id": 2, "role": "AXButton", "title": "显示边栏", "x": 132, "y": 127, "w": 40, "h": 30},
        {"id": 14, "role": "AXButton", "title": "1", "x": 100, "y": 350, "w": 48, "h": 48},
    ]
    hit = match_ax("1", candidates)
    assert hit is not None
    cand, _ = hit
    assert cand["title"] == "1"
    assert cand["id"] == 14


def test_resolver_skip_chooser_and_short_wait():
    async def run():
        chooser_called = False
        grounder_called = False

        class DummyChooser:
            async def decide(self, *a, **kw):
                nonlocal chooser_called
                chooser_called = True
                return []

        class DummyGrounder:
            name = "dashscope:qwen3.8-flash"

            async def locate(self, target, frame):
                nonlocal grounder_called
                grounder_called = True
                return (120, 240)

        async def empty_ax():
            return [{"role": "AXButton", "title": "Other", "x": 10, "y": 10, "w": 20, "h": 20}]

        frame = Frame(_make_jpeg(), 640, 360, 1.0)
        resolver = Resolver(
            empty_ax,
            DummyGrounder(),
            lambda: frame,
            chooser=DummyChooser(),
            ax_wait_s=0.05,
            skip_chooser=True,
        )
        found = await resolver.find("蓝牙")
        assert found is not None
        assert found.x == 120 and found.y == 240
        assert grounder_called is True
        assert chooser_called is False

    asyncio.run(run())


def test_live_agent_blocks_act_during_delegate_and_risky_actions_while_speaking():
    async def run():
        fake_job = SimpleNamespace(done=lambda: False)
        fake_session = SimpleNamespace(job=fake_job, current=7)
        agent = LiveAgent.__new__(LiveAgent)
        agent.s = fake_session
        agent.backend = SimpleNamespace(vendor="qwen")
        agent._delegate_id = 7
        agent.user_speaking = False

        res = await agent.tool_act(['click @"搜索"'])
        assert res["ok"] is False
        assert res["error"] == DELEGATE_BUSY

        # After delegation finishes, Qwen realtime blocks typing, Enter/Delete/combos,
        # and risky targets (send/submit/delete/pay/confirm/publish) while user is speaking.
        agent._delegate_id = None
        agent.user_speaking = True
        r_type = await agent.tool_act(['type "hello"'])
        assert r_type["ok"] is False and r_type["error"] == TYPE_WHILE_SPEAKING
        for blocked_line in (
            "press enter",
            "press backspace",
            "press cmd+a",
            'click @"发送"',
            'click @"发布"',
            'click @"删除草稿"',
            'click @"确认支付"',
        ):
            r = await agent.tool_act([blocked_line])
            assert r["ok"] is False, f"expected blocked while speaking: {blocked_line}"
            assert "说完" in r["error"]

        # Harmless clicks / opens DO run while user is still speaking on Qwen realtime.
        from contextlib import contextmanager

        @contextmanager
        def _fake_turn():
            yield True

        agent.act_lock = asyncio.Lock()
        agent.refs = {}
        agent.last_act_t = None
        seen_qwen = []

        async def _qwen_act(lines):
            seen_qwen.extend(lines)
            return [f"{lines[0]} (ok)"]

        agent.s = SimpleNamespace(
            job=None,
            current=None,
            live_turn=_fake_turn,
            ring=SimpleNamespace(newest=lambda: None),
            clock=SimpleNamespace(now=lambda: 1.0),
            live_act=_qwen_act,
        )
        r_open = await agent.tool_act(['open "Safari"'])
        assert r_open["ok"] is True
        assert seen_qwen == ['open "Safari"']

        # Non-Qwen backends are NOT affected by Qwen's mid-speech guard.
        agent.backend = SimpleNamespace(vendor="gemini")
        seen = []

        async def _live_act(lines):
            seen.extend(lines)
            return [f"{lines[0]} (ok)"]

        agent.s.live_act = _live_act
        r_gem = await agent.tool_act(['type "ok"'])
        assert r_gem["ok"] is True
        assert seen == ['type "ok"']

    asyncio.run(run())


def test_session_live_start_qwen_selects_dashscope_grounder_and_fast_resolver(monkeypatch):
    from freefall.server.session import Session

    async def run():
        monkeypatch.setenv("DASHSCOPE_API_KEY", "test-ds-key")
        monkeypatch.delenv("GEMINI_API_KEY", raising=False)
        monkeypatch.delenv("GOOGLE_API_KEY", raising=False)

        cfg = Config(
            provider="deepseek:deepseek-flash", decider="local", grounder="gemini-computer-use:gemini-3.5-flash-lite"
        )
        sent: list[dict] = []

        async def send_fn(payload: str):
            sent.append(json.loads(payload))

        s = Session(cfg, SimpleNamespace(send=send_fn))
        s.capabilities = {"ax.query"}

        class StubQwen:
            name = "qwen:qwen3.8-omni-flash-realtime"
            model = "qwen3.8-omni-flash-realtime"
            vendor = "qwen"
            max_fps = 1.0
            audio_rate = 16000
            prefers_crops = False
            supports_vision = True

            def bind_session(self, sess):
                self.bound = sess

            async def connect(self, system, tools):
                self.system = system

            async def send_audio(self, pcm, rate):
                pass

            async def send_frame(self, frame, note=""):
                return False

            async def send_text(self, text):
                pass

            async def send_tool_result(self, cid, name, res):
                pass

            async def events(self):
                if False:
                    yield

            async def close(self):
                pass

        stub = StubQwen()
        with patch("freefall.live.make_backend", return_value=stub):
            await s.live_start("qwen:qwen3.8-omni-flash-realtime")
            assert s.live is not None
            assert s.live.resolver.ax_wait_s == 0.35
            assert s.live.resolver.skip_chooser is True
            assert s.live.resolver.grounder is not None
            assert s.live.resolver.grounder.name == "dashscope:qwen3.8-flash"

            await s.live_stop(disconnected=True)
            dis_events = [m for m in sent if m.get("type") == "live.state" and m.get("data", {}).get("on") is False]
            assert dis_events
            assert "千问实时连接已断开" in (dis_events[-1]["data"].get("error") or "")

    asyncio.run(run())
