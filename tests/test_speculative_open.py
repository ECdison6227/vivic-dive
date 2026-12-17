"""Speculative leading `open` for compound commands and macOS shortcut prompts."""

from __future__ import annotations

import asyncio
from io import BytesIO

import pytest
from PIL import Image

from brain_host import as_brain_host
from freefall import instant
from freefall.brain.prompt import system_prompt
from freefall.providers.fake import FakeProvider
from freefall.server.session import HEADER
from test_server import ack, client, send, until


def _stamped_frame(seq: int, color: str, ts: float) -> bytes:
    buf = BytesIO()
    Image.new("RGB", (128, 96), color).save(buf, "JPEG")
    return HEADER.pack(1, ts, seq) + buf.getvalue()


@pytest.mark.parametrize(
    ("text", "expected_app", "expected_rest"),
    [
        ("打开微信，给zlf发早上好", "WeChat", "给zlf发早上好"),
        ("打开微信给zlf发早上好", "WeChat", "给zlf发早上好"),
        ("打开微信后给zlf发早上好", "WeChat", "给zlf发早上好"),
        ("打开微信，然后给zlf发早上好", "WeChat", "给zlf发早上好"),
        ("打开「微信」，给zlf发早上好", "WeChat", "给zlf发早上好"),
        ("帮我先打开系统设置然后切到深色", "System Settings", "切到深色"),
        ("小V，先打开计算器算 248+752", "Calculator", "算 248+752"),
        ("打开计算器，先按清除，算 123+456", "Calculator", "先按清除，算 123+456"),
        ("打开 Chrome 搜索天气", "Google Chrome", "搜索天气"),
        ("打开Chrome搜索天气", "Google Chrome", "搜索天气"),
        ("打开网易云音乐，播放喜欢的歌", "NeteaseMusic", "播放喜欢的歌"),
        ("打开访达，看最近的文档", "Finder", "看最近的文档"),
        ("打开微信查看新消息", "WeChat", "查看新消息"),
        ("打开微信，看下新消息", "WeChat", "看下新消息"),
        ("open Safari and search weather", "Safari", "search weather"),
        ("Please first open Chrome, then check docs", "Google Chrome", "check docs"),
        ("switch to WeChat, send hi", "WeChat", "send hi"),
        (
            "帮我打开微信，发这个图\n[关联文件中转站条目: h1:a.png(image/默认)]",
            "WeChat",
            "发这个图\n[关联文件中转站条目: h1:a.png(image/默认)]",
        ),
    ],
)
def test_match_leading_open_hits(text, expected_app, expected_rest):
    hit = instant.match_leading_open(text, platform="macos")
    assert hit is not None, text
    intent, rest = hit
    assert intent == instant.Intent("open", text=expected_app)
    assert rest == expected_rest


def test_match_leading_open_windows_notepad():
    hit = instant.match_leading_open("打开记事本，写hello", platform="windows")
    assert hit == (instant.Intent("open", text="Notepad"), "写hello")


@pytest.mark.parametrize(
    "text",
    [
        "打开微信",
        "打开微信，",
        "open Safari",
        "open Safari,",
        "打开那个文件然后删除",
        "打开下载的文件",
        "打开设置，关掉提示音",
        "打开照片，裁一下",
        "打开信息列表",
        "打开微信的官网",
        "打开微信官网",
        "打开微信下载页面",
        "打开Chrome下载",
        "打开archive，看文件",
        "打开 QQ音乐，放歌",
        "不要打开微信，打开飞书",
        "请不要打开微信，帮我看下",
        "别打开微信，先看飞书",
        "如果打开微信，就发消息",
        "在微信里打开文件",
        "open settings and turn on dark mode",
        "open example.com and find the docs",
        "open the file and delete it",
        "open Mail and check inbox",
        "open Preview and zoom",
        "open Photos and crop",
        "open Messages and reply",
        "open Maps and search",
        "open Clock and set alarm",
        "open Music and play a song",
        "打开音乐，播放周杰伦",
        "打开微信后怎么关闭提醒？只告诉我步骤，不要打开微信。",
        "打开微信后帮我看看，算了别打开",
        "打开微信，教我怎么清理缓存",
        "open Safari and tell me how to clear cache, don't open it",
        "open Safari and how do I clear cookies?",
        "打开微信输入法设置",
        "打开微信输入法，调一下皮肤",
        "打开微信读书，看最近一章",
        "打开微信开发者工具，运行项目",
        "打开微信支付，查账单",
        "打开飞书文档，看周报",
        "打开Chrome插件，关闭广告拦截",
        "打开微信，等等，别开了",
        "打开微信后会显示上次的聊天记录吗",
        "打开微信好不好",
        "打开微信还是飞书",
        "打开微信，算了",
        "打开微信发票.pdf，提取金额",
        "打开微信发票，看金额",
        "打开微信截图，发给张三",
        "打开微信看下新消息",
        "打开微信.zip，解压",
        "打开Safari.html，看源码",
        "open Safari.dmg, mount it",
        "open Safari and wait, hold on",
        "打开微信，发\n第二行内容",
        "打开浏览器，搜天气",
        "打开预览图",
        "打开音乐文件夹",
        "打开邮件里的附件",
        "打开日历图标",
        "打开地图，搜故宫",
        "打开时钟，定闹钟",
    ],
)
def test_match_leading_open_rejects(text):
    assert instant.match_leading_open(text, platform="macos") is None, text


