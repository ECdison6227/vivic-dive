"""Vivic Dive Windows desktop client: Screen-Edge Glow, Live Task Queue, AI File Staging Hub & Vivic Live bridge.

Zero-Rust-compiler cross-platform runner (`vivicdive win-client`):
- Connects to the local or remote Vivic Dive Brain over WebSocket (`/v1/session`)
  advertising `platform="windows"` and `capabilities=["live", "voice.out", "aura", "hub", "queue"]`.
- Renders a 4-edge click-through Win32 ambient screen glow (`WS_EX_LAYERED | WS_EX_TRANSPARENT |
  WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`) protected by
  `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)` so Screen Capture never sees the glow.
- Executes `hub.action` natively on Windows: `CF_HDROP` (`DROPFILES` wide-char) multi-file clipboard
  writes for pasting photos/files into WeChat/Feishu/QQ/Explorer, `CF_UNICODETEXT`, `explorer /select`,
  and Open/Upload dialog path injection (`Ctrl+V` + `Enter`).
- Provides a lightweight floating dock for the Live Task Queue and File Staging Hub, plus optional
  full-duplex 16 kHz mic / 24 kHz speaker streaming via `sounddevice`.

All protocol packing, `DROPFILES` encoding, aura palettes, and message routing are pure Python and
unit-tested on every OS; Win32 `ctypes` calls are guarded behind `sys.platform == "win32"`.
"""

from __future__ import annotations

import asyncio
import ctypes
import io
import json
import math
import os
import queue as std_queue
import struct
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

# ------------------------------------------------------------------ Win32 constants
GWL_EXSTYLE = -20
WS_EX_LAYERED = 0x00080000
WS_EX_TRANSPARENT = 0x00000020
WS_EX_TOPMOST = 0x00000008
WS_EX_TOOLWINDOW = 0x00000080
WS_EX_NOACTIVATE = 0x08000000

WDA_NONE = 0x00000000
WDA_EXCLUDEFROMCAPTURE = 0x00000011

CF_UNICODETEXT = 13
CF_HDROP = 15
GMEM_MOVEABLE = 0x0002
GMEM_ZEROINIT = 0x0040

# MediaFrame binary wire tags (mirrors server/session.py & MediaFrame.swift)
TAG_FRAME = 0x01
TAG_AUDIO = 0x02
TAG_VOICE = 0x03
MEDIA_HEADER = struct.Struct(">BdI")  # 13 bytes: tag, ts, seq

# Screen-edge glow palette matching macOS ScreenEdgeAura.swift
AURA_PALETTE: dict[str, tuple[str, float, int]] = {
    # phase: (hex_color, base_alpha, base_thickness_px)
    "idle": ("#000000", 0.0, 0),
    "listening": ("#38BDF8", 0.52, 8),
    "thinking": ("#5B8CFF", 0.56, 9),
    "acting": ("#FF7246", 0.72, 11),
    "speaking": ("#2DD4BF", 0.62, 10),
    "waiting": ("#FBBF24", 0.58, 9),
    "interrupted": ("#F59E0B", 0.75, 11),
    "error": ("#FF5577", 0.78, 11),
}

AURA_INTENSITY_MULT: dict[str, float] = {
    "off": 0.0,
    "subtle": 0.55,
    "standard": 1.0,
    "vivid": 1.35,
}


# ------------------------------------------------------------------ CF_HDROP packing (OS-neutral)
def pack_cf_hdrop(paths: list[str]) -> bytes:
    """Build a Win32 DROPFILES (wide-char) buffer for `CF_HDROP` clipboard paste.

    Layout (20-byte header + UTF-16LE NUL-separated paths + extra UTF-16LE NUL):
      DWORD pFiles = 20
      POINT pt     = (0, 0)  (two 32-bit signed ints)
      BOOL  fNC    = 0
      BOOL  fWide  = 1
    """
    cleaned = [p.replace("/", "\\") for p in paths if p]
    if not cleaned:
        raise ValueError("paths must not be empty")
    header = struct.pack("<Illii", 20, 0, 0, 0, 1)
    body = ("\x00".join(cleaned) + "\x00\x00").encode("utf-16-le")
    return header + body


