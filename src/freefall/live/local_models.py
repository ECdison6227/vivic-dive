"""Verified single-file manifest and multi-mirror downloader for local
always-on voice models (`sherpa-onnx` + Silero VAD + SenseVoice / Qwen3-ASR).

Every file is pinned by exact byte size and SHA-256 digest inside the signed
application binary, so fetching through a domestic mirror never lowers
integrity. Single files only (no archive extraction) to prevent path-traversal
and keep resumable partial downloads simple and safe.

Attribution:
- Silero VAD: MIT License (snakers4 / onnx-community)
- SenseVoice-Small: FunASR MODEL_LICENSE (FunAudioLLM, commercial use permitted
  with attribution)
- Qwen3-ASR-0.6B: Apache-2.0 License (Alibaba Qwen, ONNX export via k2-fsa)
"""

from __future__ import annotations

import hashlib
import os
import shutil
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

import httpx

from ..audio.local_speech import models_root

DEFAULT_MIRRORS: tuple[str, ...] = (
    "https://hf-mirror.com",
    "https://huggingface.co",
)


@dataclass(frozen=True)
class ModelFile:
    remote_path: str
    local_rel: str
    size: int
    sha256: str


@dataclass(frozen=True)
class ModelPack:
    key: str
    label: str
    folder: str
    repo: str
    license_name: str
    files: tuple[ModelFile, ...]

    @property
    def total_bytes(self) -> int:
        return sum(f.size for f in self.files)


VAD_PACK = ModelPack(
    key="silero-vad",
    label="Silero VAD",
    folder="silero-vad",
    repo="onnx-community/silero-vad",
    license_name="MIT",
    files=(
        ModelFile(
            remote_path="onnx/model.onnx",
            local_rel="silero_vad.onnx",
            size=2_243_022,
            sha256="a4a068cd6cf1ea8355b84327595838ca748ec29a25bc91fc82e6c299ccdc5808",
        ),
    ),
)

ASR_PACKS: dict[str, ModelPack] = {
    "sensevoice": ModelPack(
        key="sensevoice",
        label="SenseVoice-Small (轻快省内存 · 约 240 MB)",
        folder="sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17",
        repo="csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17",
        license_name="FunASR MODEL_LICENSE (FunAudioLLM, commercial use permitted with attribution)",
        files=(
            ModelFile(
                remote_path="model.int8.onnx",
                local_rel="model.int8.onnx",
                size=239_233_841,
                sha256="c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51",
            ),
            ModelFile(
                remote_path="tokens.txt",
                local_rel="tokens.txt",
                size=315_894,
                sha256="f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc",
            ),
        ),
    ),
    "qwen3-asr": ModelPack(
        key="qwen3-asr",
        label="Qwen3-ASR-0.6B (高精度中英混读 · 约 940 MB)",
        folder="sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25",
        repo="csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25",
        license_name="Apache-2.0 (Alibaba Qwen)",
        files=(
            ModelFile(
                remote_path="conv_frontend.onnx",
                local_rel="conv_frontend.onnx",
                size=44_148_281,
                sha256="d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e",
            ),
            ModelFile(
                remote_path="encoder.int8.onnx",
                local_rel="encoder.int8.onnx",
                size=182_491_662,
                sha256="60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9",
            ),
            ModelFile(
                remote_path="decoder.int8.onnx",
                local_rel="decoder.int8.onnx",
                size=755_914_231,
                sha256="4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771",
            ),
            ModelFile(
                remote_path="tokenizer/merges.txt",
                local_rel="tokenizer/merges.txt",
                size=1_671_853,
                sha256="8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5",
            ),
            ModelFile(
                remote_path="tokenizer/tokenizer_config.json",
                local_rel="tokenizer/tokenizer_config.json",
                size=12_487,
                sha256="4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c",
            ),
            ModelFile(
                remote_path="tokenizer/vocab.json",
                local_rel="tokenizer/vocab.json",
                size=2_776_833,
                sha256="ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
            ),
        ),
    ),
}

_ALIASES = {
    "": "",
    "auto": "",
    "default": "",
    "sensevoice": "sensevoice",
    "sense-voice": "sensevoice",
    "sensevoice-small": "sensevoice",
    "fast": "sensevoice",
    "lite": "sensevoice",
    "qwen3": "qwen3-asr",
    "qwen3-asr": "qwen3-asr",
    "qwen3-asr-0.6b": "qwen3-asr",
    "accurate": "qwen3-asr",
    "hq": "qwen3-asr",
}


class ModelDownloadError(RuntimeError):
    """Plain-language error when downloading or verifying a local voice model."""


def total_memory_gb() -> float:
    """Physical RAM in GiB (0.0 when unavailable)."""
    try:
        pages = os.sysconf("SC_PHYS_PAGES")
        page_size = os.sysconf("SC_PAGE_SIZE")
        if pages > 0 and page_size > 0:
            return (pages * page_size) / (1024**3)
    except (ValueError, OSError, AttributeError):
        pass
    return 0.0


def default_asr_key() -> str:
    """Pick Qwen3-ASR on >=14 GiB Macs for top bilingual accuracy, SenseVoice on 8 GiB Macs."""
    env_override = (os.environ.get("FREEFALL_LOCAL_ASR") or "").strip().lower()
    if env_override in _ALIASES and _ALIASES[env_override]:
        return _ALIASES[env_override]
    ram = total_memory_gb()
    return "qwen3-asr" if ram >= 14.0 else "sensevoice"


def resolve_asr_key(raw: str | None) -> str:
    norm = (raw or "").strip().lower()
    mapped = _ALIASES.get(norm)
    if mapped is None:
        raise ValueError(f"unknown local ASR model {raw!r}; choose 'auto', 'sensevoice', or 'qwen3-asr'")
    return mapped or default_asr_key()