@pytest.mark.parametrize(
    "text",
    [
        "打开计算器算 248+752",
        "打开微信看下新消息",
        "打开 Chrome 搜索天气",
        "打开微信后怎么关闭提醒？",
        "打开微信输入法设置",
        "打开微信发票.pdf",
        "打开微信后会显示上次的聊天记录吗",
    ],
)
def test_instant_match_does_not_swallow_compound_open(text):
    assert instant.match(text, platform="macos") is None


@pytest.mark.parametrize(
    ("opened", "front", "expected"),
    [
        ("WeChat", "WeChat", True),
        ("WeChat", "微信", True),
        ("Calculator", "计算器", True),
        ("System Settings", "系统设置", True),
        ("Google Chrome", "Chrome", True),
        ("Finder", "访达", True),
        ("Calculator", "Finder", False),
        ("Calculator", "访达", False),
        ("Downloads", "Finder", False),
        ("Desktop", "Finder", False),
        ("WeChat", None, False),
    ],
)
def test_is_same_front_app(opened, front, expected):
    assert instant.is_same_front_app(opened, front) is expected


def test_macos_prompt_includes_shortcut_batches_and_replaces_spotlight():
    app_prompt = system_prompt(platform="macos", app_client=True)
    assert 'open "Name"' in app_prompt
    assert "cmd+space opens Spotlight" not in app_prompt
    assert "WeChat: press cmd+f" in app_prompt
    assert "Feishu / Slack: press cmd+k" in app_prompt
    assert "verify the matching contact/chat" in app_prompt
    assert "wait 300" not in app_prompt
    assert "System Settings" in app_prompt
    assert "press #N" not in app_prompt


def _install_planner(monkeypatch, turns, seen):
    class Planner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            seen.append((messages[0].content, messages[-1].content))
            for line in turns[min(len(seen), len(turns)) - 1]:
                yield line + "\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: Planner())
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")


@pytest.mark.parametrize("mode", ["drive", "background"])
def test_speculative_open_runs_before_turn_one(monkeypatch, mode):
    as_brain_host(monkeypatch, "macos")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "all set"']], seen)

    async def run():
        async with client(mode, platform="macos", drive_consent=(mode == "drive")) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            # Finder frontmost must NOT suppress speculative open of Calculator!
            s.state["frontmost_app"] = "Finder"
            await send(ws, "input.text.append", text="打开计算器算 248+752")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'open "Calculator"'
            assert seen == [], "open must dispatch before the vision planner is called"
            if mode == "drive":
                s.state["frontmost_app"] = "计算器"
                await ws.send(_stamped_frame(18, "blue", ts=2.0))
                await send(ws, "media.frame.meta", seq=18, display=7, captured=2.0)
            await ack(ws, first)
            done = (await until(ws, "computer.commands"))["cmds"][0]
            assert done["line"] == 'done "all set"'
            await ack(ws, done)
            await until(ws, "task.updated", state="done")
            assert not s.stopped

    asyncio.run(run())
    assert len(seen) == 1
    ctx = seen[0][1]
    if mode == "drive":
        assert (
            'Initial step (before turn 1): opened "Calculator" (frontmost with refreshed frame at task start).' in ctx
        )
        assert "on later turns always follow the current screenshot" in ctx
        # Stale Finder frontmost_app must have been refreshed to the new localized app name.
        assert '"frontmost_app": "Finder"' not in ctx
        assert "计算器" in ctx
    else:
        assert 'Initial step (before turn 1): ran open "Calculator" as the background target;' in ctx
    assert "算 248+752" in ctx
    assert 'open "Calculator" (ok)' in ctx


def test_speculative_open_unconfirmed_frontmost_warns_planner(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "waited"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            s.state["frontmost_app"] = "Finder"
            await send(ws, "input.text.append", text="打开微信，看消息")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'open "WeChat"'
            # Do not update frontmost_app (simulates slow cold launch)
            await ack(ws, first)
            done = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, done)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert "refreshed screenshot is not yet confirmed. Check the current screenshot first" in seen[0][1]