def unpack_cf_hdrop(blob: bytes) -> list[str]:
    """Decode a Win32 DROPFILES buffer back into file paths (for tests & clipboard staging)."""
    if len(blob) < 20:
        raise ValueError("DROPFILES buffer shorter than 20 bytes")
    p_files, _x, _y, _fnc, f_wide = struct.unpack("<Illii", blob[:20])
    if p_files < 20 or p_files > len(blob):
        raise ValueError(f"invalid DROPFILES offset: {p_files}")
    payload = blob[p_files:]
    text = payload.decode("utf-16-le" if f_wide else "mbcs", errors="ignore")
    out: list[str] = []
    for part in text.split("\x00"):
        if not part:
            break
        out.append(part)
    return out


def compute_aura_visual(phase: str, intensity: float = 0.75, setting: str = "standard") -> tuple[str, float, int]:
    """Compute (hex_color, alpha, thickness_px) for the Windows screen-edge glow."""
    color, base_alpha, base_thick = AURA_PALETTE.get(phase, AURA_PALETTE["idle"])
    mult = AURA_INTENSITY_MULT.get(setting, 1.0)
    clamped = max(0.0, min(1.0, float(intensity)))
    if phase == "idle" or mult <= 0.0 or clamped <= 0.01:
        return ("#000000", 0.0, 0)
    alpha = min(0.92, base_alpha * (0.45 + 0.55 * clamped) * mult)
    thick = max(4, min(28, int(round(base_thick * (0.75 + 0.5 * clamped) * min(1.3, mult)))))
    return (color, round(alpha, 3), thick)


# ------------------------------------------------------------------ Win32 clipboard & HubAction bridge
def _win32_set_clipboard_bytes(fmt: int, data: bytes) -> bool:
    if sys.platform != "win32":
        return False
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

    kernel32.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
    kernel32.GlobalAlloc.restype = ctypes.c_void_p
    kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
    kernel32.GlobalLock.restype = ctypes.c_void_p
    kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
    kernel32.GlobalFree.argtypes = [ctypes.c_void_p]
    user32.OpenClipboard.argtypes = [ctypes.c_void_p]
    user32.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
    user32.SetClipboardData.restype = ctypes.c_void_p

    h_mem = kernel32.GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, len(data))
    if not h_mem:
        return False
    ptr = kernel32.GlobalLock(h_mem)
    if not ptr:
        kernel32.GlobalFree(h_mem)
        return False
    ctypes.memmove(ptr, data, len(data))
    kernel32.GlobalUnlock(h_mem)

    opened = False
    for _ in range(5):
        if user32.OpenClipboard(None):
            opened = True
            break
        time.sleep(0.02)
    if not opened:
        kernel32.GlobalFree(h_mem)
        return False
    try:
        user32.EmptyClipboard()
        if not user32.SetClipboardData(fmt, h_mem):
            kernel32.GlobalFree(h_mem)
            return False
        # Ownership of h_mem transfers to the OS on success.
        return True
    finally:
        user32.CloseClipboard()


class WinHubExecutor:
    """Executes `hub.action` events on Windows (with injectable hooks for cross-OS unit tests)."""

    def __init__(
        self,
        *,
        set_clipboard: Callable[[int, bytes], bool] | None = None,
        run_process: Callable[[list[str]], Any] | None = None,
        send_dialog_keys: Callable[[], None] | None = None,
    ) -> None:
        self._set_clipboard = set_clipboard or _win32_set_clipboard_bytes
        self._run_process = run_process or (lambda args: subprocess.Popen(args))
        self._send_dialog_keys = send_dialog_keys or self._default_dialog_keys

    def _default_dialog_keys(self) -> None:
        if sys.platform != "win32":
            return
        from .act.events import OSEvent
        from .act.windows import WindowsPoster

        poster = WindowsPoster()
        # Ctrl+V -> pause -> Enter into the focused Windows File Open/Save filename box
        for ev in [
            OSEvent("key_down", key="control"),
            OSEvent("key_down", key="v"),
            OSEvent("key_up", key="v"),
            OSEvent("key_up", key="control"),
            OSEvent("sleep", ms=180),
            OSEvent("key_down", key="return"),
            OSEvent("key_up", key="return"),
        ]:
            poster.post(ev)

    def perform(self, data: dict[str, Any]) -> bool:
        action = str(data.get("action") or "")
        paths = [str(p) for p in (data.get("paths") or []) if p]
        if action == "copy_files":
            existing = [p for p in paths if os.path.exists(p)]
            if not existing:
                return False
            if data.get("strip_exif") is True:
                from .orchestrator.hub import FileStagingHub

                hub = FileStagingHub()
                cleaned: list[str] = []
                for p in existing:
                    path_obj = Path(p)
                    if path_obj.suffix.lower() in {
                        ".jpg",
                        ".jpeg",
                        ".png",
                        ".webp",
                        ".heic",
                        ".heif",
                        ".bmp",
                        ".tiff",
                        ".tif",
                    }:
                        try:
                            cleaned.append(str(hub._strip_image_exif(path_obj)))
                        except ValueError:
                            # Fail closed: never copy original GPS-tagged image when strip_exif requested
                            return False
                    else:
                        cleaned.append(p)
                existing = cleaned
            blob = pack_cf_hdrop(existing)
            return bool(self._set_clipboard(CF_HDROP, blob))

        if action == "copy_text":
            text = str(data.get("text") or "")
            if not text:
                return False
            buf = (text + "\x00").encode("utf-16-le")
            return bool(self._set_clipboard(CF_UNICODETEXT, buf))

        if action == "reveal":
            existing = [p for p in paths if os.path.exists(p)]
            if not existing:
                return False
            target = existing[0].replace("/", "\\")
            self._run_process(["explorer.exe", f"/select,{target}"])
            return True

        if action == "pick_dialog":
            existing = [p for p in paths if os.path.exists(p)]
            if not existing:
                return False
            win_path = existing[0].replace("/", "\\")
            buf = (win_path + "\x00").encode("utf-16-le")
            if not self._set_clipboard(CF_UNICODETEXT, buf):
                return False
            self._send_dialog_keys()
            return True

        return False