def pack_dir(pack: ModelPack, root: Path | None = None) -> Path:
    return (root or models_root()) / pack.folder


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def file_ready(pack: ModelPack, mf: ModelFile, root: Path | None = None, *, verify_hash: bool = False) -> bool:
    p = pack_dir(pack, root) / mf.local_rel
    if not p.is_file():
        return False
    try:
        if p.stat().st_size != mf.size:
            return False
    except OSError:
        return False
    return _sha256_file(p) == mf.sha256 if verify_hash else True


def pack_installed(pack: ModelPack, root: Path | None = None, *, verify_hash: bool = False) -> bool:
    return all(file_ready(pack, mf, root, verify_hash=verify_hash) for mf in pack.files)


def is_installed(asr_key: str | None = None, root: Path | None = None) -> bool:
    key = resolve_asr_key(asr_key)
    return pack_installed(VAD_PACK, root) and pack_installed(ASR_PACKS[key], root)


def candidate_mirrors() -> list[str]:
    out: list[str] = []
    for var in ("FREEFALL_MODEL_MIRROR", "HF_ENDPOINT"):
        val = (os.environ.get(var) or "").strip().rstrip("/")
        if val.startswith("https://") and val not in out:
            out.append(val)
    for m in DEFAULT_MIRRORS:
        if m not in out:
            out.append(m)
    return out


def _download_one(
    pack: ModelPack,
    mf: ModelFile,
    dest: Path,
    mirrors: list[str],
    on_bytes: Callable[[int], None],
    cancel: threading.Event | None,
) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_name(dest.name + ".part")
    # If an interrupted .part is already larger than expected, restart cleanly.
    if part.exists() and part.stat().st_size > mf.size:
        part.unlink(missing_ok=True)
    last_err = "unknown error"
    for base in mirrors:
        if cancel is not None and cancel.is_set():
            raise ModelDownloadError("已取消语音模型下载")
        url = f"{base}/{pack.repo}/resolve/main/{mf.remote_path}"
        existing = part.stat().st_size if part.is_file() else 0
        headers = {"Range": f"bytes={existing}-"} if 0 < existing < mf.size else {}
        try:
            with httpx.Client(follow_redirects=True, timeout=httpx.Timeout(30.0, read=60.0)) as client:
                with client.stream("GET", url, headers=headers) as resp:
                    if resp.status_code not in (200, 206):
                        last_err = f"HTTP {resp.status_code}"
                        continue
                    mode = "ab" if resp.status_code == 206 and existing > 0 else "wb"
                    if mode == "wb" and existing > 0:
                        existing = 0
                    with part.open(mode) as fh:
                        for chunk in resp.iter_bytes(chunk_size=1 << 18):
                            if cancel is not None and cancel.is_set():
                                raise ModelDownloadError("已取消语音模型下载")
                            if chunk:
                                fh.write(chunk)
                                on_bytes(len(chunk))
            if part.stat().st_size != mf.size:
                part.unlink(missing_ok=True)
                last_err = f"size mismatch ({mf.local_rel})"
                continue
            digest = _sha256_file(part)
            if digest != mf.sha256:
                part.unlink(missing_ok=True)
                last_err = f"sha256 mismatch ({mf.local_rel})"
                continue
            os.replace(part, dest)
            return
        except ModelDownloadError:
            raise
        except Exception as exc:
            last_err = type(exc).__name__
    raise ModelDownloadError(f"下载本地语音模型失败（{mf.local_rel}：{last_err}），请检查网络后重试")


def ensure_downloaded(
    asr_key: str | None = None,
    *,
    root: Path | None = None,
    progress_cb: Callable[[int, int, str], None] | None = None,
    cancel: threading.Event | None = None,
) -> tuple[Path, Path]:
    """Ensure Silero VAD and the requested ASR pack are present and SHA-256 verified.

    Returns `(vad_onnx_path, asr_pack_dir)`.
    """
    key = resolve_asr_key(asr_key)
    asr_pack = ASR_PACKS[key]
    base_root = root or models_root()
    base_root.mkdir(parents=True, exist_ok=True)

    missing: list[tuple[ModelPack, ModelFile]] = []
    already = 0
    for pack in (VAD_PACK, asr_pack):
        for mf in pack.files:
            if file_ready(pack, mf, base_root):
                already += mf.size
            else:
                missing.append((pack, mf))

    total = VAD_PACK.total_bytes + asr_pack.total_bytes
    if missing:
        need = sum(mf.size for _, mf in missing)
        free = shutil.disk_usage(base_root).free
        if free < int(need * 1.15):
            need_mb = max(1, need // (1024 * 1024))
            raise ModelDownloadError(f"磁盘可用空间不足（下载语音模型需约 {need_mb} MB）")

        done = already
        last_emit = 0.0
        mirrors = candidate_mirrors()

        def bump(n: int) -> None:
            nonlocal done, last_emit
            done += n
            now = time.monotonic()
            if progress_cb is not None and (now - last_emit >= 0.4 or done >= total):
                last_emit = now
                progress_cb(min(done, total), total, asr_pack.key)

        if progress_cb is not None:
            progress_cb(done, total, asr_pack.key)
        for pack, mf in missing:
            dest = pack_dir(pack, base_root) / mf.local_rel
            _download_one(pack, mf, dest, mirrors, bump, cancel)
        if progress_cb is not None:
            progress_cb(total, total, asr_pack.key)

    return pack_dir(VAD_PACK, base_root) / "silero_vad.onnx", pack_dir(asr_pack, base_root)
