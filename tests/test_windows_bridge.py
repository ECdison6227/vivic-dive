"""Cross-platform tests for Vivic Dive's Windows desktop client, CF_HDROP packing,
Win32 screen-edge glow state computation, and end-to-end Brain <-> Windows client flow."""

from __future__ import annotations

import asyncio
import json
import struct

import pytest
import websockets

from freefall.config import Config
from freefall.server import Hub
from freefall.win_client import (
    AURA_PALETTE,
    CF_HDROP,
    CF_UNICODETEXT,
    WinHubExecutor,
    WinSessionClient,
    build_windows_session_create,
    compute_aura_visual,
    pack_cf_hdrop,
    unpack_cf_hdrop,
)


def test_cf_hdrop_roundtrip_unicode_and_spaces():
    paths = [
        r"C:\Work\演示用户\Pictures\发布会现场_01.jpg",
        "D:/项目资料/产品架构图 高清.png",
        r"\\NAS\Share\Q4 路演.pdf",
    ]
    blob = pack_cf_hdrop(paths)
    # 20-byte DROPFILES header with pFiles=20, fWide=1
    p_files, x, y, f_nc, f_wide = struct.unpack("<Illii", blob[:20])
    assert (p_files, x, y, f_nc, f_wide) == (20, 0, 0, 0, 1)
    assert blob.endswith(b"\x00\x00\x00\x00")

    decoded = unpack_cf_hdrop(blob)
    assert decoded == [
        r"C:\Work\演示用户\Pictures\发布会现场_01.jpg",
        r"D:\项目资料\产品架构图 高清.png",
        r"\\NAS\Share\Q4 路演.pdf",
    ]


def test_cf_hdrop_rejects_empty():
    with pytest.raises(ValueError):
        pack_cf_hdrop([])
    with pytest.raises(ValueError):
        unpack_cf_hdrop(b"short")


def test_aura_visual_palette_and_intensity_scaling():
    assert set(AURA_PALETTE) == {
        "idle",
        "listening",
        "thinking",
        "acting",
        "speaking",
        "waiting",
        "interrupted",
        "error",
    }
    assert compute_aura_visual("idle", 1.0, "standard") == ("#000000", 0.0, 0)
    assert compute_aura_visual("acting", 0.9, "off") == ("#000000", 0.0, 0)

    c_sub, a_sub, t_sub = compute_aura_visual("acting", 0.85, "subtle")
    c_std, a_std, t_std = compute_aura_visual("acting", 0.85, "standard")
    c_viv, a_viv, t_viv = compute_aura_visual("acting", 0.85, "vivid")
    assert c_sub == c_std == c_viv == "#FF7246"
    assert 0.0 < a_sub < a_std < a_viv <= 0.92
    assert 4 <= t_sub <= t_std <= t_viv <= 28


def test_win_hub_executor_all_actions(tmp_path):
    f1 = tmp_path / "photo_1.jpg"
    f2 = tmp_path / "照片_2.png"
    f1.write_bytes(b"img1")
    f2.write_bytes(b"img2")

    clip_calls: list[tuple[int, bytes]] = []
    proc_calls: list[list[str]] = []
    dialog_sent: list[bool] = []

    ex = WinHubExecutor(
        set_clipboard=lambda fmt, data: clip_calls.append((fmt, data)) or True,
        run_process=lambda argv: proc_calls.append(argv),
        send_dialog_keys=lambda: dialog_sent.append(True),
    )

    assert ex.perform({"action": "copy_files", "paths": [str(f1), str(f2)]}) is True
    assert clip_calls[-1][0] == CF_HDROP
    assert len(unpack_cf_hdrop(clip_calls[-1][1])) == 2

    assert ex.perform({"action": "copy_text", "text": "明天下午三点评审会"}) is True
    assert clip_calls[-1][0] == CF_UNICODETEXT
    assert clip_calls[-1][1].decode("utf-16-le").rstrip("\x00") == "明天下午三点评审会"

    assert ex.perform({"action": "reveal", "paths": [str(f1)]}) is True
    assert proc_calls[-1][0] == "explorer.exe"
    assert proc_calls[-1][1].startswith("/select,")

    assert ex.perform({"action": "pick_dialog", "paths": [str(f2)]}) is True
    assert dialog_sent == [True]

    assert ex.perform({"action": "copy_files", "paths": [str(tmp_path / "missing.png")]}) is False