# ------------------------------------------------------------------ Win32 Screen-Edge Aura & Floating Dock
def _apply_win32_overlay_flags(hwnd: int, *, click_through: bool, exclude_capture: bool = True) -> None:
    """Apply click-through / toolwindow / capture-exclusion flags to a Windows HWND."""
    if sys.platform != "win32" or not hwnd:
        return
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    style = user32.GetWindowLongW(hwnd, GWL_EXSTYLE)
    new_style = style | WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE
    if click_through:
        new_style |= WS_EX_TRANSPARENT
    user32.SetWindowLongW(hwnd, GWL_EXSTYLE, new_style)
    if exclude_capture:
        user32.SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)


@dataclass
class AuraSnapshot:
    phase: str = "idle"
    intensity: float = 0.0
    setting: str = "standard"


class WinVivicUI:
    """Thread-safe Tkinter/Win32 UI host: 4-edge click-through screen glow + Queue/Hub dock."""

    def __init__(
        self,
        *,
        on_queue_add: Callable[[str, bool, list[str] | None], None],
        on_queue_cancel: Callable[[int | None, bool], None],
        on_queue_promote: Callable[[int], None],
        on_hub_stage_files: Callable[[list[str]], None],
        on_hub_clear: Callable[[], None],
        on_hub_copy_all: Callable[[bool], None],
        aura_setting: str = "standard",
    ) -> None:
        self._on_queue_add = on_queue_add
        self._on_queue_cancel = on_queue_cancel
        self._on_queue_promote = on_queue_promote
        self._on_hub_stage_files = on_hub_stage_files
        self._on_hub_clear = on_hub_clear
        self._on_hub_copy_all = on_hub_copy_all
        self._inbox: std_queue.Queue[tuple[str, Any]] = std_queue.Queue()
        self._aura = AuraSnapshot(setting=aura_setting)
        self._queue_items: list[dict[str, Any]] = []
        self._hub_items: list[dict[str, Any]] = []
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def start(self) -> None:
        self._thread = threading.Thread(target=self._run_tk, name="vivicdive-win-ui", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._inbox.put(("quit", None))

    def post_aura(self, phase: str, intensity: float = 0.75) -> None:
        self._inbox.put(("aura", (phase, intensity)))

    def post_queue(self, items: list[dict[str, Any]]) -> None:
        self._inbox.put(("queue", items))

    def post_hub(self, items: list[dict[str, Any]]) -> None:
        self._inbox.put(("hub", items))

    def _run_tk(self) -> None:
        try:
            import tkinter as tk
            from tkinter import filedialog
        except Exception:
            return

        root = tk.Tk()
        root.title("Vivic Dive")
        root.configure(bg="#181A1F")
        root.attributes("-topmost", True)
        sw = root.winfo_screenwidth()
        sh = root.winfo_screenheight()

        # Position floating dock cleanly at top-right margin
        dock_w, dock_h = 336, 460
        root.geometry(f"{dock_w}x{dock_h}+{max(12, sw - dock_w - 20)}+72")
        root.update_idletasks()
        if sys.platform == "win32":
            _apply_win32_overlay_flags(root.winfo_id(), click_through=False, exclude_capture=True)

        # 4 thin borderless click-through screen-edge glow strips
        edges: dict[str, tk.Toplevel] = {}
        for side in ("top", "bottom", "left", "right"):
            win = tk.Toplevel(root)
            win.overrideredirect(True)
            win.attributes("-topmost", True)
            win.attributes("-alpha", 0.0)
            win.configure(bg="#FF7246")
            win.withdraw()
            win.update_idletasks()
            if sys.platform == "win32":
                _apply_win32_overlay_flags(win.winfo_id(), click_through=True, exclude_capture=True)
            edges[side] = win

        # Header
        hdr = tk.Frame(root, bg="#181A1F")
        hdr.pack(fill="x", padx=12, pady=(10, 6))
        status_lbl = tk.Label(
            hdr, text="Vivic Dive · 待命中", fg="#F3F4F6", bg="#181A1F", font=("Segoe UI", 11, "bold")
        )
        status_lbl.pack(side="left")
        tk.Button(
            hdr,
            text="全部停止",
            bg="#4A1E27",
            fg="#FF7A93",
            relief="flat",
            font=("Segoe UI", 9),
            command=lambda: self._on_queue_cancel(None, True),
        ).pack(side="right")

        # Live Task Queue section
        tk.Label(
            root, text="实时任务队列（支持实时插队与取消）", fg="#9CA3AF", bg="#181A1F", font=("Segoe UI", 9)
        ).pack(anchor="w", padx=12)
        add_row = tk.Frame(root, bg="#181A1F")
        add_row.pack(fill="x", padx=12, pady=4)
        task_entry = tk.Entry(add_row, bg="#23262E", fg="#F9FAFB", insertbackground="#FF7246", relief="flat")
        task_entry.pack(side="left", fill="x", expand=True, ipady=4, padx=(0, 6))

        def _submit(urgent: bool) -> None:
            txt = task_entry.get().strip()
            if txt:
                task_entry.delete(0, "end")
                self._on_queue_add(txt, urgent, None)

        task_entry.bind("<Return>", lambda _e: _submit(False))
        tk.Button(add_row, text="插队", bg="#FF6233", fg="#FFFFFF", relief="flat", command=lambda: _submit(True)).pack(
            side="left", padx=(0, 4)
        )
        tk.Button(
            add_row, text="+", bg="#2D313B", fg="#F9FAFB", relief="flat", width=3, command=lambda: _submit(False)
        ).pack(side="left")

        queue_list = tk.Listbox(root, bg="#20232B", fg="#F3F4F6", selectbackground="#374151", relief="flat", height=6)
        queue_list.pack(fill="x", padx=12, pady=(2, 4))

        q_btns = tk.Frame(root, bg="#181A1F")
        q_btns.pack(fill="x", padx=12, pady=(0, 8))

        def _selected_task_id() -> int | None:
            sel = queue_list.curselection()
            if not sel or sel[0] >= len(self._queue_items):
                return None
            return int(self._queue_items[sel[0]].get("id", 0)) or None

        tk.Button(
            q_btns,
            text="置顶插队",
            bg="#263142",
            fg="#93C5FD",
            relief="flat",
            command=lambda: (tid := _selected_task_id()) and self._on_queue_promote(tid),
        ).pack(side="left", padx=(0, 6))
        tk.Button(
            q_btns,
            text="取消选中任务",
            bg="#3B1F27",
            fg="#FDA4AF",
            relief="flat",
            command=lambda: (tid := _selected_task_id()) and self._on_queue_cancel(tid, False),
        ).pack(side="left")

        # File Staging Hub section
        tk.Label(
            root, text="文件中转站（AI 自动读取并批量处理）", fg="#9CA3AF", bg="#181A1F", font=("Segoe UI", 9)
        ).pack(anchor="w", padx=12)
        hub_list = tk.Listbox(root, bg="#20232B", fg="#E5E7EB", selectbackground="#374151", relief="flat", height=5)
        hub_list.pack(fill="both", expand=True, padx=12, pady=4)

        strip_var = tk.BooleanVar(value=False)
        hub_btns = tk.Frame(root, bg="#181A1F")
        hub_btns.pack(fill="x", padx=12, pady=(0, 4))

        def _pick_files() -> None:
            chosen = filedialog.askopenfilenames(title="选择要放入文件中转站的文件或照片")
            if chosen:
                self._on_hub_stage_files(list(chosen))

        tk.Button(hub_btns, text="添加文件/照片", bg="#2D313B", fg="#F9FAFB", relief="flat", command=_pick_files).pack(
            side="left", padx=(0, 5)
        )
        tk.Button(
            hub_btns,
            text="复制全部",
            bg="#2D313B",
            fg="#F9FAFB",
            relief="flat",
            command=lambda: self._on_hub_copy_all(bool(strip_var.get())),
        ).pack(side="left", padx=(0, 5))
        tk.Button(hub_btns, text="清空", bg="#2D313B", fg="#9CA3AF", relief="flat", command=self._on_hub_clear).pack(
            side="left"
        )
        tk.Checkbutton(
            hub_btns, text="去定位", variable=strip_var, bg="#181A1F", fg="#9CA3AF", selectcolor="#23262E"
        ).pack(side="right")

        ai_row = tk.Frame(root, bg="#181A1F")
        ai_row.pack(fill="x", padx=12, pady=(2, 10))
        hub_prompt = tk.Entry(ai_row, bg="#23262E", fg="#F9FAFB", insertbackground="#FF7246", relief="flat")
        hub_prompt.insert(0, "把中转站里的文件批量发到当前聊天窗口")
        hub_prompt.pack(side="left", fill="x", expand=True, ipady=4, padx=(0, 6))

        def _send_hub_to_ai() -> None:
            ids = [str(it.get("id")) for it in self._hub_items if it.get("id")]
            if not ids:
                return
            inst = hub_prompt.get().strip() or f"处理中转站里的 {len(ids)} 份文件"
            self._on_queue_add(inst, True, ids)

        tk.Button(ai_row, text="AI 执行", bg="#FF6233", fg="#FFFFFF", relief="flat", command=_send_hub_to_ai).pack(
            side="right"
        )

        phase_labels = {
            "idle": "待命中",
            "listening": "聆听中",
            "thinking": "规划中",
            "acting": "操控中",
            "speaking": "语音回复中",
            "waiting": "等待确认",
            "interrupted": "已打断",
            "error": "异常",
        }
        t0 = time.monotonic()

        def _tick() -> None:
            if self._stop.is_set():
                root.destroy()
                return
            while True:
                try:
                    kind, payload = self._inbox.get_nowait()
                except std_queue.Empty:
                    break
                if kind == "quit":
                    root.destroy()
                    return
                if kind == "aura":
                    phase, intensity = payload
                    self._aura.phase = str(phase)
                    self._aura.intensity = float(intensity)
                    status_lbl.config(text=f"Vivic Dive · {phase_labels.get(self._aura.phase, self._aura.phase)}")
                elif kind == "queue":
                    self._queue_items = list(payload)
                    queue_list.delete(0, "end")
                    for it in self._queue_items:
                        st = {"running": "▶", "queued": "•"}.get(it.get("status", ""), "·")
                        pri = "[插队] " if it.get("priority") == "urgent" else ""
                        queue_list.insert("end", f"{st} #{it.get('id')} {pri}{it.get('title', '')}")
                elif kind == "hub":
                    self._hub_items = list(payload)
                    hub_list.delete(0, "end")
                    for it in self._hub_items:
                        hub_list.insert("end", f"[{it.get('id')}] {it.get('title', '')} ({it.get('group', '默认')})")

            # Animate 4 screen-edge glow bars smoothly at ~20 Hz
            color, base_alpha, thick = compute_aura_visual(self._aura.phase, self._aura.intensity, self._aura.setting)
            if base_alpha <= 0.01 or thick <= 0:
                for win in edges.values():
                    if win.state() != "withdrawn":
                        win.withdraw()
            else:
                pulse = 0.85 + 0.15 * math.sin((time.monotonic() - t0) * 4.2)
                alpha = min(0.95, base_alpha * pulse)
                geoms = {
                    "top": f"{sw}x{thick}+0+0",
                    "bottom": f"{sw}x{thick}+0+{sh - thick}",
                    "left": f"{thick}x{sh}+0+0",
                    "right": f"{thick}x{sh}+{sw - thick}+0",
                }
                for side, win in edges.items():
                    win.configure(bg=color)
                    win.geometry(geoms[side])
                    win.attributes("-alpha", alpha)
                    if win.state() == "withdrawn":
                        win.deiconify()
                        if sys.platform == "win32":
                            _apply_win32_overlay_flags(win.winfo_id(), click_through=True, exclude_capture=True)

            root.after(50, _tick)

        root.after(50, _tick)
        root.protocol("WM_DELETE_WINDOW", self.stop)
        root.mainloop()


# ------------------------------------------------------------------ Async Windows Session Client
def build_windows_session_create(
    *,
    displays: list[dict[str, Any]],
    mode: str = "dry-run",
    drive_consent: bool = False,
    client_name: str = "VivicDive-Windows/0.3",
) -> dict[str, Any]:
    """Build a protocol-compliant `session.create` envelope for Windows.

    Defaults to `dry-run` with `drive_consent=False`; `mode="drive"` requires
    explicit user `drive_consent=True`.
    """
    if mode == "drive" and not drive_consent:
        raise ValueError("mode='drive' requires explicit drive_consent=True")
    norm_displays = []
    for d in displays:
        origin = d.get("origin")
        if origin is None:
            origin = [float(d.get("origin_x", 0.0)), float(d.get("origin_y", 0.0))]
        norm_displays.append(
            {
                "id": d["id"],
                "width_pt": float(d["width_pt"]),
                "height_pt": float(d["height_pt"]),
                "scale": float(d.get("scale", 1.0)),
                "origin": [float(origin[0]), float(origin[1])],
            }
        )
    modes = ["dry-run", "guide", "drive"] if drive_consent else ["dry-run", "guide"]
    return {
        "type": "session.create",
        "data": {
            "client": client_name,
            "platform": "windows",
            "displays": norm_displays,
            "mode": mode,
            "modes": modes,
            "drive_consent": bool(drive_consent),
            "input_backend": "sendinput",
            "capabilities": ["live", "voice.out", "aura", "hub", "queue"],
        },
    }


class WinSessionClient:
    """Connects Windows desktop capture, input, audio, glow, queue, and file hub to Vivic Dive Brain."""

    def __init__(
        self,
        brain_url: str = "ws://127.0.0.1:8765/v1/session",
        *,
        mode: str = "dry-run",
        drive_consent: bool = False,
        live_provider: str | None = "vivic:duplex-live-1",
        enable_live: bool = True,
        enable_ui: bool = True,
        aura_setting: str = "standard",
        fps: float = 2.0,
        hub_executor: WinHubExecutor | None = None,
    ) -> None:
        if mode == "drive" and not drive_consent:
            raise ValueError("WinSessionClient requires explicit drive_consent=True for mode='drive'")
        self.brain_url = brain_url
        self.mode = mode
        self.drive_consent = bool(drive_consent)
        self.live_provider = live_provider
        self.enable_live = enable_live
        self.enable_ui = enable_ui
        self.aura_setting = aura_setting
        self.fps = max(0.5, min(10.0, fps))
        self.hub_executor = hub_executor or WinHubExecutor()
        self.current_epoch = 0
        self.last_aura: tuple[str, float] = ("idle", 0.0)
        self.queue_items: list[dict[str, Any]] = []
        self.hub_items: list[dict[str, Any]] = []
        self._ws: Any = None
        self._loop: asyncio.AbstractEventLoop | None = None
        self._ui: WinVivicUI | None = None
        self._frame_seq = 0
        self._audio_seq = 0

    def _displays_payload(self) -> list[dict[str, Any]]:
        if sys.platform == "win32":
            from .capture.displays_win import list_displays

            return [
                {
                    "id": d.display_id,
                    "width_pt": d.width_pt,
                    "height_pt": d.height_pt,
                    "scale": d.scale,
                    "origin": [d.x, d.y],
                }
                for d in list_displays()
            ]
        return [{"id": 1, "width_pt": 1920.0, "height_pt": 1080.0, "scale": 1.0, "origin": [0.0, 0.0]}]

    async def send_event(self, event_type: str, data: dict[str, Any]) -> None:
        if self._ws is None:
            return
        await self._ws.send(json.dumps({"type": event_type, "ts": time.time(), "data": data}, ensure_ascii=False))

    def _submit_from_ui(self, event_type: str, data: dict[str, Any]) -> None:
        if self._loop and self._ws is not None:
            asyncio.run_coroutine_threadsafe(self.send_event(event_type, data), self._loop)

    async def handle_brain_message(self, raw: str | bytes) -> None:
        if isinstance(raw, bytes):
            if len(raw) >= MEDIA_HEADER.size and raw[0] == TAG_VOICE:
                self._play_voice_pcm(raw[MEDIA_HEADER.size :])
            return
        msg = json.loads(raw)
        kind = msg.get("type")
        data = msg.get("data") or {}
        if kind == "aura.state":
            phase = str(data.get("phase") or "idle")
            intensity = float(data.get("intensity") or 0.75)
            self.last_aura = (phase, intensity)
            if self._ui:
                self._ui.post_aura(phase, intensity)
        elif kind == "queue.updated":
            self.queue_items = list(data.get("items") or [])
            if self._ui:
                self._ui.post_queue(self.queue_items)
        elif kind == "hub.updated":
            self.hub_items = list(data.get("items") or [])
            if self._ui:
                self._ui.post_hub(self.hub_items)
        elif kind == "hub.action":
            if self.mode not in ("dry-run", "guide"):
                await asyncio.to_thread(self.hub_executor.perform, data)
        elif kind == "live.activity":
            if "epoch" in data and data["epoch"] is not None:
                self.current_epoch = max(self.current_epoch, int(data["epoch"]))
        elif kind == "computer.commands":
            cmds = data.get("cmds") or []
            epoch = data.get("epoch")
            if epoch is not None and int(epoch) < self.current_epoch:
                now = time.monotonic()
                await self.send_event(
                    "computer.command.results",
                    {
                        "results": [
                            {"cmd_id": str(c.get("cmd_id") or ""), "ok": False, "at": now, "error": "stale_epoch"}
                            for c in cmds
                        ]
                    },
                )
                return
            await self._execute_commands(cmds)

    async def _execute_commands(self, cmds: list[dict[str, Any]]) -> None:
        results = []
        now = time.monotonic()
        if self.mode == "dry-run":
            for cmd in cmds:
                results.append(
                    {
                        "cmd_id": str(cmd.get("cmd_id") or ""),
                        "ok": True,
                        "at": now,
                        "observed": {"via": "dry-run"},
                    }
                )
            await self.send_event("computer.command.results", {"results": results})
            return
        if self.mode == "guide":
            for cmd in cmds:
                line = str(cmd.get("line") or "").strip().lower()
                if line.startswith(("say ", "done", "ask ", "draw ")):
                    results.append(
                        {"cmd_id": str(cmd.get("cmd_id") or ""), "ok": True, "at": now, "observed": {"via": "noop"}}
                    )
                else:
                    results.append(
                        {"cmd_id": str(cmd.get("cmd_id") or ""), "ok": False, "at": now, "error": "guide_mode"}
                    )
            await self.send_event("computer.command.results", {"results": results})
            return
        if sys.platform == "win32":
            from .act.events import plan_command
            from .act.windows import WindowsPoster
            from .grammar import parse

            poster = WindowsPoster()
            for cmd in cmds:
                cmd_id = str(cmd.get("cmd_id") or "")
                line = str(cmd.get("line") or "")
                ok = True
                err = None
                try:
                    parsed = parse(line)
                    for ev in plan_command(parsed):
                        await asyncio.to_thread(poster.post, ev)
                except Exception as exc:
                    ok = False
                    err = str(exc)
                res: dict[str, Any] = {"cmd_id": cmd_id, "ok": ok, "at": time.monotonic()}
                if err is not None:
                    res["error"] = err
                else:
                    res["observed"] = {"via": "hid-events"}
                results.append(res)
        else:
            for cmd in cmds:
                results.append(
                    {"cmd_id": str(cmd.get("cmd_id") or ""), "ok": False, "at": now, "error": "windows_only"}
                )
        await self.send_event("computer.command.results", {"results": results})

    def _play_voice_pcm(self, pcm24k: bytes) -> None:
        # Non-blocking handoff to sounddevice playback thread
        q = getattr(self, "_audio_out_q", None)
        if q is not None and pcm24k:
            try:
                q.put_nowait(pcm24k)
            except std_queue.Full:
                pass

    async def _capture_loop(self) -> None:
        if sys.platform != "win32":
            return
        try:
            import mss
            from PIL import Image
        except Exception:
            return
        interval = 1.0 / self.fps

        def _grab_jpeg() -> bytes:
            with mss.mss() as sct:
                mon = sct.monitors[1]
                shot = sct.grab(mon)
                img = Image.frombytes("RGB", shot.size, shot.rgb)
                buf = io.BytesIO()
                img.save(buf, format="JPEG", quality=72)
                return buf.getvalue()

        while self._ws is not None:
            jpg = await asyncio.to_thread(_grab_jpeg)
            self._frame_seq += 1
            pkt = MEDIA_HEADER.pack(TAG_FRAME, time.time(), self._frame_seq) + jpg
            await self._ws.send(pkt)
            await asyncio.sleep(interval)

    async def run(self) -> None:
        import websockets

        self._loop = asyncio.get_running_loop()
        if self.enable_ui:
            self._ui = WinVivicUI(
                on_queue_add=lambda title, urgent, hub_ids: self._submit_from_ui(
                    "queue.add",
                    {
                        "title": title,
                        "priority": "urgent" if urgent else "normal",
                        "insert_front": urgent,
                        "hub_item_ids": hub_ids,
                    },
                ),
                on_queue_cancel=lambda tid, all_: self._submit_from_ui(
                    "queue.cancel",
                    {"all": True, "include_active": True} if all_ else {"task_id": tid},
                ),
                on_queue_promote=lambda tid: self._submit_from_ui("queue.promote", {"task_id": tid}),
                on_hub_stage_files=lambda paths: self._submit_from_ui(
                    "hub.sync",
                    {"action": "stage", "items": [{"kind": "file", "path": p} for p in paths]},
                ),
                on_hub_clear=lambda: self._submit_from_ui("hub.sync", {"action": "clear"}),
                on_hub_copy_all=lambda strip: self.hub_executor.perform(
                    {
                        "action": "copy_files",
                        "paths": [it.get("path") for it in self.hub_items if it.get("path")],
                        "strip_exif": strip,
                    }
                ),
                aura_setting=self.aura_setting,
            )
            self._ui.start()

        # Optional full-duplex audio stream on Windows (`sounddevice`):
        # Mic captures at 24 kHz PCM16 matching macOS MicStreamer & agent.py's 24k->16k resampler.
        mic_stream = None
        audio_stop = threading.Event()
        self._audio_out_q: std_queue.Queue[bytes] | None = None
        try:
            import sounddevice as sd

            self._out_stream = sd.RawOutputStream(samplerate=24000, channels=1, dtype="int16")
            self._out_stream.start()
            self._audio_out_q = std_queue.Queue(maxsize=128)

            def _audio_writer() -> None:
                while not audio_stop.is_set():
                    try:
                        chunk = self._audio_out_q.get(timeout=0.1)
                    except std_queue.Empty:
                        continue
                    try:
                        self._out_stream.write(chunk)
                    except Exception:
                        pass

            threading.Thread(target=_audio_writer, name="vivicdive-win-audio", daemon=True).start()
            if self.enable_live:

                def _mic_cb(indata, _frames, _time_info, _status) -> None:
                    if self._ws is None or self._loop is None:
                        return
                    self._audio_seq += 1
                    pkt = MEDIA_HEADER.pack(TAG_AUDIO, time.time(), self._audio_seq) + bytes(indata)
                    asyncio.run_coroutine_threadsafe(self._ws.send(pkt), self._loop)

                mic_stream = sd.RawInputStream(
                    samplerate=24000, channels=1, dtype="int16", blocksize=480, callback=_mic_cb
                )
                mic_stream.start()
        except Exception:
            self._out_stream = None
            self._audio_out_q = None

        from .config import check_base_url

        check_base_url("brain", self.brain_url)
        try:
            async with websockets.connect(self.brain_url, max_size=20 * 1024 * 1024) as ws:
                self._ws = ws
                await ws.send(
                    json.dumps(
                        build_windows_session_create(
                            displays=self._displays_payload(),
                            mode=self.mode,
                            drive_consent=self.drive_consent,
                        ),
                        ensure_ascii=False,
                    )
                )
                await self.send_event("hub.sync", {"action": "list"})
                if self.enable_live:
                    await self.send_event("live.start", {"provider": self.live_provider, "speak": True})

                cap_task = asyncio.create_task(self._capture_loop())
                try:
                    async for raw in ws:
                        await self.handle_brain_message(raw)
                finally:
                    cap_task.cancel()
        finally:
            self._ws = None
            audio_stop.set()
            if mic_stream is not None:
                mic_stream.stop()
                mic_stream.close()
            if getattr(self, "_out_stream", None) is not None:
                self._out_stream.stop()
                self._out_stream.close()
            if self._ui is not None:
                self._ui.stop()