def test_speculative_open_skips_for_non_user_mcp_start(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "mcp"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            await s.start("打开计算器，算 1+1", user=False)
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'done "mcp"'
            await ack(ws, first)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert "Initial step (before turn 1):" not in seen[0][1]


def test_speculative_open_skips_when_already_frontmost(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "already open"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            s.state["frontmost_app"] = "微信"
            await send(ws, "input.text.append", text="打开微信，给zlf发早上好")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'done "already open"'
            await ack(ws, first)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert len(seen) == 1
    assert "Initial step (before turn 1):" not in seen[0][1]


def test_speculative_open_skips_in_dry_run_and_guide(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    seen_dry: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "sim"']], seen_dry)

    async def run_dry():
        async with client("dry-run", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            await send(ws, "input.text.append", text="打开计算器，算 1+1")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'done "sim"'
            await ack(ws, first)
            await until(ws, "task.updated", state="done")

    asyncio.run(run_dry())
    assert "Initial step (before turn 1):" not in seen_dry[0][1]

    seen_guide: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['say "点这里"']], seen_guide)

    async def run_guide():
        async with client("dry-run", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            s.modes.add("guide")
            await s.start("打开计算器，算 1+1", mode="guide", user=True)
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'say "点这里"'
            await ack(ws, first)
            await until(ws, "task.updated", state="done")

    asyncio.run(run_guide())
    assert "Initial step (before turn 1):" not in seen_guide[0][1]


def test_speculative_open_runs_for_queued_voice_task(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "voice"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            s.state["frontmost_app"] = "Finder"
            await s.enqueue_task("打开计算器，算 2+2", origin="voice")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'open "Calculator"'
            s.state["frontmost_app"] = "Calculator"
            await ws.send(_stamped_frame(18, "green", ts=2.0))
            await send(ws, "media.frame.meta", seq=18, display=7, captured=2.0)
            await ack(ws, first)
            done = (await until(ws, "computer.commands"))["cmds"][0]
            assert done["line"] == 'done "voice"'
            await ack(ws, done)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert (
        'Initial step (before turn 1): opened "Calculator" (frontmost with refreshed frame at task start).'
        in seen[0][1]
    )


def test_speculative_open_warns_when_frontmost_updated_without_new_frame(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "checked"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            s.state["frontmost_app"] = "Finder"
            await send(ws, "input.text.append", text="打开微信，看消息")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'open "WeChat"'
            # Update frontmost_app, but do NOT send a refreshed frame
            s.state["frontmost_app"] = "WeChat"
            await ack(ws, first)
            done = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, done)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert "refreshed screenshot is not yet confirmed" in seen[0][1]


def test_speculative_open_rejects_pre_open_captured_frame(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "checked"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            s.state["frontmost_app"] = "Finder"
            await send(ws, "input.text.append", text="打开微信，查看消息")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'open "WeChat"'
            s.state["frontmost_app"] = "WeChat"
            await ack(ws, first)
            # Frame captured BEFORE ack's at=1 arrives late: must NOT count as refreshed!
            await ws.send(_stamped_frame(18, "red", ts=1.5))
            await send(ws, "media.frame.meta", seq=18, display=7, captured=0.5)
            done = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, done)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert "refreshed screenshot is not yet confirmed" in seen[0][1]


def test_speculative_open_skips_on_windows_client(monkeypatch):
    as_brain_host(monkeypatch, "windows")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "win"']], seen)

    async def run():
        async with client("drive", platform="windows", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            await send(ws, "input.text.append", text="打开记事本，写hello")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'done "win"'
            await ack(ws, first)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert "Initial step (before turn 1):" not in seen[0][1]


@pytest.mark.parametrize("mode", ["drive", "background"])
def test_speculative_open_failure_falls_back_to_planner(monkeypatch, mode):
    as_brain_host(monkeypatch, "macos")
    seen: list[tuple[str, str]] = []
    _install_planner(monkeypatch, [['done "recovered"']], seen)

    async def run():
        async with client(mode, platform="macos", drive_consent=(mode == "drive")) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.cfg.app_response_timeout_s = 0.01
            await send(ws, "input.text.append", text="打开微信，看消息")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == 'open "WeChat"'
            await send(
                ws,
                "computer.command.results",
                results=[dict(cmd_id=first["cmd_id"], at=1, ok=False, error="open_not_found")],
            )
            # Planner still runs cleanly without speculative-open killswitch abort.
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == 'done "recovered"'
            await ack(ws, second)
            await until(ws, "task.updated", state="done")
            assert not s.stopped

    asyncio.run(run())
    assert len(seen) == 1
    assert "Initial step (before turn 1):" not in seen[0][1]


def test_speculative_open_checks_key_first(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    monkeypatch.delenv("OPENROUTER_API_KEY", raising=False)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="打开微信，看消息")
            err = await until(ws, "error")
            assert err["code"] == "missing_key"

    asyncio.run(run())