def test_windows_session_end_to_end_with_brain(tmp_path, monkeypatch):
    """Run a real local WebSocket Brain Session <-> WinSessionClient handshake."""
    import brain_host

    brain_host.as_brain_host(monkeypatch, "windows")
    sample = tmp_path / "deck.pdf"
    sample.write_bytes(b"%PDF-1.4")

    clip_calls: list[tuple[int, bytes]] = []
    ex = WinHubExecutor(set_clipboard=lambda fmt, data: clip_calls.append((fmt, data)) or True)

    async def scenario():
        cfg = Config(provider="fake:demo", decider="local", data_dir=tmp_path)
        hub = Hub(cfg)

        async with websockets.serve(hub.websocket, "127.0.0.1", 0) as srv:
            port = srv.sockets[0].getsockname()[1]
            url = f"ws://127.0.0.1:{port}/v1/session"
            client = WinSessionClient(
                brain_url=url,
                mode="dry-run",
                enable_live=False,
                enable_ui=False,
                hub_executor=ex,
            )

            async with websockets.connect(url) as ws:
                client._ws = ws
                await ws.send(
                    json.dumps(
                        build_windows_session_create(
                            displays=[
                                {
                                    "id": 1,
                                    "width_pt": 1920.0,
                                    "height_pt": 1080.0,
                                    "scale": 1.0,
                                    "origin_x": 0.0,
                                    "origin_y": 0.0,
                                }
                            ],
                            mode="dry-run",
                        )
                    )
                )
                await client.send_event(
                    "hub.sync",
                    {"action": "stage", "items": [{"kind": "file", "path": str(sample), "group": "资料"}]},
                )
                await client.send_event("queue.add", {"title": "查看中转站文件", "insert_front": True})

                # Drain messages until session.created + hub.updated + queue.updated arrive
                seen_types: list[str] = []
                deadline = asyncio.get_running_loop().time() + 3.0
                while asyncio.get_running_loop().time() < deadline:
                    try:
                        raw = await asyncio.wait_for(ws.recv(), timeout=0.3)
                    except asyncio.TimeoutError:
                        if client.hub_items and client.queue_items:
                            break
                        continue
                    if isinstance(raw, str):
                        seen_types.append(json.loads(raw).get("type", ""))
                    await client.handle_brain_message(raw)
                    if client.hub_items and client.queue_items:
                        break

                # In dry-run mode, hub.action is safely blocked
                await client.handle_brain_message(
                    json.dumps(
                        {
                            "type": "hub.action",
                            "data": {"action": "copy_files", "paths": [str(sample)]},
                        }
                    )
                )
                assert clip_calls == []

                # In drive mode, hub.action writes CF_HDROP to Windows clipboard
                client.mode = "drive"
                await client.handle_brain_message(
                    json.dumps(
                        {
                            "type": "hub.action",
                            "data": {"action": "copy_files", "paths": [str(sample)]},
                        }
                    )
                )

            assert "session.created" in seen_types
            assert "hub.updated" in seen_types
            assert "queue.updated" in seen_types
            assert len(client.hub_items) == 1
            assert client.hub_items[0]["title"] == "deck.pdf"
            assert clip_calls and clip_calls[-1][0] == CF_HDROP

    asyncio.run(scenario())


def test_windows_drive_mode_requires_explicit_consent(tmp_path, monkeypatch):
    """Verify Windows client defaults to dry-run and requires explicit drive_consent for drive mode."""
    import brain_host

    brain_host.as_brain_host(monkeypatch, "windows")

    displays = [{"id": 1, "width_pt": 1920.0, "height_pt": 1080.0, "scale": 1.0, "origin": [0.0, 0.0]}]
    default_env = build_windows_session_create(displays=displays)
    assert default_env["data"]["mode"] == "dry-run"
    assert default_env["data"]["drive_consent"] is False
    assert "drive" not in default_env["data"]["modes"]
    assert "protocol_version" not in default_env["data"]
    assert default_env["data"]["displays"][0]["origin"] == [0.0, 0.0]

    # Validate directly against protocol/freefall-protocol.v1.json SessionCreate schema
    from pathlib import Path

    import jsonschema

    schema = json.loads(
        (Path(__file__).resolve().parent.parent / "protocol" / "freefall-protocol.v1.json").read_text(encoding="utf-8")
    )
    jsonschema.validate(
        {"type": "session.create", "id": "evt_win1", "session": None, "ts": 1.0, "data": default_env["data"]},
        schema,
    )

    with pytest.raises(ValueError):
        build_windows_session_create(displays=displays, mode="drive")
    with pytest.raises(ValueError):
        WinSessionClient(mode="drive")

    async def scenario():
        cfg = Config(provider="fake:demo", decider="local", data_dir=tmp_path)
        hub = Hub(cfg)
        async with websockets.serve(hub.websocket, "127.0.0.1", 0) as srv:
            port = srv.sockets[0].getsockname()[1]
            url = f"ws://127.0.0.1:{port}/v1/session"
            async with websockets.connect(url) as ws:
                env = build_windows_session_create(displays=displays, mode="drive", drive_consent=True)
                assert env["data"]["drive_consent"] is True
                assert "drive" in env["data"]["modes"]
                await ws.send(json.dumps(env))
                first = json.loads(await asyncio.wait_for(ws.recv(), timeout=2.0))
                assert first["type"] == "session.created"

    asyncio.run(scenario())


def test_windows_command_results_include_at_and_mode_guards():
    sent: list[dict] = []

    class DummyWS:
        async def send(self, payload):
            sent.append(json.loads(payload))

    async def scenario():
        client = WinSessionClient(mode="dry-run", enable_live=False, enable_ui=False)
        client._ws = DummyWS()
        await client.handle_brain_message(
            json.dumps(
                {
                    "type": "computer.commands",
                    "data": {"cmds": [{"cmd_id": "c1", "line": "click 10 20"}]},
                }
            )
        )
        res = sent[-1]["data"]["results"][0]
        assert res["cmd_id"] == "c1"
        assert res["ok"] is True
        assert isinstance(res["at"], float)
        assert res["observed"] == {"via": "dry-run"}

        client.mode = "guide"
        await client.handle_brain_message(
            json.dumps(
                {
                    "type": "computer.commands",
                    "data": {"cmds": [{"cmd_id": "c2", "line": "click 10 20"}, {"cmd_id": "c3", "line": 'say "hi"'}]},
                }
            )
        )
        guide_res = sent[-1]["data"]["results"]
        assert guide_res[0]["ok"] is False and guide_res[0]["error"] == "guide_mode"
        assert isinstance(guide_res[0]["at"], float)
        assert guide_res[1]["ok"] is True and guide_res[1]["observed"] == {"via": "noop"}

    asyncio.run(scenario())
