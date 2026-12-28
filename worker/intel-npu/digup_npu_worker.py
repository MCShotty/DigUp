"""DigUp Intel NPU / Intel GPU embedding worker: EmbeddingGemma 2 on native OpenVINO.

Runs EmbeddingGemma 2 (text, images, and audio) directly on Intel Core Ultra NPUs
(Meteor Lake, Arrow Lake, Lunar Lake, Panther Lake, Wildcat Lake) and Intel GPUs
(UHD, Iris Xe, Arc iGPU/dGPU) on Windows and Linux using static-shape ONNX graphs
and OpenVINO's native model cache.

Protocol: one JSON object per line on stdin, one JSON reply per line on stdout.
Logs go to stderr. Matches `worker/digup_worker.py` and `Sources/DigUpKit/Worker.swift`:

  Ready:  {"ready": true, "info": {...}}
  Ops:    {"id": 1, "op": "info"}
          {"id": 2, "op": "text",  "inputs": ["task: search result | query: cat", ...]}
          {"id": 3, "op": "image", "inputs": ["/tmp/a.jpg", ...], "budget": 140}
          {"id": 4, "op": "audio", "inputs": ["/tmp/a.wav", ...]}
          {"id": 5, "op": "quit"}
  Reply:  {"id": 2, "ok": true, "dim": 768, "count": N,
           "vectors": "<base64 float32 LE, N x dim>", "errors": [...]}

Also supports `--probe` (optionally with `--device NPU|GPU|AUTO`) to check OpenVINO
Intel NPU and Intel GPU availability without loading a model.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import errno
import gc
import hashlib
import json
import math
import os
import platform
import re
import shutil
import signal
import struct
import sys
import threading
import time
from collections import OrderedDict
from pathlib import Path
from typing import TYPE_CHECKING, Any, Iterator

if TYPE_CHECKING:
    import numpy as np

os.environ.setdefault("OPENVINO_TELEMETRY_OPT_OUT", "1")

DIM = 768
SUPPORTED_VISION_BUDGETS = (70, 140)
QUERY_LEN = 32
DOC_LEN = 256
TEXT_MAX_TOKENS = 2048
TEXT_MAX_WINDOWS = 8
TEXT_PREFIX_MAX_TOKENS = 48
TEXT_WINDOW_OVERLAP = 32
_DOC_PREFIX_START = "title: "
_DOC_PREFIX_SEP = " | text: "
IMAGE_LEN = {70: 80, 140: 144}
AUDIO_LEN = 256

# Non-Intel / software OpenCL ICD tokens rejected when resolving an OpenVINO Intel GPU.
_NON_INTEL_GPU_TOKENS = (
    "nvidia",
    "amd",
    "radeon",
    "geforce",
    "microsoft basic",
    "llvmpipe",
    "swiftshader",
    "dozen",
)

# Vision preprocessing constants (Gemma4ImageProcessor).
VISION_PATCH = 16
VISION_POOL = 3
VISION_SIDE = VISION_PATCH * VISION_POOL  # 48
VISION_PATCH_DIM = VISION_PATCH * VISION_PATCH * 3  # 768

# Audio preprocessing constants (Gemma4AudioFeatureExtractor, 10 s static graph).
AUDIO_SAMPLE_RATE = 16_000
AUDIO_WINDOW_SECONDS = 10
AUDIO_WINDOW_SAMPLES = AUDIO_WINDOW_SECONDS * AUDIO_SAMPLE_RATE  # 160,000
AUDIO_MAX_WINDOWS = 3  # 30 s cap, matching DigUp's audio window length
AUDIO_FRAMES = 999
AUDIO_MELS = 128
AUDIO_FRAME_LEN = 320
AUDIO_HOP_LEN = 160
AUDIO_FFT_LEN = 512
AUDIO_BINS = AUDIO_FFT_LEN // 2 + 1  # 257
AUDIO_MEL_FLOOR = 0.001
AUDIO_MAX_HZ = 8000.0

# Defensive limits for audio/text preprocessing and L2 normalization.
MAX_TEXT_CHARS = 32_768
TOKENIZE_MAX_CHARS = 8_192
MAX_WAV_READ_BYTES = 64 * 1024 * 1024  # 64 MiB raw PCM/float read cap per WAV
MAX_WAV_SAMPLE_RATE = 384_000
MAX_WAV_CHANNELS = 64
MAX_WAV_CHUNKS = 1024
_MIN_NORM = 1e-30

# WAVE_FORMAT_EXTENSIBLE subformat GUIDs (Microsoft KSDATAFORMAT_SUBTYPE_*).
_KSDATAFORMAT_SUBTYPE_PCM = b"\x01\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71"
_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = b"\x03\x00\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71"

# Bounded stage cache policy: pin query graph for instant searches, LRU-evict non-pinned stages.
PINNED_STAGES = frozenset({"text_q32"})
DEFAULT_MAX_NON_PINNED_STAGES = 2

# Expected fixed-shape input ports for pre-allocated InferRequest tensor views.
_STAGE_INPUT_SPECS: dict[str, dict[str, tuple[tuple[int, ...], str]]] = {
    "text_q32": {
        "input_ids": ((1, QUERY_LEN), "int64"),
        "attention_mask": ((1, QUERY_LEN), "int64"),
    },
    "text_d256": {
        "input_ids": ((1, DOC_LEN), "int64"),
        "attention_mask": ((1, DOC_LEN), "int64"),
    },
    "vision_70": {
        "pixel_values": ((1, 70 * VISION_POOL * VISION_POOL, VISION_PATCH_DIM), "float32"),
        "pixel_position_ids": ((1, 70 * VISION_POOL * VISION_POOL, 2), "int64"),
    },
    "vision_140": {
        "pixel_values": ((1, 140 * VISION_POOL * VISION_POOL, VISION_PATCH_DIM), "float32"),
        "pixel_position_ids": ((1, 140 * VISION_POOL * VISION_POOL, 2), "int64"),
    },
    "image_text_70": {
        "input_ids": ((1, IMAGE_LEN[70]), "int64"),
        "attention_mask": ((1, IMAGE_LEN[70]), "int64"),
    },
    "image_text_140": {
        "input_ids": ((1, IMAGE_LEN[140]), "int64"),
        "attention_mask": ((1, IMAGE_LEN[140]), "int64"),
    },
    "audio_10s": {
        "input_features": ((1, AUDIO_FRAMES, AUDIO_MELS), "float32"),
        "input_features_mask": ((1, AUDIO_FRAMES), "bool"),
    },
    "audio_text_250": {
        "input_ids": ((1, AUDIO_LEN), "int64"),
        "attention_mask": ((1, AUDIO_LEN), "int64"),
    },
}

# Model provenance & index fingerprint tags (must stay aligned with ModelFiles.IntelNPU in Swift).
TEXT_REVISION = "1e53edbfc9581825c13a0e057e098418dbab5196"
VISION_REVISION = "16414206c27ee4bc435a7c03467155063fee1d9f"
AUDIO_REVISION = "c6d60dee133087e72c58a9ac802ad7ef430e30cf"
MODEL_REVISION = hashlib.sha256(
    f"{TEXT_REVISION}:{VISION_REVISION}:{AUDIO_REVISION}".encode("ascii")
).hexdigest()
RUNTIME_TAG = "openvino-intel-npu-v2"
DTYPE_TAG = "ov-int8+fp32"

REQUIRED_TEXT_FILES = (
    "tokenizer.json",
    "model.onnx_data",
    "model_text_q32.onnx",
    "model_text_d256.onnx",
)

REQUIRED_MULTIMODAL_FILES = (
    "model_image_70.onnx",
    "model_image_140.onnx",
    "model_audio_250.onnx",
    "vision_encoder.onnx_data",
    "vision_encoder_static_70.onnx",
    "vision_encoder_static_140.onnx",
    "audio_encoder_static_10s_int8.onnx_data",
    "audio_encoder_static_10s_int8.onnx",
)

# Default Gemma 4 / EmbeddingGemma 2 special token IDs (looked up from tokenizer.json first).
DEFAULT_SPECIAL_IDS = {
    "<bos>": 2,
    "<eos>": 1,
    "<pad>": 0,
    "<|image>": 255999,
    "<|image|>": 258880,
    "<image|>": 258882,
    "<|audio>": 256000,
    "<|audio|>": 258881,
    "<audio|>": 258883,
}

_NP_MODULE: Any = None
_PROTOCOL_OUT: Any = None
_AUDIO_TABLES_CACHE: tuple[Any, Any] | None = None
_AUDIO_TABLES_F64_CACHE: tuple[Any, Any] | None = None
_RESAMPLE_KERNEL_CACHE: dict[tuple[int, int], Any] = {}
_VISION_POSITIONS_CACHE: dict[tuple[int, int, int], Any] = {}
_SURROGATE_RE = re.compile(r"[\ud800-\udfff]")
_WS_SPACES_RE = re.compile(r"[ \t]{4,}")
_WS_NEWLINES_RE = re.compile(r"\n{4,}")
_SPECIAL_LITERAL_RE = re.compile(
    "|".join(re.escape(tok) for tok in sorted(DEFAULT_SPECIAL_IDS.keys(), key=len, reverse=True))
)


def _np() -> Any:
    """Lazily import numpy so `--probe` can report clean JSON if numpy is missing or broken."""
    global _NP_MODULE
    if _NP_MODULE is None:
        import numpy as _numpy

        _NP_MODULE = _numpy
    return _NP_MODULE


def configure_stdio() -> None:
    """Force UTF-8 and LF newlines on stdio streams (Windows `-I` mode defaults pipes to cp1252/CRLF)."""
    for name, errors, newline in (
        ("stdin", "replace", "\n"),
        ("stdout", "strict", "\n"),
        ("stderr", "replace", "\n"),
    ):
        stream = getattr(sys, name, None)
        if stream is not None and hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors=errors, newline=newline)
            except Exception:
                pass


def isolate_protocol_stdout() -> Any:
    """Duplicate fd 1 to a private protocol pipe and redirect fd 1 -> fd 2 (stderr).

    Called before loading OpenVINO so C/C++ stdout chatter from OpenVINO or Level Zero
    drivers goes to stderr and can never corrupt the JSON-lines protocol on stdout.
    """
    global _PROTOCOL_OUT
    if _PROTOCOL_OUT is not None:
        return _PROTOCOL_OUT
    try:
        sys.stdout.flush()
    except Exception:
        pass
    try:
        orig_fd = sys.stdout.fileno()
    except Exception:
        # In-process mocks (e.g. io.StringIO in unit tests) have no OS file descriptor.
        return sys.stdout

    saved_fd = os.dup(orig_fd)
    try:
        os.set_inheritable(saved_fd, False)
    except Exception:
        pass

    devnull_fd: int | None = None
    try:
        try:
            target_fd = sys.stderr.fileno()
        except Exception:
            devnull_fd = os.open(os.devnull, os.O_WRONLY)
            target_fd = devnull_fd
        os.dup2(target_fd, orig_fd)
        if os.name == "nt":
            try:
                import ctypes
                import msvcrt

                os_handle = msvcrt.get_osfhandle(orig_fd)
                set_std_handle = ctypes.windll.kernel32.SetStdHandle
                set_std_handle.argtypes = [ctypes.c_int32, ctypes.c_void_p]
                set_std_handle.restype = ctypes.c_int
                handle_arg = ctypes.c_void_p(os_handle) if isinstance(os_handle, int) else os_handle
                set_std_handle(-11, handle_arg)
            except Exception:
                pass
    except Exception:
        os.close(saved_fd)
        raise
    finally:
        if devnull_fd is not None:
            try:
                os.close(devnull_fd)
            except OSError:
                pass

    stream = os.fdopen(saved_fd, "w", encoding="utf-8", errors="strict", newline="\n", buffering=1)
    _PROTOCOL_OUT = stream
    return stream


def _close_protocol_stdout() -> None:
    """Flush and close the duplicated protocol stdout stream if open."""
    global _PROTOCOL_OUT
    stream = _PROTOCOL_OUT
    _PROTOCOL_OUT = None
    if stream is not None:
        try:
            stream.flush()
        except Exception:
            pass
        try:
            stream.close()
        except Exception:
            pass


def _protocol_stream() -> Any:
    return _PROTOCOL_OUT if _PROTOCOL_OUT is not None else sys.stdout


def _is_broken_pipe(exc: BaseException, *, allow_einval: bool = True) -> bool:
    if isinstance(exc, BrokenPipeError):
        return True
    if isinstance(exc, OSError):
        if exc.errno in (errno.EPIPE, errno.ESHUTDOWN):
            return True
        if allow_einval and exc.errno == errno.EINVAL:
            return True
        if getattr(exc, "winerror", None) in (109, 232):
            return True
    return False


def _install_signal_handlers() -> None:
    """Convert SIGTERM/SIGINT into SystemExit(0) so `finally: embedder.close()` runs cleanly."""

    def _handle_shutdown(signum: int, _frame: Any) -> None:
        try:
            os.write(
                2,
                f"[intel-npu worker] received signal {signum}; shutting down\n".encode("ascii", "replace"),
            )
        except OSError:
            pass
        raise SystemExit(0)

    for sig_name in ("SIGTERM", "SIGINT"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                signal.signal(sig, _handle_shutdown)
            except (ValueError, OSError):
                pass


def sanitize_text(text: Any, max_chars: int | None = None) -> str:
    """Coerce input to a valid UTF-8 str so Rust `tokenizers` never fails on lone surrogates or non-str values."""
    if text is None:
        return ""
    if not isinstance(text, str):
        text = str(text)
    if max_chars is not None and len(text) > max_chars:
        pre_limit = max_chars * 8
        if len(text) > pre_limit:
            text = text.lstrip()
            if len(text) > pre_limit:
                text = text[:pre_limit]
        text = _WS_SPACES_RE.sub("    ", text)
        text = _WS_NEWLINES_RE.sub("\n\n\n", text)
        if len(text) > max_chars:
            text = text[:max_chars]
    if not text.isascii() and _SURROGATE_RE.search(text):
        text = _SURROGATE_RE.sub("\ufffd", text)
    return text


def _reject_json_constant(token: str) -> Any:
    raise ValueError(f"invalid JSON constant: {token}")


def _sanitize_req_id(value: Any) -> int | str | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, str):
        return sanitize_text(value)
    return None


def _sanitize_json_value(value: Any) -> Any:
    if isinstance(value, str):
        if not value.isascii() and _SURROGATE_RE.search(value):
            return _SURROGATE_RE.sub("\ufffd", value)
        return value
    if isinstance(value, dict):
        return {_sanitize_json_value(k): _sanitize_json_value(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_sanitize_json_value(v) for v in value]
    if isinstance(value, tuple):
        return [_sanitize_json_value(v) for v in value]
    return value


def _format_error(error: BaseException, max_len: int = 300) -> str:
    return sanitize_text(f"{type(error).__name__}: {error}")[:max_len]


def _is_cpu_device(device: str) -> bool:
    dev = device.strip().upper()
    return dev == "CPU" or dev.startswith("CPU.")


def _is_npu_device(device: str) -> bool:
    dev = device.strip().upper()
    return dev == "NPU" or dev.startswith("NPU.")


def _is_gpu_device(device: str) -> bool:
    dev = device.strip().upper()
    return dev == "GPU" or dev.startswith("GPU.")


def _safe_int(value: Any) -> int | None:
    if value is None or isinstance(value, bool):
        return None
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def _safe_str_list(value: Any) -> list[str] | None:
    if isinstance(value, (list, tuple, set)):
        return [str(item) for item in value]
    return None


def _normalize_device_type(value: Any) -> str | None:
    if value is None:
        return None
    raw = getattr(value, "name", None)
    text = str(raw if raw is not None else value).strip().upper()
    if "." in text:
        text = text.rsplit(".", 1)[-1]
    if text in ("DISCRETE", "INTEGRATED"):
        return text
    return None


def _get_supported_properties(core: Any, device: str) -> dict[str, str]:
    """Return `{property_name: mutability}` (e.g. 'RO', 'RW', 'WO') from OpenVINO SUPPORTED_PROPERTIES."""
    try:
        raw = core.get_property(device, "SUPPORTED_PROPERTIES")
    except Exception:
        return {}
    if isinstance(raw, dict):
        out: dict[str, str] = {}
        for k, v in raw.items():
            mut_raw = getattr(v, "name", None)
            mut = str(mut_raw if mut_raw is not None else (v if v is not None else "")).strip().upper()
            if "." in mut:
                mut = mut.rsplit(".", 1)[-1]
            out[str(k)] = mut
        return out
    if isinstance(raw, (list, tuple, set)):
        return {str(k): "RW" for k in raw}
    return {}


def _is_writable_property(supported: dict[str, str] | set[str], name: str) -> bool:
    """Return True if `name` is advertised by OpenVINO and not marked read-only ('RO')."""
    if isinstance(supported, dict):
        mut = supported.get(name)
        if mut is None:
            return False
        return str(mut).strip().upper() != "RO"
    return name in supported


def _read_device_type(
    core: Any,
    device: str,
    supported: dict[str, str],
    full_name: str | None = None,
) -> str | None:
    if not supported or "DEVICE_TYPE" in supported:
        try:
            val = _normalize_device_type(core.get_property(device, "DEVICE_TYPE"))
            if val is not None:
                return val
        except Exception:
            pass
    if full_name:
        low = full_name.lower()
        if "(dgpu)" in low:
            return "DISCRETE"
        if "(igpu)" in low:
            return "INTEGRATED"
    return None


def _read_gpu_total_mem_bytes(core: Any, device: str, supported: dict[str, str]) -> int | None:
    if "GPU_DEVICE_TOTAL_MEM_SIZE" in supported:
        try:
            return _safe_int(core.get_property(device, "GPU_DEVICE_TOTAL_MEM_SIZE"))
        except Exception:
            return None
    if not supported and _is_gpu_device(device):
        try:
            val = core.get_property(device, "GPU_DEVICE_TOTAL_MEM_SIZE")
            if isinstance(val, int) and not isinstance(val, bool):
                return val
        except Exception:
            pass
    return None


def _process_rss_bytes() -> int | None:
    """Best-effort current process resident set size in bytes."""
    try:
        if sys.platform.startswith("linux"):
            parts = Path("/proc/self/statm").read_text(encoding="ascii").split()
            if len(parts) >= 2:
                return int(parts[1]) * int(os.sysconf("SC_PAGE_SIZE"))
        elif os.name == "nt":
            import ctypes

            class _PROCESS_MEMORY_COUNTERS(ctypes.Structure):
                _fields_ = [
                    ("cb", ctypes.c_uint32),
                    ("PageFaultCount", ctypes.c_uint32),
                    ("PeakWorkingSetSize", ctypes.c_size_t),
                    ("WorkingSetSize", ctypes.c_size_t),
                    ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                    ("PagefileUsage", ctypes.c_size_t),
                    ("PeakPagefileUsage", ctypes.c_size_t),
                ]

            counters = _PROCESS_MEMORY_COUNTERS()
            counters.cb = ctypes.sizeof(counters)
            get_current_process = ctypes.windll.kernel32.GetCurrentProcess
            get_current_process.argtypes = []
            get_current_process.restype = ctypes.c_void_p
            get_process_memory_info = ctypes.windll.psapi.GetProcessMemoryInfo
            get_process_memory_info.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32]
            get_process_memory_info.restype = ctypes.c_int
            handle = get_current_process()
            if get_process_memory_info(handle, ctypes.byref(counters), counters.cb):
                return int(counters.WorkingSetSize)
        else:
            import resource

            ru_maxrss = int(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)
            return ru_maxrss if sys.platform == "darwin" else ru_maxrss * 1024
    except Exception:
        return None
    return None


def log(*parts: Any) -> None:
    try:
        print("[intel-npu worker]", *parts, file=sys.stderr, flush=True)
    except OSError:
        pass


def reply(message: dict[str, Any]) -> None:
    clean_message = _sanitize_json_value(message)
    payload = json.dumps(clean_message, separators=(",", ":"), allow_nan=False) + "\n"
    stream = _protocol_stream()
    stream.write(payload)
    stream.flush()


def _safe_reply(message: dict[str, Any]) -> bool:
    """Write a JSON reply; return False if the parent pipe closed instead of crashing."""
    try:
        reply(message)
        return True
    except OSError as exc:
        if _is_broken_pipe(exc):
            if message.get("ready") is not None or exc.errno == errno.EINVAL:
                log(
                    f"protocol write closed ({type(exc).__name__} errno={exc.errno} "
                    f"winerror={getattr(exc, 'winerror', None)}): {exc}"
                )
            return False
        raise


def clamp_vision_budget(budget: int | None) -> int:
    """Map DigUp's vision budgets (70/140/280/560/1120) to static NPU budgets (70/140)."""
    if budget is None:
        return 140
    if isinstance(budget, bool) or not isinstance(budget, int):
        raise ValueError(f"vision budget must be a positive integer or None, got {budget!r}")
    if budget <= 0:
        raise ValueError(f"vision budget must be positive, got {budget}")
    if budget <= 70:
        return 70
    return 140


def _l2_normalize(vector: Any) -> np.ndarray:
    """L2-normalize a vector in float64 (overflow/underflow-safe) and reject non-finite or zero norms."""
    np = _np()
    arr64 = np.asarray(vector, dtype=np.float64).reshape(-1)
    if arr64.size == 0:
        raise ValueError("cannot L2-normalize an empty vector")
    if not np.all(np.isfinite(arr64)):
        raise ValueError("embedding contains non-finite values (NaN or Inf)")
    max_abs = float(np.max(np.abs(arr64)))
    if not math.isfinite(max_abs) or max_abs <= _MIN_NORM:
        raise ValueError(f"embedding has zero or degenerate norm (max_abs={max_abs})")
    scaled = arr64 / max_abs
    scaled_norm = float(np.linalg.norm(scaled))
    actual_norm = scaled_norm * max_abs
    if not math.isfinite(scaled_norm) or scaled_norm <= 0.0 or not math.isfinite(actual_norm) or actual_norm <= _MIN_NORM:
        raise ValueError(f"embedding has zero or degenerate norm ({actual_norm})")
    out = (scaled / scaled_norm).astype(np.float32, copy=False)
    if not np.all(np.isfinite(out)):
        raise ValueError("normalized embedding contains non-finite values")
    return out


def _resolve_requested_device(device: str | None = None) -> str:
    """Resolve OpenVINO target device: CLI `--device` > `DIGUP_OPENVINO_DEVICE` > `DIGUP_NPU_OPENVINO_DEVICE` > 'NPU'."""
    for raw in (
        device,
        os.environ.get("DIGUP_OPENVINO_DEVICE", ""),
        os.environ.get("DIGUP_NPU_OPENVINO_DEVICE", ""),
    ):
        if raw is not None:
            cleaned = str(raw).strip().upper()
            if cleaned:
                return cleaned
    return "NPU"


def _resolve_openvino_device(available_devices: list[str], target: str) -> str | None:
    """Match an exact OpenVINO device name or numbered variant (e.g. `NPU` -> `NPU.0`)."""
    if target in available_devices:
        return target
    prefix = f"{target}."
    for dev in available_devices:
        if dev.startswith(prefix):
            return dev
    return None


def _is_intel_gpu_vendor(full_name: str | None, arch: str | None) -> bool:
    """Return True iff an OpenVINO GPU reports Intel vendor identity and is not a non-Intel/software ICD."""
    name_low = (full_name or "").lower()
    if any(tok in name_low for tok in _NON_INTEL_GPU_TOKENS):
        return False
    if "intel" in name_low:
        return True
    arch_low = (arch or "").lower()
    if "0x8086" in arch_low:
        return True
    return False


def _inspect_intel_gpu_device(
    core: Any, available_devices: list[str], target: str = "GPU"
) -> dict[str, Any] | None:
    """Inspect OpenVINO `available_devices` for an Intel GPU (single pass, preferring discrete over integrated)."""
    target_norm = target.strip().upper()
    if not _is_gpu_device(target_norm):
        return None

    if target_norm == "GPU":
        candidates = [dev for dev in available_devices if _is_gpu_device(dev)]
    else:
        candidates = [dev for dev in available_devices if dev.strip().upper() == target_norm]

    if not candidates:
        return None

    eligible: list[tuple[int, int, int, dict[str, Any]]] = []
    for idx, dev in enumerate(candidates):
        full_name: str | None = None
        arch: str | None = None
        try:
            val = core.get_property(dev, "FULL_DEVICE_NAME")
            if val is not None:
                full_name = str(val)
        except Exception:
            pass
        try:
            val = core.get_property(dev, "DEVICE_ARCHITECTURE")
            if val is not None:
                arch = str(val)
        except Exception:
            pass

        if not _is_intel_gpu_vendor(full_name, arch):
            continue

        supported = _get_supported_properties(core, dev)
        dev_type = _read_device_type(core, dev, supported, full_name)
        total_mem = _read_gpu_total_mem_bytes(core, dev, supported)
        opt_caps: list[str] | None = None
        if "OPTIMIZATION_CAPABILITIES" in supported:
            try:
                opt_caps = _safe_str_list(core.get_property(dev, "OPTIMIZATION_CAPABILITIES"))
            except Exception:
                pass

        is_discrete = 1 if dev_type == "DISCRETE" else 0
        mem_score = total_mem if total_mem is not None and total_mem > 0 else 0
        eligible.append(
            (
                is_discrete,
                mem_score,
                -idx,
                {
                    "device": dev,
                    "name": full_name or "Intel GPU",
                    "arch": arch,
                    "type": dev_type,
                    "total_mem_bytes": total_mem,
                    "optimization_capabilities": opt_caps,
                },
            )
        )

    if not eligible:
        return None
    eligible.sort(reverse=True)
    return eligible[0][3]


def _resolve_intel_gpu_device(core: Any, available_devices: list[str], target: str = "GPU") -> str | None:
    """Resolve an Intel GPU device from OpenVINO `available_devices`, verifying Intel vendor and preferring dGPU."""
    info = _inspect_intel_gpu_device(core, available_devices, target=target)
    return info["device"] if info is not None else None


def _probe_trace(stage: str, started: float) -> None:
    """Write a flushed stderr breadcrumb during `--probe` so any timeout pinpoints the stalled step."""
    try:
        elapsed_ms = (time.perf_counter() - started) * 1000.0
        sys.stderr.write(f"[intel-npu probe] {stage} ({elapsed_ms:.0f} ms)\n")
        sys.stderr.flush()
    except Exception:
        pass


def probe_npu(device: str | None = None) -> dict[str, Any]:
    """Check OpenVINO Intel NPU and Intel GPU device availability and required Python packages."""
    t0 = time.perf_counter()
    result: dict[str, Any] = {
        "available": False,
        "platform": sys.platform,
        "arch": platform.machine(),
        "devices": [],
        "device": None,
        "npu_available": False,
        "npu_name": None,
        "npu_arch": None,
        "npu_driver_version": None,
        "npu_max_tiles": None,
        "npu_total_mem_bytes": None,
        "npu_alloc_mem_bytes": None,
        "gpu_available": False,
        "gpu_device": None,
        "gpu_name": None,
        "gpu_arch": None,
        "gpu_type": None,
        "gpu_total_mem_bytes": None,
        "gpu_error": None,
        "optimization_capabilities": None,
        "openvino_version": None,
        "probe_ms": 0.0,
        "error": None,
    }
    try:
        _probe_trace("import numpy", t0)
        try:
            _np()
        except Exception as error:
            msg = f"numpy not importable: {error}"
            result["error"] = msg
            result["gpu_error"] = msg
            return result

        _probe_trace("import PIL", t0)
        try:
            import PIL.Image  # noqa: F401
        except Exception as error:
            msg = f"Pillow (PIL) not importable: {error}"
            result["error"] = msg
            result["gpu_error"] = msg
            return result

        _probe_trace("import tokenizers", t0)
        try:
            import tokenizers  # noqa: F401
        except Exception as error:
            msg = f"tokenizers not importable: {error}"
            result["error"] = msg
            result["gpu_error"] = msg
            return result

        _probe_trace("import openvino", t0)
        try:
            import openvino as ov
        except Exception as error:
            msg = f"openvino not importable: {error}"
            result["error"] = msg
            result["gpu_error"] = msg
            return result

        result["openvino_version"] = getattr(ov, "__version__", "unknown")

        _probe_trace("ov.Core().available_devices", t0)
        try:
            core = ov.Core()
            devices = list(core.available_devices)
            result["devices"] = devices
        except Exception as error:
            msg = f"OpenVINO Core initialization failed: {error}"
            result["error"] = msg
            result["gpu_error"] = msg
            return result

        target = _resolve_requested_device(device)

        # Probe Intel NPU.
        _probe_trace(f"query NPU (devices={devices})", t0)
        npu_target = target if _is_npu_device(target) else "NPU"
        resolved_npu = _resolve_openvino_device(devices, npu_target)
        npu_opt_caps: list[str] | None = None
        if resolved_npu is not None:
            result["npu_available"] = True
            npu_name = "Intel NPU"
            try:
                val = core.get_property(resolved_npu, "FULL_DEVICE_NAME")
                if val is not None:
                    npu_name = str(val)
            except Exception:
                pass
            result["npu_name"] = npu_name
            try:
                val = core.get_property(resolved_npu, "DEVICE_ARCHITECTURE")
                if val is not None:
                    result["npu_arch"] = str(val)
            except Exception:
                pass
            npu_supported = _get_supported_properties(core, resolved_npu)
            if "NPU_DRIVER_VERSION" in npu_supported:
                try:
                    val = core.get_property(resolved_npu, "NPU_DRIVER_VERSION")
                    if val is not None:
                        result["npu_driver_version"] = str(val)
                except Exception:
                    pass
            if "NPU_MAX_TILES" in npu_supported:
                try:
                    result["npu_max_tiles"] = _safe_int(core.get_property(resolved_npu, "NPU_MAX_TILES"))
                except Exception:
                    pass
            if "NPU_DEVICE_TOTAL_MEM_SIZE" in npu_supported:
                try:
                    result["npu_total_mem_bytes"] = _safe_int(
                        core.get_property(resolved_npu, "NPU_DEVICE_TOTAL_MEM_SIZE")
                    )
                except Exception:
                    pass
            if "NPU_DEVICE_ALLOC_MEM_SIZE" in npu_supported:
                try:
                    result["npu_alloc_mem_bytes"] = _safe_int(
                        core.get_property(resolved_npu, "NPU_DEVICE_ALLOC_MEM_SIZE")
                    )
                except Exception:
                    pass
            if "OPTIMIZATION_CAPABILITIES" in npu_supported:
                try:
                    npu_opt_caps = _safe_str_list(core.get_property(resolved_npu, "OPTIMIZATION_CAPABILITIES"))
                except Exception:
                    pass

        # Probe Intel GPU (verifying Intel vendor and preferring discrete over integrated) inside a bounded
        # daemon thread so a slow/hung OpenCL or Level-Zero GPU driver never blocks NPU detection.
        gpu_target = target if _is_gpu_device(target) else "GPU"
        gpu_info: dict[str, Any] | None = None
        gpu_timed_out = False
        gpu_timeout_env = os.environ.get("DIGUP_GPU_PROBE_TIMEOUT", "").strip()
        try:
            gpu_timeout = float(gpu_timeout_env) if gpu_timeout_env else (15.0 if result["npu_available"] else 25.0)
        except ValueError:
            gpu_timeout = 15.0 if result["npu_available"] else 25.0
        gpu_timeout = max(0.05, gpu_timeout)

        has_any_gpu = (
            any(_is_gpu_device(d) for d in devices)
            if gpu_target == "GPU"
            else any(d.strip().upper() == gpu_target for d in devices)
        )
        if has_any_gpu:
            _probe_trace(f"query GPU ({gpu_target})", t0)
            gpu_holder: dict[str, Any] = {}

            def _run_gpu_inspect() -> None:
                try:
                    gpu_holder["info"] = _inspect_intel_gpu_device(core, devices, gpu_target)
                except Exception as exc:
                    gpu_holder["error"] = str(exc)

            gpu_thread = threading.Thread(target=_run_gpu_inspect, daemon=True)
            gpu_thread.start()
            gpu_thread.join(timeout=gpu_timeout)
            if gpu_thread.is_alive():
                gpu_timed_out = True
                _probe_trace(f"GPU query timed out after {gpu_timeout:.1f}s", t0)
            else:
                gpu_info = gpu_holder.get("info")
                if "error" in gpu_holder and gpu_info is None:
                    result["gpu_error"] = f"OpenVINO Intel GPU probe failed: {gpu_holder['error']}"

        resolved_gpu = gpu_info["device"] if gpu_info is not None else None
        gpu_opt_caps: list[str] | None = None
        if gpu_info is not None and resolved_gpu is not None:
            result["gpu_available"] = True
            result["gpu_device"] = resolved_gpu
            result["gpu_name"] = gpu_info["name"]
            result["gpu_arch"] = gpu_info["arch"]
            result["gpu_type"] = gpu_info["type"]
            result["gpu_total_mem_bytes"] = gpu_info["total_mem_bytes"]
            gpu_opt_caps = gpu_info["optimization_capabilities"]
        elif gpu_timed_out:
            result["gpu_error"] = f"OpenVINO Intel GPU probe timed out after {int(round(gpu_timeout))}s"
        elif result["gpu_error"] is None:
            if has_any_gpu:
                result["gpu_error"] = (
                    f"no Intel GPU reported by OpenVINO for '{gpu_target}' (non-Intel GPU skipped; devices: {devices})"
                )
            elif gpu_target == "GPU":
                result["gpu_error"] = f"no Intel GPU reported by OpenVINO (devices: {devices})"
            else:
                result["gpu_error"] = f"OpenVINO GPU device '{gpu_target}' not reported (devices: {devices})"
        _probe_trace("done", t0)

        # Determine top-level `available`, `device`, `optimization_capabilities`, and `error` for requested target.
        if _is_gpu_device(target):
            result["available"] = bool(result["gpu_available"])
            result["device"] = resolved_gpu
            result["optimization_capabilities"] = gpu_opt_caps
            if not result["available"]:
                result["error"] = result["gpu_error"]
        elif target == "AUTO":
            result["available"] = bool(result["npu_available"] or result["gpu_available"])
            if resolved_npu is not None:
                result["device"] = resolved_npu
                result["optimization_capabilities"] = npu_opt_caps
            elif resolved_gpu is not None:
                result["device"] = resolved_gpu
                result["optimization_capabilities"] = gpu_opt_caps
            else:
                result["error"] = f"no Intel NPU or Intel GPU reported by OpenVINO (devices: {devices})"
        elif _is_npu_device(target):
            result["available"] = bool(result["npu_available"])
            result["device"] = resolved_npu
            result["optimization_capabilities"] = npu_opt_caps
            if not result["available"]:
                if target == "NPU":
                    result["error"] = f"no Intel NPU reported by OpenVINO (devices: {devices})"
                else:
                    result["error"] = f"OpenVINO device '{target}' not reported (devices: {devices})"
        else:
            resolved_other = _resolve_openvino_device(devices, target)
            if resolved_other is None:
                result["available"] = False
                result["error"] = f"OpenVINO device '{target}' not reported (devices: {devices})"
            else:
                result["available"] = True
                result["device"] = resolved_other
                if result["npu_name"] is None:
                    try:
                        val = core.get_property(resolved_other, "FULL_DEVICE_NAME")
                        if val is not None:
                            result["npu_name"] = str(val)
                    except Exception:
                        pass
                if result["npu_arch"] is None:
                    try:
                        val = core.get_property(resolved_other, "DEVICE_ARCHITECTURE")
                        if val is not None:
                            result["npu_arch"] = str(val)
                    except Exception:
                        pass
                other_supported = _get_supported_properties(core, resolved_other)
                if "OPTIMIZATION_CAPABILITIES" in other_supported:
                    try:
                        result["optimization_capabilities"] = _safe_str_list(
                            core.get_property(resolved_other, "OPTIMIZATION_CAPABILITIES")
                        )
                    except Exception:
                        pass

        return result
    finally:
        result["probe_ms"] = round((time.perf_counter() - t0) * 1000.0, 2)


def resolve_model_dir(model_arg: str) -> Path:
    """Resolve the OpenVINO ONNX model directory containing tokenizer.json and ONNX graphs."""
    path = Path(model_arg)
    if path.is_file():
        path = path.parent
    if path.is_dir():
        if (path / "tokenizer.json").is_file() and (path / "model_text_q32.onnx").is_file():
            return path
        nested = path / "intel-npu"
        if (nested / "tokenizer.json").is_file() and (nested / "model_text_q32.onnx").is_file():
            return nested
        raise FileNotFoundError(
            f"OpenVINO Intel NPU model files (tokenizer.json, model_text_q32.onnx) not found in {path}"
        )
    raise FileNotFoundError(f"model directory does not exist: {path}")


def _resolve_tokenizer_special_ids(tokenizer: Any) -> dict[str, int]:
    ids: dict[str, int] = {}
    for token, fallback in DEFAULT_SPECIAL_IDS.items():
        tid = tokenizer.token_to_id(token)
        ids[token] = int(tid) if tid is not None else fallback
    return ids


def _read_pad_id(tokenizer: Any) -> int:
    padding = getattr(tokenizer, "padding", None)
    if isinstance(padding, dict) and "pad_id" in padding:
        return int(padding["pad_id"])
    tid = tokenizer.token_to_id("<pad>")
    if tid is not None:
        return int(tid)
    return 0


def configure_tokenizer(tokenizer: Any) -> tuple[int, int, dict[str, int]]:
    """Disable saved padding/truncation and special-token parsing on user text.

    Returns `(pad_id, added_special_tokens, resolved_special_ids)`.
    """
    pad_id = _read_pad_id(tokenizer)
    if hasattr(tokenizer, "no_padding"):
        tokenizer.no_padding()
    if hasattr(tokenizer, "no_truncation"):
        tokenizer.no_truncation()
    if hasattr(tokenizer, "encode_special_tokens"):
        try:
            tokenizer.encode_special_tokens = True
        except Exception:
            pass
    added = _special_token_count(tokenizer)
    specials = _resolve_tokenizer_special_ids(tokenizer)
    return pad_id, added, specials


def _special_token_count(tokenizer: Any) -> int:
    post = getattr(tokenizer, "post_processor", None)
    if post is None:
        return 0
    if hasattr(post, "num_special_tokens_to_add"):
        try:
            return int(post.num_special_tokens_to_add(False))
        except Exception:
            return 2
    return 2


class _FilteredEncoding:
    """Lightweight Encoding stand-in used only if a custom tokenizer emits forbidden special IDs."""

    def __init__(self, ids: list[int], attention_mask: list[int]) -> None:
        self.ids = ids
        self.attention_mask = attention_mask

    def truncate(self, max_length: int, stride: int = 0, direction: str = "right") -> None:
        del stride, direction
        self.ids = self.ids[:max_length]
        self.attention_mask = self.attention_mask[:max_length]


def _neutralize_special_literals(text: str) -> str:
    """Break literal control tokens like `<bos>` or `<|image|>` into `< bos>` / `< |image|>`."""
    return _SPECIAL_LITERAL_RE.sub(lambda m: m.group(0)[0] + " " + m.group(0)[1:], text)


def _filter_encoding_forbidden(
    tokenizer: Any,
    clean: str,
    enc: Any,
    forbidden_ids: frozenset[int],
    max_tokens: int | None = None,
) -> Any:
    """Truncate raw encoding to `max_tokens` before scanning/removing any injected forbidden special IDs."""
    if max_tokens is not None and len(enc.ids) > max_tokens:
        enc.truncate(max_tokens, stride=0, direction="right")
    if forbidden_ids and any(tid in forbidden_ids for tid in enc.ids):
        # Fallback if tokenizer.json marks media/control tokens as non-special added tokens
        # or if a tokenizer implementation ignores `encode_special_tokens`.
        neutralized = _neutralize_special_literals(clean)
        if neutralized != clean:
            enc = tokenizer.encode(neutralized, add_special_tokens=False)
            if max_tokens is not None and len(enc.ids) > max_tokens:
                enc.truncate(max_tokens, stride=0, direction="right")
        if any(tid in forbidden_ids for tid in enc.ids):
            kept_pairs = [
                (tid, m)
                for tid, m in zip(enc.ids, enc.attention_mask)
                if tid not in forbidden_ids
            ]
            ids = [p[0] for p in kept_pairs]
            mask = [p[1] for p in kept_pairs]
            enc = _FilteredEncoding(ids, mask)
    return enc


def _encode_user_text(
    tokenizer: Any,
    text: str,
    forbidden_ids: frozenset[int] | None = None,
    max_tokens: int | None = None,
) -> Any:
    """Encode untrusted user text without letting literal special tokens inject control IDs."""
    char_limit = (
        MAX_TEXT_CHARS
        if max_tokens is None
        else min(MAX_TEXT_CHARS, max(TOKENIZE_MAX_CHARS, max_tokens * 32))
    )
    clean = sanitize_text(text, max_chars=char_limit)
    if getattr(tokenizer, "encode_special_tokens", None) is False:
        try:
            tokenizer.encode_special_tokens = True
        except Exception:
            pass
    enc = tokenizer.encode(clean, add_special_tokens=False)
    if forbidden_ids is None:
        forbidden_ids = frozenset(_resolve_tokenizer_special_ids(tokenizer).values())
    return _filter_encoding_forbidden(tokenizer, clean, enc, forbidden_ids, max_tokens=max_tokens)


def _finalize_encoding(
    tokenizer: Any,
    enc: Any,
    length: int,
    *,
    added: int | None = None,
    pad_id: int | None = None,
    out_ids: Any | None = None,
    out_mask: Any | None = None,
) -> tuple[np.ndarray, np.ndarray]:
    """Truncate a raw encoding before post-processing and pad to exact static `length`."""
    np = _np()
    if added is None:
        added = _special_token_count(tokenizer)
    if length <= added:
        raise ValueError(f"length {length} leaves no room past {added} special tokens")
    enc.truncate(length - added, stride=0, direction="right")
    if isinstance(enc, _FilteredEncoding):
        # Cannot pass a Python stand-in to Rust tokenizer.post_process; wrap manually when needed.
        bos_id = tokenizer.token_to_id("<bos>")
        eos_id = tokenizer.token_to_id("<eos>")
        raw_ids = list(enc.ids)
        raw_mask = list(enc.attention_mask)
        if added >= 2 and bos_id is not None and eos_id is not None:
            raw_ids = [int(bos_id)] + raw_ids + [int(eos_id)]
            raw_mask = [1] + raw_mask + [1]
        elif added >= 1 and bos_id is not None:
            raw_ids = [int(bos_id)] + raw_ids
            raw_mask = [1] + raw_mask
    else:
        processed = tokenizer.post_process(enc, add_special_tokens=True)
        raw_ids = processed.ids
        raw_mask = processed.attention_mask

    if pad_id is None:
        pad_id = _read_pad_id(tokenizer)

    ids_arr = out_ids if out_ids is not None else np.empty((1, length), dtype=np.int64)
    mask_arr = out_mask if out_mask is not None else np.empty((1, length), dtype=np.int64)

    n = min(len(raw_ids), length)
    if n > 0:
        ids_arr[0, :n] = raw_ids[:n]
        mask_arr[0, :n] = raw_mask[:n]
    if n < length:
        ids_arr[0, n:] = pad_id
        mask_arr[0, n:] = 0

    if not bool(np.any(mask_arr[0])):
        # Guarantee at least one attended token so attention softmax never divides by zero (NaN).
        bos_id = tokenizer.token_to_id("<bos>")
        if bos_id is not None:
            ids_arr[0, 0] = int(bos_id)
        mask_arr[0, 0] = 1

    return ids_arr, mask_arr


def encode_fixed_text(tokenizer: Any, text: str, length: int) -> tuple[np.ndarray, np.ndarray]:
    """Tokenize text to exact static `length`, truncating before post-processing so <bos>/<eos> survive."""
    enc = _encode_user_text(tokenizer, text, max_tokens=length)
    return _finalize_encoding(tokenizer, enc, length)


def text_fits(tokenizer: Any, text: str, length: int) -> bool:
    """Return True if `text` plus special tokens fits within `length` without truncation."""
    enc = _encode_user_text(tokenizer, text, max_tokens=max(length + 1, DOC_LEN))
    return len(enc.ids) + _special_token_count(tokenizer) <= length


def _split_text_prefix_and_body(
    tokenizer: Any,
    raw_text: Any,
    enc: Any,
    forbidden_ids: frozenset[int],
    *,
    prefix_max_tokens: int = TEXT_PREFIX_MAX_TOKENS,
    max_tokens: int = TEXT_MAX_TOKENS,
) -> tuple[list[int], list[int]]:
    """Extract `"title: ... | text: "` prefix tokens (<= `prefix_max_tokens`) and body tokens for sliding windows."""
    all_ids = list(enc.ids)
    if not all_ids or prefix_max_tokens <= 0:
        return [], all_ids

    clean = sanitize_text(raw_text, max_chars=MAX_TEXT_CHARS)
    if not clean.startswith(_DOC_PREFIX_START):
        return [], all_ids

    sep_idx = clean.find(_DOC_PREFIX_SEP, len(_DOC_PREFIX_START), 1024)
    if sep_idx == -1:
        return [], all_ids

    prefix_str = clean[: sep_idx + len(_DOC_PREFIX_SEP)]
    body_str = clean[sep_idx + len(_DOC_PREFIX_SEP) :]
    if not body_str.strip():
        return [], all_ids

    prefix_enc = _encode_user_text(
        tokenizer,
        prefix_str,
        forbidden_ids=forbidden_ids,
        max_tokens=prefix_max_tokens + 1,
    )
    if not prefix_enc.ids:
        return [], all_ids

    if len(prefix_enc.ids) <= prefix_max_tokens:
        prefix_ids = list(prefix_enc.ids)
        if len(all_ids) > len(prefix_ids) and all_ids[: len(prefix_ids)] == prefix_ids:
            body_ids = all_ids[len(prefix_ids) :]
        else:
            body_budget = max(1, max_tokens - len(prefix_ids))
            body_enc = _encode_user_text(
                tokenizer,
                body_str,
                forbidden_ids=forbidden_ids,
                max_tokens=body_budget,
            )
            body_ids = list(body_enc.ids)
    else:
        sep_enc = _encode_user_text(
            tokenizer,
            _DOC_PREFIX_SEP,
            forbidden_ids=forbidden_ids,
            max_tokens=prefix_max_tokens,
        )
        sep_ids = list(sep_enc.ids)
        if 0 < len(sep_ids) < prefix_max_tokens:
            head_budget = prefix_max_tokens - len(sep_ids)
            prefix_ids = list(prefix_enc.ids[:head_budget]) + sep_ids
        else:
            prefix_ids = list(prefix_enc.ids[:prefix_max_tokens])
        body_budget = max(1, max_tokens - len(prefix_ids))
        body_enc = _encode_user_text(
            tokenizer,
            body_str,
            forbidden_ids=forbidden_ids,
            max_tokens=body_budget,
        )
        body_ids = list(body_enc.ids)

    if not body_ids:
        return [], all_ids
    return prefix_ids, body_ids


def _build_text_windows(
    prefix_ids: list[int],
    body_ids: list[int],
    max_content: int,
    *,
    overlap: int = TEXT_WINDOW_OVERLAP,
    max_windows: int = TEXT_MAX_WINDOWS,
) -> list[tuple[list[int], int]]:
    """Slide overlapping windows across `body_ids`, prepending `prefix_ids` to every window.

    Returns a list of `(window_content_ids, body_token_weight)` pairs, capped at `max_windows`.
    """
    if max_content <= 0:
        raise ValueError(f"max_content must be positive, got {max_content}")
    if not body_ids:
        return [(list(prefix_ids[:max_content]), max(1, min(len(prefix_ids), max_content)))]

    eff_prefix = prefix_ids[: min(len(prefix_ids), max_content // 2)]
    win_body = max_content - len(eff_prefix)
    eff_overlap = min(max(0, overlap), win_body // 4)
    stride = max(1, win_body - eff_overlap)

    windows: list[tuple[list[int], int]] = []
    total_body = len(body_ids)
    start = 0
    while start < total_body and len(windows) < max_windows:
        end = min(total_body, start + win_body)
        chunk = body_ids[start:end]
        windows.append((eff_prefix + chunk, len(chunk)))
        if end >= total_body:
            break
        start += stride
    return windows


def build_media_prompt(
    specials: tuple[int, int, int, int, int],
    media_tokens: int,
    length: int,
    pad_id: int = 0,
) -> tuple[np.ndarray, np.ndarray]:
    """Build `[bos, begin, media * N, end, eos]` padded with `pad_id` and `mask=0` to static `length`."""
    np = _np()
    if isinstance(media_tokens, bool) or not isinstance(media_tokens, int) or media_tokens <= 0:
        raise ValueError(f"media_tokens must be a positive integer, got {media_tokens!r}")
    bos, begin, media, end, eos = specials
    total = media_tokens + 4
    if total > length:
        raise ValueError(f"media prompt length {total} exceeds static graph length {length}")
    ids = np.full((1, length), pad_id, dtype=np.int64)
    mask = np.zeros((1, length), dtype=np.int64)
    ids[0, 0] = bos
    ids[0, 1] = begin
    ids[0, 2 : 2 + media_tokens] = media
    ids[0, 2 + media_tokens] = end
    ids[0, 3 + media_tokens] = eos
    mask[0, :total] = 1
    return ids, mask


def vision_target_size(height: int, width: int, soft_tokens: int) -> tuple[int, int]:
    """Aspect-ratio-preserving (target_h, target_w) in multiples of 48 fitting within `soft_tokens * 9` patches."""
    if height <= 0 or width <= 0:
        raise ValueError(f"invalid image dimensions: {width}x{height}")
    if isinstance(soft_tokens, bool) or not isinstance(soft_tokens, int) or soft_tokens <= 0:
        raise ValueError(f"soft_tokens must be a positive integer, got {soft_tokens!r}")
    max_patches = soft_tokens * VISION_POOL * VISION_POOL
    side = float(VISION_SIDE)
    factor = math.sqrt((max_patches * VISION_PATCH * VISION_PATCH) / float(height * width))
    h = math.floor(factor * height / side) * side
    w = math.floor(factor * width / side) * side
    longest = float(soft_tokens) * side
    if h == 0.0 and w == 0.0:
        h = side
        w = side
    elif h == 0.0:
        h = side
        w = min(math.floor(float(width) / float(height)) * side, longest)
        w = max(side, w)
    elif w == 0.0:
        w = side
        h = min(math.floor(float(height) / float(width)) * side, longest)
        h = max(side, h)
    return int(h), int(w)


def _normalize_high_depth_to_l(img: Any) -> Any:
    """Scale 16-bit integer or 32-bit int/float images into 8-bit `L` instead of clamping >255 to white."""
    from PIL import Image

    np = _np()
    arr = np.asarray(img, dtype=np.float64)
    mode = img.mode
    finite_mask = np.isfinite(arr)
    has_nonfinite = not bool(np.all(finite_mask))
    if arr.size and (not has_nonfinite or bool(np.any(finite_mask))):
        finite_vals = arr if not has_nonfinite else arr[finite_mask]
        lo = float(np.min(finite_vals))
        hi = float(np.max(finite_vals))
    else:
        lo = 0.0
        hi = 0.0

    if has_nonfinite:
        if mode.startswith("I;16"):
            posinf_val, neginf_val = 65535.0, 0.0
        elif mode == "F":
            if lo >= 0.0 and hi <= 1.0:
                posinf_val, neginf_val = 1.0, 0.0
            elif lo >= 0.0 and hi <= 255.0:
                posinf_val, neginf_val = 255.0, 0.0
            else:
                posinf_val, neginf_val = hi, lo
        else:
            posinf_val, neginf_val = hi, lo
        arr = np.nan_to_num(arr, nan=0.0, posinf=posinf_val, neginf=neginf_val)

    if mode.startswith("I;16"):
        scaled = np.clip(arr / 65535.0, 0.0, 1.0)
    elif mode == "F":
        if lo >= 0.0 and hi <= 1.0:
            scaled = arr
        elif lo >= 0.0 and hi <= 255.0:
            scaled = arr / 255.0
        elif hi > lo:
            scaled = (arr - lo) / (hi - lo)
        else:
            scaled = np.zeros_like(arr)
    else:
        if lo >= 0.0 and hi <= 255.0:
            scaled = arr / 255.0
        elif lo >= 0.0 and hi <= 65535.0:
            scaled = arr / 65535.0
        elif hi > lo:
            scaled = (arr - lo) / (hi - lo)
        else:
            scaled = np.zeros_like(arr)
    u8 = np.clip(scaled * 255.0 + 0.5, 0.0, 255.0).astype(np.uint8)
    return Image.fromarray(u8)


def _image_has_alpha(img: Any) -> bool:
    if img.mode in ("RGBA", "LA", "PA", "RGBa", "La"):
        return True
    if "transparency" in getattr(img, "info", {}) and img.mode in ("P", "L", "RGB"):
        return True
    return False


def _to_rgb_resized(img: Any, tw: int, th: int) -> Any:
    """Convert any PIL image mode to resized `(tw, th)` RGB, compositing alpha onto white."""
    from PIL import Image

    intermediates: list[Any] = []
    try:
        if img.mode in ("I", "F") or img.mode.startswith("I;16"):
            l_img = _normalize_high_depth_to_l(img)
            intermediates.append(l_img)
            resized_l = (
                l_img.resize((tw, th), Image.Resampling.BICUBIC, reducing_gap=3.0)
                if l_img.size != (tw, th)
                else l_img
            )
            if resized_l is not l_img:
                intermediates.append(resized_l)
            return resized_l.convert("RGB")

        if _image_has_alpha(img):
            src_alpha = img
            if src_alpha.mode == "La":
                # Pillow does not support direct "La" -> "RGBA"; convert premultiplied "La" -> "LA" first.
                src_alpha = src_alpha.convert("LA")
                intermediates.append(src_alpha)
            rgba = src_alpha if src_alpha.mode == "RGBA" else src_alpha.convert("RGBA")
            if rgba is not img and rgba is not src_alpha:
                intermediates.append(rgba)
            # Resize RGBA before compositing onto white to avoid full-resolution scratch buffers.
            small_rgba = (
                rgba.resize((tw, th), Image.Resampling.BICUBIC, reducing_gap=3.0)
                if rgba.size != (tw, th)
                else rgba
            )
            if small_rgba is not rgba:
                intermediates.append(small_rgba)
            bg = Image.new("RGBA", (tw, th), (255, 255, 255, 255))
            intermediates.append(bg)
            composited = Image.alpha_composite(bg, small_rgba)
            intermediates.append(composited)
            return composited.convert("RGB")

        if img.mode == "RGB":
            return img.resize((tw, th), Image.Resampling.BICUBIC, reducing_gap=3.0) if img.size != (tw, th) else img

        if img.mode == "L":
            resized_l = (
                img.resize((tw, th), Image.Resampling.BICUBIC, reducing_gap=3.0)
                if img.size != (tw, th)
                else img
            )
            if resized_l is not img:
                intermediates.append(resized_l)
            return resized_l.convert("RGB")

        if img.mode == "1":
            l_img = img.convert("L")
            intermediates.append(l_img)
            resized_l = (
                l_img.resize((tw, th), Image.Resampling.BICUBIC, reducing_gap=3.0)
                if l_img.size != (tw, th)
                else l_img
            )
            if resized_l is not l_img:
                intermediates.append(resized_l)
            return resized_l.convert("RGB")

        rgb = img.convert("RGB")
        if rgb.size == (tw, th):
            return rgb
        intermediates.append(rgb)
        return rgb.resize((tw, th), Image.Resampling.BICUBIC, reducing_gap=3.0)
    finally:
        for item in intermediates:
            try:
                item.close()
            except Exception:
                pass


def _vision_positions(ph: int, pw: int, soft_tokens: int) -> np.ndarray:
    """Cached `(1, max_patches, 2)` int64 patch coordinate table padded with `-1`."""
    key = (ph, pw, soft_tokens)
    cached = _VISION_POSITIONS_CACHE.get(key)
    if cached is not None:
        return cached
    np = _np()
    num_patches = ph * pw
    max_patches = soft_tokens * VISION_POOL * VISION_POOL
    positions = np.full((1, max_patches, 2), -1, dtype=np.int64)
    xs, ys = np.meshgrid(np.arange(pw, dtype=np.int64), np.arange(ph, dtype=np.int64), indexing="xy")
    positions[0, :num_patches, 0] = xs.ravel()
    positions[0, :num_patches, 1] = ys.ravel()
    if len(_VISION_POSITIONS_CACHE) >= 256:
        _VISION_POSITIONS_CACHE.clear()
    _VISION_POSITIONS_CACHE[key] = positions
    return positions


def preprocess_image(
    path: str,
    soft_tokens: int,
    *,
    out_patches: Any | None = None,
) -> tuple[np.ndarray, np.ndarray, int]:
    """Preprocess an image into static `(pixel_values [1, P, 768], pixel_position_ids [1, P, 2], valid_tokens)`."""
    from PIL import Image, ImageOps

    np = _np()
    if isinstance(soft_tokens, bool) or not isinstance(soft_tokens, int) or soft_tokens <= 0:
        raise ValueError(f"soft_tokens must be a positive integer, got {soft_tokens!r}")

    file_path = Path(path)
    if not file_path.is_file():
        raise FileNotFoundError(f"image not found: {path}")

    max_patches = soft_tokens * VISION_POOL * VISION_POOL
    patches = (
        out_patches
        if out_patches is not None
        else np.zeros((1, max_patches, VISION_PATCH_DIM), dtype=np.float32)
    )

    with Image.open(file_path) as raw:
        if raw.format != "JPEG":
            # Match PIL.ImageOps.exif_transpose(): decoders such as libtiff apply EXIF orientation
            # during load() and clear tag 274; keep JPEGs unloaded until after draft().
            raw.load()
        orig_w, orig_h = raw.size
        orient = 1
        try:
            exif = raw.getexif()
            if exif:
                orient = int(exif.get(274, 1))
        except Exception:
            orient = 1
        needs_transpose = orient in (2, 3, 4, 5, 6, 7, 8)
        transposes_axes = orient in (5, 6, 7, 8)
        eff_w, eff_h = (orig_h, orig_w) if transposes_axes else (orig_w, orig_h)
        est_th, est_tw = vision_target_size(eff_h, eff_w, soft_tokens)

        # Decode JPEGs at a reduced DCT scale before pixel materialization / EXIF transpose.
        if raw.format == "JPEG":
            draft_w, draft_h = (est_th * 2, est_tw * 2) if transposes_axes else (est_tw * 2, est_th * 2)
            try:
                raw.draft("RGB", (draft_w, draft_h))
            except Exception:
                pass

        raw_w, raw_h = raw.size
        eff_w, eff_h = (raw_h, raw_w) if transposes_axes else (raw_w, raw_h)
        th, tw = vision_target_size(eff_h, eff_w, soft_tokens)

        small_rgb = None
        rgb_img = None
        try:
            if needs_transpose:
                # Resize BEFORE applying EXIF orientation so we transpose ~480 KB instead of full resolution.
                pre_w, pre_h = (th, tw) if transposes_axes else (tw, th)
                small_rgb = _to_rgb_resized(raw, pre_w, pre_h)
                if small_rgb is not raw:
                    exif_small = Image.Exif()
                    exif_small[274] = orient
                    small_rgb.info["exif"] = exif_small.tobytes()
                try:
                    transposed = ImageOps.exif_transpose(small_rgb)
                    rgb_img = transposed if transposed is not None else small_rgb
                except Exception as exc:
                    log(f"exif_transpose failed for {file_path.name} ({exc}); using raw orientation")
                    rgb_img = small_rgb
                tw, th = rgb_img.size
            else:
                rgb_img = _to_rgb_resized(raw, tw, th)

            ph = th // VISION_PATCH
            pw = tw // VISION_PATCH
            num_patches = ph * pw
            # Patch layout: each patch is (16 rows, 16 cols, 3 RGB) flattened to 768 floats.
            rgb_u8 = np.asarray(rgb_img, dtype=np.uint8)
            dst_view = patches[0, :num_patches].reshape(ph, pw, VISION_PATCH, VISION_PATCH, 3)
            src_view = rgb_u8.reshape(ph, VISION_PATCH, pw, VISION_PATCH, 3).transpose(0, 2, 1, 3, 4)
            np.copyto(dst_view, src_view, casting="unsafe")
            patches[0, :num_patches] *= np.float32(1.0 / 255.0)
            if out_patches is not None and num_patches < max_patches:
                patches[0, num_patches:] = 0.0
        finally:
            if rgb_img is not None and rgb_img is not raw and rgb_img is not small_rgb:
                try:
                    rgb_img.close()
                except Exception:
                    pass
            if small_rgb is not None and small_rgb is not raw:
                try:
                    small_rgb.close()
                except Exception:
                    pass

    positions = _vision_positions(ph, pw, soft_tokens)
    valid_tokens = (ph // VISION_POOL) * (pw // VISION_POOL)
    return patches, positions, valid_tokens


def _audio_tables() -> tuple[np.ndarray, np.ndarray]:
    """Build cached periodic Hann window [320] (float32) and HTK mel filterbank [257, 128] (float32)."""
    global _AUDIO_TABLES_CACHE
    if _AUDIO_TABLES_CACHE is not None:
        return _AUDIO_TABLES_CACHE

    np = _np()
    n = np.arange(AUDIO_FRAME_LEN, dtype=np.float64)
    window = (0.5 - 0.5 * np.cos(2.0 * np.pi * n / float(AUDIO_FRAME_LEN))).astype(np.float32)

    def hz_to_mel(hz: float) -> float:
        return 2595.0 * math.log10(1.0 + hz / 700.0)

    def mel_to_hz(mel: Any) -> Any:
        return 700.0 * (np.power(10.0, mel / 2595.0) - 1.0)

    mel_points = np.linspace(hz_to_mel(0.0), hz_to_mel(AUDIO_MAX_HZ), AUDIO_MELS + 2, dtype=np.float64)
    hz_points = mel_to_hz(mel_points)
    bin_freqs = np.linspace(0.0, AUDIO_SAMPLE_RATE / 2.0, AUDIO_BINS, dtype=np.float64)

    filters = np.zeros((AUDIO_BINS, AUDIO_MELS), dtype=np.float64)
    for m in range(AUDIO_MELS):
        lo, mid, hi = hz_points[m], hz_points[m + 1], hz_points[m + 2]
        left = (bin_freqs - lo) / (mid - lo)
        right = (hi - bin_freqs) / (hi - mid)
        filters[:, m] = np.maximum(0.0, np.minimum(left, right))

    filters_f32 = np.ascontiguousarray(filters, dtype=np.float32)
    _AUDIO_TABLES_CACHE = (window, filters_f32)
    return _AUDIO_TABLES_CACHE


def _audio_tables_f64() -> tuple[np.ndarray, np.ndarray]:
    """Cached float64 views of `_audio_tables()` for overflow-safe STFT and mel projection."""
    global _AUDIO_TABLES_F64_CACHE
    if _AUDIO_TABLES_F64_CACHE is not None:
        return _AUDIO_TABLES_F64_CACHE

    np = _np()
    window_f32, filters_f32 = _audio_tables()
    _AUDIO_TABLES_F64_CACHE = (
        np.ascontiguousarray(window_f32, dtype=np.float64),
        np.ascontiguousarray(filters_f32, dtype=np.float64),
    )
    return _AUDIO_TABLES_F64_CACHE


def compute_log_mel(samples: np.ndarray) -> tuple[np.ndarray, np.ndarray, int]:
    """Compute Gemma4AudioFeatureExtractor log-mel features for up to 10 s of 16 kHz mono float32 audio.

    Returns `(input_features [1, 999, 128] float32, input_features_mask [1, 999] bool, valid_tokens)`.
    """
    np = _np()
    arr = np.asarray(samples, dtype=np.float32).reshape(-1)
    if arr.size == 0:
        raise ValueError("empty audio clip")
    if arr.size > AUDIO_WINDOW_SAMPLES:
        arr = arr[:AUDIO_WINDOW_SAMPLES]
    if not np.all(np.isfinite(arr)):
        raise ValueError("audio contains non-finite samples")

    valid_frames = min(AUDIO_FRAMES, max(0, (arr.size - 1) // AUDIO_HOP_LEN))
    if valid_frames <= 0:
        raise ValueError("audio clip too short for even one mel frame")

    window_f32, _ = _audio_tables()
    _, filters_f64 = _audio_tables_f64()
    half = AUDIO_FRAME_LEN // 2
    padded = np.pad(arr, (half, AUDIO_FRAME_LEN), mode="constant", constant_values=0.0)

    # Zero-copy stride-trick framing; promote windowed frames to float64 before rfft/matmul
    # to avoid NumPy 2.x complex64/float32 overflow NaNs while matching float32 Hann framing exactly.
    strided = np.lib.stride_tricks.sliding_window_view(padded, AUDIO_FRAME_LEN)
    frames_view = strided[::AUDIO_HOP_LEN][:valid_frames]
    frames_f32 = frames_view * window_f32[None, :]
    spec = np.fft.rfft(frames_f32.astype(np.float64), n=AUDIO_FFT_LEN, axis=-1)
    mag = np.abs(spec)
    mel_energy = mag @ filters_f64
    mel_energy += AUDIO_MEL_FLOOR
    log_mel = np.log(mel_energy, out=mel_energy).astype(np.float32, copy=False)
    if not np.all(np.isfinite(log_mel)):
        raise ValueError("log-mel features contain non-finite values")

    features = np.zeros((1, AUDIO_FRAMES, AUDIO_MELS), dtype=np.float32)
    features[0, :valid_frames, :] = log_mel
    mask = np.zeros((1, AUDIO_FRAMES), dtype=bool)
    mask[0, :valid_frames] = True

    # Two stride-2 convolutions in the audio encoder.
    valid_tokens = math.ceil(math.ceil(valid_frames / 2) / 2)
    return features, mask, valid_tokens


def _lowpass_kernel(src_rate: int, dst_rate: int) -> np.ndarray:
    """Cached Kaiser-windowed sinc anti-aliasing FIR kernel (float64) for downsampling `src_rate -> dst_rate`."""
    key = (src_rate, dst_rate)
    cached = _RESAMPLE_KERNEL_CACHE.get(key)
    if cached is not None:
        return cached
    np = _np()
    ratio = float(dst_rate) / float(src_rate)
    cutoff = 0.90 * ratio  # Slight roll-off margin below target Nyquist (0.5 * dst_rate)
    num_taps = max(31, int(math.ceil(16.0 / ratio)) | 1)
    num_taps = min(num_taps, 511)
    n = np.arange(num_taps, dtype=np.float64) - (num_taps - 1) / 2.0
    kernel = np.sinc(n * cutoff) * np.kaiser(num_taps, 6.0)
    kernel = np.ascontiguousarray(kernel / np.sum(kernel), dtype=np.float64)
    if len(_RESAMPLE_KERNEL_CACHE) >= 32:
        _RESAMPLE_KERNEL_CACHE.clear()
    _RESAMPLE_KERNEL_CACHE[key] = kernel
    return kernel


def _resample_audio(samples: np.ndarray, src_rate: int, dst_rate: int = AUDIO_SAMPLE_RATE) -> np.ndarray:
    """Anti-aliased resampling using float64 Kaiser-sinc low-pass filtering + exact-step chunked interpolation."""
    np = _np()
    arr = np.asarray(samples, dtype=np.float32).reshape(-1)
    if src_rate == dst_rate or arr.size == 0:
        return arr
    if not np.all(np.isfinite(arr)):
        raise ValueError("audio contains non-finite samples")

    arr64 = arr.astype(np.float64, copy=False)
    out_len = max(1, int(round(arr64.size * (float(dst_rate) / float(src_rate)))))
    if src_rate > dst_rate and arr64.size > 1:
        kernel = _lowpass_kernel(src_rate, dst_rate)
        num_taps = int(kernel.size)
        half = num_taps // 2
        padded = np.pad(arr64, (half, half), mode="edge")
        if num_taps <= 65:
            if src_rate % dst_rate == 0:
                # Decimated strided BLAS dot product skips computing discarded intermediate samples.
                stride = src_rate // dst_rate
                views = np.lib.stride_tricks.sliding_window_view(padded, num_taps)[::stride][:out_len]
                with np.errstate(over="ignore"):
                    out = np.ascontiguousarray(views @ kernel[::-1], dtype=np.float32)
                if not np.all(np.isfinite(out)):
                    raise ValueError("resampled audio contains non-finite samples")
                return out
            filtered = np.convolve(padded, kernel, mode="valid")
        else:
            block = min(arr64.size, 65_536)
            fft_len = 1 << (block + num_taps - 2).bit_length()
            k_fft = np.fft.rfft(kernel, n=fft_len)
            filtered = np.empty(arr64.size, dtype=np.float64)
            for start in range(0, arr64.size, block):
                end = min(arr64.size, start + block)
                seg = padded[start : end + num_taps - 1]
                conv = np.fft.irfft(np.fft.rfft(seg, n=fft_len) * k_fft, n=fft_len)
                filtered[start:end] = conv[num_taps - 1 : num_taps - 1 + (end - start)]
    else:
        filtered = arr64

    if src_rate > dst_rate and src_rate % dst_rate == 0:
        stride = src_rate // dst_rate
        with np.errstate(over="ignore"):
            out = np.ascontiguousarray(filtered[::stride][:out_len], dtype=np.float32)
        if not np.all(np.isfinite(out)):
            raise ValueError("resampled audio contains non-finite samples")
        return out

    step = float(src_rate) / float(dst_rate)
    out = np.empty(out_len, dtype=np.float32)
    last_idx = filtered.size - 1
    chunk = 32_768
    with np.errstate(over="ignore"):
        for start in range(0, out_len, chunk):
            end = min(out_len, start + chunk)
            pos = np.arange(start, end, dtype=np.float64) * step
            idx0 = np.floor(pos).astype(np.int64)
            frac = pos - idx0
            np.clip(idx0, 0, last_idx, out=idx0)
            idx1 = np.minimum(idx0 + 1, last_idx)
            out[start:end] = (filtered[idx0] * (1.0 - frac) + filtered[idx1] * frac).astype(np.float32)
    if not np.all(np.isfinite(out)):
        raise ValueError("resampled audio contains non-finite samples")
    return out


def _parse_wav_fmt(fmt_data: bytes) -> tuple[int, int, int, int]:
    """Parse WAV `fmt ` chunk; returns `(effective_format, channels, rate, sampwidth)`."""
    if len(fmt_data) < 16:
        raise ValueError(f"truncated WAV fmt chunk ({len(fmt_data)} bytes)")
    audio_format, channels, rate, _byte_rate, _block_align, bits_per_sample = struct.unpack_from(
        "<HHIIHH", fmt_data, 0
    )
    if audio_format == 0xFFFE:  # WAVE_FORMAT_EXTENSIBLE
        if len(fmt_data) < 40:
            raise ValueError(f"truncated WAVE_FORMAT_EXTENSIBLE fmt chunk ({len(fmt_data)} bytes)")
        cb_size = struct.unpack_from("<H", fmt_data, 16)[0]
        if cb_size < 22:
            raise ValueError(f"invalid WAVE_FORMAT_EXTENSIBLE cbSize={cb_size}")
        subformat = fmt_data[24:40]
        if subformat == _KSDATAFORMAT_SUBTYPE_PCM:
            effective_format = 1
        elif subformat == _KSDATAFORMAT_SUBTYPE_IEEE_FLOAT:
            effective_format = 3
        else:
            raise ValueError(f"unsupported WAVE_FORMAT_EXTENSIBLE subformat: {subformat.hex()}")
    elif audio_format in (1, 3):
        effective_format = audio_format
    else:
        raise ValueError(f"unsupported WAV audio format tag: {audio_format}")

    if rate <= 0 or rate > MAX_WAV_SAMPLE_RATE:
        raise ValueError(f"invalid WAV sample rate: {rate}")
    if channels <= 0 or channels > MAX_WAV_CHANNELS:
        raise ValueError(f"invalid WAV channel count: {channels}")
    if bits_per_sample <= 0 or bits_per_sample % 8 != 0:
        raise ValueError(f"unsupported WAV bits per sample: {bits_per_sample}")
    sampwidth = bits_per_sample // 8
    if effective_format == 1 and sampwidth not in (1, 2, 3, 4):
        raise ValueError(f"unsupported PCM WAV sample width: {sampwidth} bytes")
    if effective_format == 3 and sampwidth not in (4, 8):
        raise ValueError(f"unsupported IEEE float WAV sample width: {sampwidth} bytes")
    return effective_format, channels, rate, sampwidth


def read_wav_mono_16k(path: str, max_seconds: float = AUDIO_WINDOW_SECONDS * AUDIO_MAX_WINDOWS) -> np.ndarray:
    """Read a PCM/IEEE-float/extensible/RF64 WAV file into 16 kHz mono float32 samples, capped at `max_seconds`."""
    np = _np()
    if not math.isfinite(max_seconds) or max_seconds <= 0.0:
        raise ValueError(f"max_seconds must be positive and finite, got {max_seconds!r}")

    file_path = Path(path)
    if not file_path.is_file():
        raise FileNotFoundError(f"audio not found: {path}")

    fmt_info: tuple[int, int, int, int] | None = None
    data_offset: int | None = None
    data_size: int | None = None
    ds64_data_size: int | None = None
    ds64_table: dict[bytes, int] = {}

    with open(file_path, "rb") as fh:
        file_size = os.fstat(fh.fileno()).st_size
        if file_size < 12:
            raise ValueError("file is too small to be a valid WAV")

        header = fh.read(12)
        if len(header) < 12:
            raise ValueError("truncated WAV header")
        riff_id, _riff_size, wave_id = struct.unpack("<4sI4s", header)
        if riff_id not in (b"RIFF", b"RF64") or wave_id != b"WAVE":
            raise ValueError("file is not a RIFF/WAVE audio file")
        is_rf64 = riff_id == b"RF64"

        chunks_seen = 0
        while chunks_seen < MAX_WAV_CHUNKS:
            chunk_hdr = fh.read(8)
            if len(chunk_hdr) < 8:
                break
            chunks_seen += 1
            chunk_id, raw_chunk_size = struct.unpack("<4sI", chunk_hdr)
            chunk_start = fh.tell()

            if is_rf64 and chunk_id == b"ds64":
                if raw_chunk_size < 28:
                    raise ValueError(f"truncated RF64 ds64 chunk ({raw_chunk_size} bytes)")
                ds64_head = fh.read(28)
                if len(ds64_head) < 28:
                    raise ValueError("truncated RF64 ds64 chunk")
                _riff64, data64, _samples64, table_len = struct.unpack("<QQQI", ds64_head)
                ds64_data_size = int(data64)
                max_table_entries = min(int(table_len), 1024, max(0, (raw_chunk_size - 28) // 12))
                if max_table_entries > 0:
                    table_bytes = fh.read(max_table_entries * 12)
                    for idx in range(len(table_bytes) // 12):
                        tid, tsize = struct.unpack_from("<4sQ", table_bytes, idx * 12)
                        ds64_table[tid] = int(tsize)
                next_pos = chunk_start + raw_chunk_size + (raw_chunk_size & 1)
                if next_pos < chunk_start or next_pos >= file_size:
                    break
                fh.seek(next_pos)
                continue

            eff_chunk_size = raw_chunk_size
            if is_rf64 and raw_chunk_size == 0xFFFFFFFF:
                if chunk_id == b"data" and ds64_data_size is not None:
                    eff_chunk_size = ds64_data_size
                elif chunk_id in ds64_table:
                    eff_chunk_size = ds64_table[chunk_id]

            if chunk_id == b"fmt ":
                if eff_chunk_size < 16 or eff_chunk_size > 4096:
                    raise ValueError(f"invalid WAV fmt chunk size: {eff_chunk_size}")
                fmt_bytes = fh.read(eff_chunk_size)
                if len(fmt_bytes) < eff_chunk_size:
                    raise ValueError("truncated WAV fmt chunk")
                fmt_info = _parse_wav_fmt(fmt_bytes)
                if eff_chunk_size & 1:
                    fh.seek(1, os.SEEK_CUR)
                if data_offset is not None:
                    break
            elif chunk_id == b"data":
                data_offset = chunk_start
                data_size = eff_chunk_size
                if fmt_info is not None:
                    break
                if raw_chunk_size == 0xFFFFFFFF and (not is_rf64 or ds64_data_size is None):
                    break
                next_pos = chunk_start + eff_chunk_size + (eff_chunk_size & 1)
                if next_pos < chunk_start or next_pos >= file_size:
                    break
                fh.seek(next_pos)
            else:
                next_pos = chunk_start + eff_chunk_size + (eff_chunk_size & 1)
                if next_pos < chunk_start or next_pos >= file_size:
                    break
                fh.seek(next_pos)

        if fmt_info is None:
            raise ValueError("WAV file missing fmt chunk")
        if data_offset is None or data_size is None:
            raise ValueError("WAV file missing data chunk")

        effective_format, channels, rate, sampwidth = fmt_info
        frame_bytes = sampwidth * channels
        available_bytes = max(0, file_size - data_offset)
        if data_size == 0xFFFFFFFF and (not is_rf64 or ds64_data_size is None):
            declared_bytes = available_bytes
        else:
            declared_bytes = min(data_size, available_bytes)

        max_frames = int(math.ceil(rate * max_seconds))
        max_bytes_by_time = max_frames * frame_bytes
        bytes_to_read = min(declared_bytes, max_bytes_by_time, MAX_WAV_READ_BYTES)
        if bytes_to_read < frame_bytes:
            raise ValueError("WAV file contains no complete audio frames")

        fh.seek(data_offset)
        raw = fh.read(bytes_to_read)

    # Trim any trailing truncated frame so frombuffer/reshape never fail on short files.
    usable = (len(raw) // frame_bytes) * frame_bytes
    if usable == 0:
        raise ValueError("WAV file contains no complete audio frames")
    if usable != len(raw):
        raw = raw[:usable]

    if effective_format == 1:
        if sampwidth == 1:
            samples = (np.frombuffer(raw, dtype=np.uint8).astype(np.float32) - np.float32(128.0)) * np.float32(
                1.0 / 128.0
            )
        elif sampwidth == 2:
            samples = np.frombuffer(raw, dtype="<i2").astype(np.float32)
            samples *= np.float32(1.0 / 32768.0)
        elif sampwidth == 3:
            raw_u8 = np.frombuffer(raw, dtype=np.uint8).reshape(-1, 3)
            padded_i32 = np.zeros((raw_u8.shape[0], 4), dtype=np.uint8)
            padded_i32[:, 1:4] = raw_u8
            samples = padded_i32.view("<i4").ravel().astype(np.float32)
            samples *= np.float32(1.0 / 2147483648.0)
        elif sampwidth == 4:
            samples = np.frombuffer(raw, dtype="<i4").astype(np.float32)
            samples *= np.float32(1.0 / 2147483648.0)
        else:
            raise ValueError(f"unsupported PCM WAV sample width: {sampwidth} bytes")
    elif effective_format == 3:
        if sampwidth == 4:
            samples = np.frombuffer(raw, dtype="<f4").astype(np.float32, copy=True)
        elif sampwidth == 8:
            samples = np.frombuffer(raw, dtype="<f8").astype(np.float32)
        else:
            raise ValueError(f"unsupported IEEE float WAV sample width: {sampwidth} bytes")
        if not np.all(np.isfinite(samples)):
            raise ValueError("audio contains non-finite samples")
    else:
        raise ValueError(f"unsupported WAV audio format: {effective_format}")

    if channels > 1:
        samples = samples.reshape(-1, channels).mean(axis=1, dtype=np.float64).astype(np.float32)
        if not np.all(np.isfinite(samples)):
            raise ValueError("audio contains non-finite samples")

    if rate != AUDIO_SAMPLE_RATE:
        samples = _resample_audio(samples, rate, AUDIO_SAMPLE_RATE)
        if not np.all(np.isfinite(samples)):
            raise ValueError("audio contains non-finite samples")

    return samples


def _is_lock_contention(exc: OSError) -> bool:
    if isinstance(exc, BlockingIOError):
        return True
    contention_errnos = {errno.EACCES, errno.EAGAIN, errno.EDEADLK}
    ewouldblock = getattr(errno, "EWOULDBLOCK", None)
    if ewouldblock is not None:
        contention_errnos.add(ewouldblock)
    if exc.errno in contention_errnos:
        return True
    if getattr(exc, "winerror", None) in (32, 33):  # ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION
        return True
    return False


@contextlib.contextmanager
def _file_lock(lock_path: Path, timeout_seconds: float = 180.0) -> Iterator[None]:
    """Cross-process exclusive file lock (POSIX `fcntl.flock`, Windows `msvcrt.locking`)."""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fh = open(lock_path, "a+b")
    locked = False
    try:
        if os.name == "nt":
            import msvcrt

            deadline = time.monotonic() + timeout_seconds
            while True:
                # Lock byte 0 directly without pre-writing so concurrent workers never race on write().
                fh.seek(0)
                try:
                    msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
                    locked = True
                    break
                except OSError as exc:
                    if not _is_lock_contention(exc):
                        raise
                    if time.monotonic() >= deadline:
                        raise TimeoutError(f"timed out waiting for cache lock: {lock_path}")
                    time.sleep(0.1)
        else:
            import fcntl

            deadline = time.monotonic() + timeout_seconds
            while True:
                try:
                    fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    locked = True
                    break
                except OSError as exc:
                    if not _is_lock_contention(exc):
                        raise
                    if time.monotonic() >= deadline:
                        raise TimeoutError(f"timed out waiting for cache lock: {lock_path}")
                    time.sleep(0.05)
        yield
    finally:
        if locked:
            try:
                if os.name == "nt":
                    import msvcrt

                    fh.seek(0)
                    msvcrt.locking(fh.fileno(), msvcrt.LK_UNLCK, 1)
                else:
                    import fcntl

                    fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
        fh.close()


def _parse_max_non_pinned_stages(override: int | None) -> int:
    if override is not None:
        return max(2, int(override))
    raw = os.environ.get("DIGUP_NPU_MAX_STAGES", "").strip()
    if raw:
        try:
            return max(2, int(raw))
        except ValueError:
            pass
    return DEFAULT_MAX_NON_PINNED_STAGES


class OpenVINONPUEmbedder:
    """EmbeddingGemma 2 running on Intel NPU or Intel GPU via native OpenVINO static ONNX graphs."""

    def __init__(
        self,
        model_dir: str,
        text_only: bool,
        cache_dir: str | None = None,
        max_non_pinned_stages: int | None = None,
        device: str | None = None,
    ) -> None:
        import openvino as ov
        from tokenizers import Tokenizer

        self.text_only = text_only
        self.model_dir = resolve_model_dir(model_dir)
        self._validate_model_files(text_only)

        self.cache_root = Path(cache_dir) if cache_dir else None
        if self.cache_root is not None:
            self.cache_root.mkdir(parents=True, exist_ok=True)

        self._max_non_pinned_stages = _parse_max_non_pinned_stages(max_non_pinned_stages)
        self._started_monotonic = time.monotonic()
        self._openvino_version: str | None = getattr(ov, "__version__", None)

        self.core = ov.Core()
        available_devices = list(self.core.available_devices)
        target = _resolve_requested_device(device)
        if _is_gpu_device(target):
            resolved = _resolve_intel_gpu_device(self.core, available_devices, target)
            if resolved is None:
                raise RuntimeError(
                    f"Intel GPU OpenVINO device '{target}' is not available (devices: {available_devices})"
                )
        elif target == "AUTO":
            resolved = _resolve_openvino_device(available_devices, "NPU") or _resolve_intel_gpu_device(
                self.core, available_devices, "GPU"
            )
            if resolved is None:
                raise RuntimeError(
                    f"no Intel NPU or Intel GPU reported by OpenVINO (devices: {available_devices})"
                )
        else:
            resolved = _resolve_openvino_device(available_devices, target)
            if resolved is None:
                raise RuntimeError(
                    f"OpenVINO device '{target}' is not available (devices: {available_devices})"
                )
        self.device = resolved
        self._device_supported_props: dict[str, dict[str, str]] = {}
        self._device_name: str | None = None
        self._device_arch: str | None = None
        self._device_type: str | None = None
        self._driver_version: str | None = None
        self._npu_total_mem_bytes: int | None = None
        self._gpu_total_mem_bytes: int | None = None
        self._init_device_metadata()

        started = time.perf_counter()
        self.tokenizer = Tokenizer.from_file(str(self.model_dir / "tokenizer.json"))
        self._pad_id, self._added_specials, self._specials = configure_tokenizer(self.tokenizer)
        self._forbidden_special_ids = frozenset(self._specials.values())

        self._stages: OrderedDict[str, tuple[Any, Any]] = OrderedDict()
        self._stage_outputs: dict[str, dict[Any, Any]] = {}
        self._stage_input_views: dict[str, dict[str, Any]] = {}
        self._stage_devices: dict[str, str] = {}
        self._zero_copy_bindings: dict[tuple[str, str], str] = {}
        self._stage_orig_feature_tensors: dict[tuple[str, str], Any] = {}
        self._media_prompt_cache: dict[tuple[str, int], tuple[Any, Any]] = {}
        self._text_staging: dict[int, tuple[Any, Any]] = {}
        self._vision_staging: dict[int, Any] = {}

        # Live telemetry state.
        self._stage_stats: dict[str, dict[str, Any]] = {}
        self._eviction_count: int = 0
        self._cache_purges_total: int = 0
        self._requests_total: int = 0
        self._items_total: int = 0
        self._item_errors_total: int = 0
        self._req_compile_ms: float = 0.0
        self._last_timing_ms: dict[str, float] | None = None

        # Compile the query text graph up front and keep it pinned (fast on cold start, ~40 ms from blob cache).
        # Document, vision, and audio stages compile lazily and are LRU-evicted to keep RAM bounded.
        self._load_stage("text_q32", "model_text_q32.onnx", allow_cpu_fallback=False)

        # Warm up query pipeline on target device and verify it yields a valid finite unit vector.
        warm_vecs, warm_errs = self.embed_texts(["task: search result | query: warm up"])
        if not warm_vecs or warm_errs[0] is not None or warm_vecs[0] is None:
            raise RuntimeError(f"query warmup failed: {warm_errs[0] if warm_errs else 'no output'}")

        # Reset RPC request counters after internal startup warmup.
        self._requests_total = 0
        self._items_total = 0
        self._item_errors_total = 0
        self._last_timing_ms = None

        self._load_seconds = round(time.perf_counter() - started, 2)
        script_file = globals().get("__file__")
        script_label = str(Path(script_file).resolve()) if script_file else "?"
        log(
            f"ready in {self._load_seconds} s ({'text-only' if text_only else 'full'}, "
            f"device={self.device}, dir={self.model_dir.name}, cache={self.cache_root}, script={script_label})"
        )

    def _init_device_metadata(self) -> None:
        try:
            val = self.core.get_property(self.device, "FULL_DEVICE_NAME")
            if val is not None:
                self._device_name = str(val)
        except Exception:
            pass
        try:
            val = self.core.get_property(self.device, "DEVICE_ARCHITECTURE")
            if val is not None:
                self._device_arch = str(val)
        except Exception:
            pass
        supported = self._supported_properties(self.device)
        if "NPU_DRIVER_VERSION" in supported:
            try:
                val = self.core.get_property(self.device, "NPU_DRIVER_VERSION")
                if val is not None:
                    self._driver_version = str(val)
            except Exception:
                pass
        if "NPU_DEVICE_TOTAL_MEM_SIZE" in supported:
            try:
                self._npu_total_mem_bytes = _safe_int(
                    self.core.get_property(self.device, "NPU_DEVICE_TOTAL_MEM_SIZE")
                )
            except Exception:
                pass
        self._device_type = _read_device_type(self.core, self.device, supported, self._device_name)
        self._gpu_total_mem_bytes = _read_gpu_total_mem_bytes(self.core, self.device, supported)

    def _supported_properties(self, device: str) -> dict[str, str]:
        cached = self._device_supported_props.get(device)
        if cached is not None:
            return cached
        props = _get_supported_properties(self.core, device)
        self._device_supported_props[device] = props
        return props

    def _get_stage_stat(self, stage_name: str) -> dict[str, Any]:
        stat = self._stage_stats.get(stage_name)
        if stat is None:
            stat = {
                "device": self._stage_devices.get(stage_name, self.device),
                "cache_status": "disabled",
                "cache_bytes": 0,
                "compile_count": 0,
                "compile_ms_last": 0.0,
                "infer_count": 0,
                "infer_ms_total": 0.0,
                "infer_ms_last": 0.0,
                "preprocess_ms_total": 0.0,
                "error_count": 0,
            }
            self._stage_stats[stage_name] = stat
        return stat

    def _record_infer(self, stage_name: str, infer_ms: float) -> None:
        stat = self._get_stage_stat(stage_name)
        stat["infer_count"] += 1
        stat["infer_ms_total"] += infer_ms
        stat["infer_ms_last"] = infer_ms

    def _record_preprocess(self, stage_name: str, preprocess_ms: float) -> None:
        stat = self._get_stage_stat(stage_name)
        stat["preprocess_ms_total"] += preprocess_ms

    def _record_stage_error(self, stage_name: str) -> None:
        stat = self._get_stage_stat(stage_name)
        stat["error_count"] += 1

    @property
    def info(self) -> dict[str, Any]:
        stages_snapshot: dict[str, dict[str, Any]] = {}
        for name, stat in self._stage_stats.items():
            infer_count = int(stat["infer_count"])
            infer_total = float(stat["infer_ms_total"])
            stages_snapshot[name] = {
                "device": self._stage_devices.get(name, stat["device"]),
                "resident": name in self._stages,
                "cache_status": stat["cache_status"],
                "cache_bytes": int(stat["cache_bytes"]),
                "compile_count": int(stat["compile_count"]),
                "compile_ms_last": round(float(stat["compile_ms_last"]), 2),
                "infer_count": infer_count,
                "infer_ms_total": round(infer_total, 2),
                "infer_ms_last": round(float(stat["infer_ms_last"]), 2),
                "infer_ms_avg": round(infer_total / infer_count, 2) if infer_count > 0 else 0.0,
                "preprocess_ms_total": round(float(stat["preprocess_ms_total"]), 2),
                "error_count": int(stat["error_count"]),
            }

        npu_alloc_mem: int | None = None
        if "NPU_DEVICE_ALLOC_MEM_SIZE" in self._supported_properties(self.device):
            try:
                npu_alloc_mem = _safe_int(self.core.get_property(self.device, "NPU_DEVICE_ALLOC_MEM_SIZE"))
            except Exception:
                npu_alloc_mem = None

        cpu_fallback_stages = (
            []
            if _is_cpu_device(self.device)
            else sorted(name for name, dev in self._stage_devices.items() if _is_cpu_device(dev))
        )

        return {
            "model": "google/embeddinggemma-2",
            "revision": MODEL_REVISION,
            "runtime": RUNTIME_TAG,
            "dtype": DTYPE_TAG,
            "dim": DIM,
            "text_only": self.text_only,
            "load_seconds": self._load_seconds,
            "stage_devices": dict(self._stage_devices),
            "telemetry": {
                "stages": stages_snapshot,
                "residency": {
                    "resident_stages": list(self._stages.keys()),
                    "pinned_stages": sorted(PINNED_STAGES),
                    "max_non_pinned_stages": self._max_non_pinned_stages,
                    "eviction_count": self._eviction_count,
                    "cache_purges_total": self._cache_purges_total,
                },
                "device_health": {
                    "device": self.device,
                    "device_name": self._device_name,
                    "device_arch": self._device_arch,
                    "device_type": self._device_type,
                    "driver_version": self._driver_version,
                    "openvino_version": self._openvino_version,
                    "npu_alloc_mem_bytes": npu_alloc_mem,
                    "npu_total_mem_bytes": self._npu_total_mem_bytes,
                    "gpu_total_mem_bytes": self._gpu_total_mem_bytes,
                    "rss_bytes": _process_rss_bytes(),
                    "uptime_seconds": round(time.monotonic() - self._started_monotonic, 2),
                    "requests_total": self._requests_total,
                    "items_total": self._items_total,
                    "item_errors_total": self._item_errors_total,
                    "cpu_fallback_stages": cpu_fallback_stages,
                },
            },
        }

    def _validate_model_files(self, text_only: bool) -> None:
        required = REQUIRED_TEXT_FILES if text_only else (REQUIRED_TEXT_FILES + REQUIRED_MULTIMODAL_FILES)
        missing = [name for name in required if not (self.model_dir / name).is_file()]
        if missing:
            raise FileNotFoundError(
                f"missing required OpenVINO model file(s) in {self.model_dir}: {', '.join(missing)}"
            )

    def _stage_cache_dir(self, stage_name: str, device: str, use_cache: bool = True) -> Path | None:
        if not use_cache or self.cache_root is None:
            return None
        dev = "".join(ch if ch.isalnum() else "_" for ch in device)
        path = self.cache_root / f"{MODEL_REVISION[:12]}-{dev}-{stage_name}"
        path.mkdir(parents=True, exist_ok=True)
        return path

    @staticmethod
    def _purge_stage_cache(stage_cache: Path) -> int:
        removed = 0
        for entry in list(stage_cache.iterdir()):
            try:
                if entry.is_dir() and not entry.is_symlink():
                    shutil.rmtree(entry)
                    removed += 1
                else:
                    entry.unlink()
                    removed += 1
            except OSError:
                pass
        return removed

    @staticmethod
    def _has_cache_entries(stage_cache: Path) -> bool:
        try:
            return any(stage_cache.iterdir())
        except OSError:
            return False

    @staticmethod
    def _dir_bytes(path: Path | None) -> int:
        if path is None or not path.is_dir():
            return 0
        total = 0
        try:
            for entry in path.rglob("*"):
                if entry.is_file():
                    try:
                        total += entry.stat().st_size
                    except OSError:
                        pass
        except OSError:
            pass
        return total

    def _build_compile_config(self, stage_name: str, device: str, stage_cache: Path | None) -> dict[str, Any]:
        config: dict[str, Any] = {}
        supported = self._supported_properties(device)

        if _is_writable_property(supported, "PERFORMANCE_HINT"):
            config["PERFORMANCE_HINT"] = "LATENCY"

        if _is_cpu_device(device):
            if _is_writable_property(supported, "NUM_STREAMS"):
                config["NUM_STREAMS"] = "1"
            if _is_writable_property(supported, "PERFORMANCE_HINT_NUM_REQUESTS"):
                config["PERFORMANCE_HINT_NUM_REQUESTS"] = 1
        elif _is_npu_device(device):
            is_interactive = stage_name == "text_q32" or self.text_only
            if _is_writable_property(supported, "WORKLOAD_TYPE"):
                # OpenVINO ov::WorkloadType only accepts DEFAULT or EFFICIENT (never BACKGROUND).
                wl_env = os.environ.get("DIGUP_NPU_WORKLOAD", "").strip().upper()
                if wl_env in ("DEFAULT", "EFFICIENT"):
                    config["WORKLOAD_TYPE"] = wl_env
                else:
                    config["WORKLOAD_TYPE"] = "DEFAULT" if is_interactive else "EFFICIENT"
            if (
                is_interactive
                and _is_writable_property(supported, "NPU_TURBO")
                and os.environ.get("DIGUP_NPU_TURBO", "").strip().lower() in ("1", "true", "yes", "on")
            ):
                config["NPU_TURBO"] = "YES"
        elif _is_gpu_device(device):
            # EmbeddingGemma 2 activations overflow float16 (OpenVINO GPU's default); force f32 activations.
            if _is_writable_property(supported, "INFERENCE_PRECISION_HINT"):
                precision = os.environ.get("DIGUP_OV_GPU_PRECISION", "").strip().lower() or "f32"
                config["INFERENCE_PRECISION_HINT"] = precision

        if stage_cache is not None and supported.get("CACHE_DIR") != "RO":
            config["CACHE_DIR"] = str(stage_cache)
            if _is_writable_property(supported, "CACHE_MODE"):
                cache_mode_env = (
                    os.environ.get("DIGUP_OPENVINO_CACHE_MODE", "").strip().upper()
                    or os.environ.get("DIGUP_NPU_CACHE_MODE", "").strip().upper()
                )
                if cache_mode_env:
                    config["CACHE_MODE"] = cache_mode_env
                elif stage_name == "text_q32":
                    config["CACHE_MODE"] = "OPTIMIZE_SPEED"

        return config

    _OPTIONAL_COMPILE_HINTS = ("WORKLOAD_TYPE", "NPU_TURBO", "CACHE_MODE", "PERFORMANCE_HINT")

    @staticmethod
    def _is_compile_option_error(exc: Exception) -> bool:
        msg = str(exc).lower()
        return any(
            marker in msg
            for marker in (
                "failed to parse",
                "unsupported workload type",
                "unsupported property",
                "property is not supported",
                "is not supported",
                "unknown property",
            )
        )

    def _compile_with_hint_fallback(self, onnx_path: Path, device: str, config: dict[str, Any], stage_name: str) -> Any:
        try:
            return self.core.compile_model(str(onnx_path), device, config)
        except Exception as exc:
            if self._is_compile_option_error(exc) and any(k in config for k in self._OPTIONAL_COMPILE_HINTS):
                trimmed = {k: v for k, v in config.items() if k not in self._OPTIONAL_COMPILE_HINTS}
                log(
                    f"stage {stage_name} compile config rejected optional hint on {device} ({exc}); "
                    f"retrying with minimal config keys {sorted(trimmed.keys())}"
                )
                return self.core.compile_model(str(onnx_path), device, trimmed)
            raise

    def _compile_on(
        self,
        onnx_path: Path,
        stage_name: str,
        device: str,
        use_cache: bool = True,
    ) -> tuple[Any, Any, str, float, int]:
        stage_cache = self._stage_cache_dir(stage_name, device, use_cache=use_cache)
        config = self._build_compile_config(stage_name, device, stage_cache)
        t0 = time.perf_counter()
        cache_status = "disabled"

        if stage_cache is None:
            compiled = self._compile_with_hint_fallback(onnx_path, device, config, stage_name)
        else:
            lock_path = stage_cache.parent / f".{stage_cache.name}.lock"
            with _file_lock(lock_path):
                had_cached_files = self._has_cache_entries(stage_cache)
                try:
                    # Compiling straight from path lets OpenVINO load cached .blob/.cl_cache files without reading .onnx_data.
                    compiled = self._compile_with_hint_fallback(onnx_path, device, config, stage_name)
                    cache_status = "hit" if had_cached_files else "miss_compiled"
                except Exception as first_error:
                    purged = self._purge_stage_cache(stage_cache)
                    if not had_cached_files:
                        raise
                    self._cache_purges_total += 1
                    remaining = self._has_cache_entries(stage_cache)
                    if remaining:
                        retry_config = {k: v for k, v in config.items() if k not in ("CACHE_DIR", "CACHE_MODE")}
                        log(
                            f"stage {stage_name} failed to load cached blob on {device} ({first_error}); "
                            f"purged {purged} entry(ies) with locked file(s) remaining, retrying without CACHE_DIR"
                        )
                    else:
                        retry_config = config
                        log(
                            f"stage {stage_name} failed to load cached blob on {device} ({first_error}); "
                            f"purged {purged} file(s) and retrying once"
                        )
                    try:
                        compiled = self._compile_with_hint_fallback(onnx_path, device, retry_config, stage_name)
                        cache_status = "purged_recompiled"
                    except BaseException:
                        if "CACHE_DIR" in retry_config:
                            self._purge_stage_cache(stage_cache)
                        raise
                except BaseException:
                    # Clean up torn/partial cache files if terminated (SIGTERM/SIGINT -> SystemExit) mid cold compile.
                    if not had_cached_files:
                        self._purge_stage_cache(stage_cache)
                    raise

        req = compiled.create_infer_request()
        elapsed = time.perf_counter() - t0
        compile_ms = elapsed * 1000.0
        cache_bytes = self._dir_bytes(stage_cache)
        log(f"stage {stage_name} ready on {device} in {elapsed:.2f} s")
        return compiled, req, cache_status, compile_ms, cache_bytes

    def _prepare_stage_io(self, stage_name: str, req: Any) -> None:
        """Cache pre-allocated writable InferRequest tensor views when shapes/dtypes match."""
        np = _np()
        spec = _STAGE_INPUT_SPECS.get(stage_name)
        if not spec:
            return
        views: dict[str, Any] = {}
        try:
            for port_name, (expected_shape, expected_dtype_name) in spec.items():
                tensor = req.get_tensor(port_name)
                data = getattr(tensor, "data", None)
                if not isinstance(data, np.ndarray) or not data.flags.writeable:
                    return
                if data.shape != expected_shape:
                    return
                expected_dtype = np.dtype(expected_dtype_name)
                if data.dtype != expected_dtype:
                    if not (expected_dtype == np.dtype("int64") and data.dtype == np.dtype("int32")):
                        return
                views[port_name] = data

            if stage_name.startswith("image_text_"):
                feat_name = "image_features"
            elif stage_name == "audio_text_250":
                feat_name = "audio_features"
            else:
                feat_name = None

            if feat_name is not None:
                try:
                    feat_tensor = req.get_tensor(feat_name)
                    feat_data = getattr(feat_tensor, "data", None)
                    if (
                        isinstance(feat_data, np.ndarray)
                        and feat_data.flags.writeable
                        and feat_data.dtype == np.dtype("float32")
                    ):
                        views[feat_name] = feat_data
                except Exception:
                    pass
        except Exception:
            return
        self._stage_input_views[stage_name] = views

    def _can_async(self, stage_name: str, req: Any) -> bool:
        return (
            stage_name in self._stage_input_views
            and callable(getattr(req, "start_async", None))
            and callable(getattr(req, "wait", None))
        )

    @staticmethod
    def _copy_into_view(dst: Any, src: Any) -> None:
        np = _np()
        if dst.dtype == src.dtype:
            np.copyto(dst, src)
        else:
            dst[:] = src.astype(dst.dtype, copy=False)

    def _restore_zero_copy_tensor(self, txt_stage: str, feat_input_name: str) -> None:
        """Restore a fusion stage's original input tensor so evicted encoder tensors are released and views stay coherent."""
        for pair_key, bound_feat in list(self._zero_copy_bindings.items()):
            if pair_key[1] == txt_stage and bound_feat == feat_input_name:
                self._zero_copy_bindings.pop(pair_key, None)

        orig_tensor = self._stage_orig_feature_tensors.pop((txt_stage, feat_input_name), None)
        if orig_tensor is None:
            return
        stage_pair = self._stages.get(txt_stage)
        if stage_pair is None:
            return
        _compiled, txt_req = stage_pair
        try:
            txt_req.set_tensor(feat_input_name, orig_tensor)
            views = self._stage_input_views.get(txt_stage)
            orig_data = getattr(orig_tensor, "data", None)
            if views is not None and orig_data is not None:
                views[feat_input_name] = orig_data
        except Exception:
            # Invalidate all cached views for this stage so fallback dict-form infer() cannot detach surviving views.
            self._stage_input_views.pop(txt_stage, None)

    def _unbind_stage_zero_copy(self, stage_name: str) -> None:
        """Detach any zero-copy handoff involving `stage_name`, restoring the fusion stage's original input tensor."""
        affected = [
            (pair_key, feat_name)
            for pair_key, feat_name in list(self._zero_copy_bindings.items())
            if stage_name in pair_key
        ]
        for pair_key, feat_name in affected:
            self._zero_copy_bindings.pop(pair_key, None)
            self._restore_zero_copy_tensor(pair_key[1], feat_name)
        for key in list(self._stage_orig_feature_tensors.keys()):
            if key[0] == stage_name:
                self._restore_zero_copy_tensor(key[0], key[1])

    def _ensure_zero_copy_handoff(
        self,
        enc_stage: str,
        enc_req: Any,
        enc_out_port: Any,
        txt_stage: str,
        txt_req: Any,
        feat_input_name: str,
    ) -> bool:
        """Bind encoder output tensor directly onto fusion stage input when on the same device."""
        pair_key = (enc_stage, txt_stage)
        if self._zero_copy_bindings.get(pair_key) == feat_input_name:
            return True
        if (
            enc_stage not in self._stage_input_views
            or txt_stage not in self._stage_input_views
            or self._stage_devices.get(enc_stage) != self._stage_devices.get(txt_stage)
            or not callable(getattr(txt_req, "set_tensor", None))
        ):
            self._restore_zero_copy_tensor(txt_stage, feat_input_name)
            return False
        np = _np()
        try:
            enc_tensor = enc_req.get_tensor(enc_out_port)
            txt_tensor = txt_req.get_tensor(feat_input_name)
            enc_data = getattr(enc_tensor, "data", None)
            txt_data = getattr(txt_tensor, "data", None)
            if (
                isinstance(enc_data, np.ndarray)
                and isinstance(txt_data, np.ndarray)
                and enc_data.shape == txt_data.shape
                and enc_data.dtype == txt_data.dtype
            ):
                orig_key = (txt_stage, feat_input_name)
                if orig_key not in self._stage_orig_feature_tensors:
                    self._stage_orig_feature_tensors[orig_key] = txt_tensor
                txt_req.set_tensor(feat_input_name, enc_tensor)
                self._zero_copy_bindings[pair_key] = feat_input_name
                return True
        except Exception:
            self._restore_zero_copy_tensor(txt_stage, feat_input_name)
            return False
        self._restore_zero_copy_tensor(txt_stage, feat_input_name)
        return False

    def _evict_for_stages(self, needed: tuple[str, ...]) -> None:
        """LRU-evict idle non-pinned stages BEFORE compiling new stages so peak RAM stays bounded."""
        needed_set = set(needed)
        for name in needed:
            if name in self._stages and name not in PINNED_STAGES:
                self._stages.move_to_end(name)

        missing = [name for name in needed if name not in self._stages and name not in PINNED_STAGES]
        if not missing:
            return

        non_pinned_count = sum(1 for name in self._stages if name not in PINNED_STAGES)
        evicted: list[str] = []
        while non_pinned_count + len(missing) > self._max_non_pinned_stages:
            victim = next((n for n in self._stages if n not in PINNED_STAGES and n not in needed_set), None)
            if victim is None:
                break
            self._unbind_stage_zero_copy(victim)
            del self._stages[victim]
            self._stage_outputs.pop(victim, None)
            self._stage_input_views.pop(victim, None)
            evicted.append(victim)
            non_pinned_count -= 1

        if evicted:
            self._eviction_count += len(evicted)
            gc.collect()
            log(f"evicted idle stage(s): {', '.join(evicted)} (resident={list(self._stages.keys())})")

    def _load_stage(self, stage_name: str, filename: str, allow_cpu_fallback: bool) -> tuple[Any, Any]:
        if stage_name in self._stages:
            if stage_name not in PINNED_STAGES:
                self._stages.move_to_end(stage_name)
            return self._stages[stage_name]

        onnx_path = self.model_dir / filename
        if not onnx_path.is_file():
            raise FileNotFoundError(f"missing OpenVINO ONNX graph: {onnx_path}")

        if stage_name not in PINNED_STAGES:
            self._evict_for_stages((stage_name,))

        try:
            compiled, req, cache_status, compile_ms, cache_bytes = self._compile_on(
                onnx_path, stage_name, self.device, use_cache=True
            )
            device_used = self.device
        except Exception as error:
            if not allow_cpu_fallback or _is_cpu_device(self.device):
                raise
            log(f"stage {stage_name} failed on {self.device} ({error}); falling back to OpenVINO CPU")
            # Do not write CPU fallback blobs into CACHE_DIR so cached NPU stage inspection stays accurate.
            compiled, req, _status, compile_ms, cache_bytes = self._compile_on(
                onnx_path, stage_name, "CPU", use_cache=False
            )
            device_used = "CPU"
            cache_status = "cpu_fallback"

        self._unbind_stage_zero_copy(stage_name)
        pair = (compiled, req)
        self._stages[stage_name] = pair
        self._stage_outputs[stage_name] = {}
        self._stage_input_views.pop(stage_name, None)
        self._stage_devices[stage_name] = device_used
        self._prepare_stage_io(stage_name, req)

        stat = self._get_stage_stat(stage_name)
        stat["device"] = device_used
        stat["cache_status"] = cache_status
        stat["cache_bytes"] = cache_bytes
        stat["compile_count"] += 1
        stat["compile_ms_last"] = compile_ms
        self._req_compile_ms += compile_ms
        return pair

    def _stage_output(self, stage_name: str, compiled: Any, key: Any) -> Any:
        ports = self._stage_outputs.setdefault(stage_name, {})
        port = ports.get(key)
        if port is None:
            port = compiled.output(key)
            ports[key] = port
        return port

    def _cached_media_prompt(
        self,
        stage_name: str,
        specials: tuple[int, int, int, int, int],
        valid_tokens: int,
        length: int,
    ) -> tuple[np.ndarray, np.ndarray]:
        key = (stage_name, valid_tokens)
        cached = self._media_prompt_cache.get(key)
        if cached is not None:
            return cached
        prompt = build_media_prompt(specials, valid_tokens, length, pad_id=self._pad_id)
        if len(self._media_prompt_cache) >= 512:
            self._media_prompt_cache.clear()
        self._media_prompt_cache[key] = prompt
        return prompt

    def _get_text_staging(self, length: int) -> tuple[np.ndarray, np.ndarray]:
        buf = self._text_staging.get(length)
        if buf is None:
            np = _np()
            buf = (np.empty((1, length), dtype=np.int64), np.empty((1, length), dtype=np.int64))
            self._text_staging[length] = buf
        return buf

    def _get_vision_staging(self, soft_tokens: int) -> np.ndarray:
        buf = self._vision_staging.get(soft_tokens)
        if buf is None:
            np = _np()
            max_patches = soft_tokens * VISION_POOL * VISION_POOL
            buf = np.zeros((1, max_patches, VISION_PATCH_DIM), dtype=np.float32)
            self._vision_staging[soft_tokens] = buf
        return buf

    def _extract_sentence_embedding(self, stage_name: str, compiled: Any, req: Any) -> np.ndarray:
        np = _np()
        port = self._stage_output(stage_name, compiled, "sentence_embedding")
        out = req.get_tensor(port).data
        vec = np.asarray(out, dtype=np.float64).reshape(-1)
        if vec.size != DIM:
            raise RuntimeError(f"unexpected embedding dim {vec.size} (expected {DIM})")
        return _l2_normalize(vec)

    def _encode_texts_batch(self, texts: list[str]) -> tuple[list[Any | None], list[str | None]]:
        """Tokenize a list of texts using Rust `encode_batch` when available, with per-item fallback."""
        encs: list[Any | None] = [None] * len(texts)
        tok_errors: list[str | None] = [None] * len(texts)

        if len(texts) > 1 and callable(getattr(self.tokenizer, "encode_batch", None)):
            try:
                if getattr(self.tokenizer, "encode_special_tokens", None) is False:
                    try:
                        self.tokenizer.encode_special_tokens = True
                    except Exception:
                        pass
                cleaned = [sanitize_text(t, max_chars=MAX_TEXT_CHARS) for t in texts]
                raw_encs = self.tokenizer.encode_batch(cleaned, add_special_tokens=False)
                if len(raw_encs) != len(texts):
                    raise RuntimeError(f"encode_batch returned {len(raw_encs)} items for {len(texts)} inputs")
                for idx, (clean, raw_enc) in enumerate(zip(cleaned, raw_encs)):
                    encs[idx] = _filter_encoding_forbidden(
                        self.tokenizer,
                        clean,
                        raw_enc,
                        self._forbidden_special_ids,
                        max_tokens=TEXT_MAX_TOKENS,
                    )
                return encs, tok_errors
            except Exception as batch_error:
                log(f"encode_batch failed ({type(batch_error).__name__}: {batch_error}); falling back to per-item")

        for idx, text in enumerate(texts):
            try:
                encs[idx] = _encode_user_text(
                    self.tokenizer,
                    text,
                    forbidden_ids=self._forbidden_special_ids,
                    max_tokens=TEXT_MAX_TOKENS,
                )
            except Exception as error:
                log(f"text item {idx} tokenization failed: {type(error).__name__}: {error}")
                tok_errors[idx] = _format_error(error, 300)
        return encs, tok_errors

    def embed_texts(self, texts: list[str]) -> tuple[list[np.ndarray | None], list[str | None]]:
        t_start = time.perf_counter()
        self._requests_total += 1
        self._req_compile_ms = 0.0
        if not texts:
            self._last_timing_ms = {"total_ms": 0.0, "preprocess_ms": 0.0, "compile_ms": 0.0, "infer_ms": 0.0}
            return [], []

        t_tok0 = time.perf_counter()
        encs, tok_errors = self._encode_texts_batch(texts)
        preprocess_ms = (time.perf_counter() - t_tok0) * 1000.0
        infer_ms = 0.0

        vectors: list[np.ndarray | None] = [None] * len(texts)
        errors: list[str | None] = list(tok_errors)
        pending: tuple[int, str, Any, Any, float] | None = None

        def _finish_pending() -> None:
            nonlocal pending, infer_ms
            if pending is None:
                return
            p_idx, p_stage, p_compiled, p_req, p_t0 = pending
            pending = None
            try:
                p_req.wait()
                dt_ms = (time.perf_counter() - p_t0) * 1000.0
                infer_ms += dt_ms
                self._record_infer(p_stage, dt_ms)
                vectors[p_idx] = self._extract_sentence_embedding(p_stage, p_compiled, p_req)
                errors[p_idx] = None
            except Exception as error:
                log(f"text item {p_idx} failed: {type(error).__name__}: {error}")
                self._record_stage_error(p_stage)
                vectors[p_idx] = None
                errors[p_idx] = _format_error(error, 300)

        try:
            for idx, enc in enumerate(encs):
                if enc is None:
                    self._record_stage_error("text_doc")
                    continue

                total_tokens = len(enc.ids) + self._added_specials
                use_query = total_tokens <= QUERY_LEN
                if use_query:
                    stage_name = "text_q32"
                    filename = "model_text_q32.onnx"
                    length = QUERY_LEN
                else:
                    stage_name = "text_d256"
                    filename = "model_text_d256.onnx"
                    length = DOC_LEN

                # Never evict or recompile while an async inference is in flight.
                if pending is not None and stage_name not in self._stages:
                    _finish_pending()

                # Stage loading errors are fatal to the request; inference/output errors are isolated per item.
                compiled, req = self._load_stage(stage_name, filename, allow_cpu_fallback=False)

                try:
                    # Overflow path (> DOC_LEN tokens): prefix-preserving overlapping windows on text_d256.
                    if total_tokens > DOC_LEN:
                        t_win0 = time.perf_counter()
                        prefix_ids, body_ids = _split_text_prefix_and_body(
                            self.tokenizer,
                            texts[idx],
                            enc,
                            self._forbidden_special_ids,
                            prefix_max_tokens=TEXT_PREFIX_MAX_TOKENS,
                            max_tokens=TEXT_MAX_TOKENS,
                        )
                        windows = _build_text_windows(
                            prefix_ids,
                            body_ids,
                            DOC_LEN - self._added_specials,
                            overlap=TEXT_WINDOW_OVERLAP,
                            max_windows=TEXT_MAX_WINDOWS,
                        )
                        stage_ids, stage_mask = self._get_text_staging(DOC_LEN)
                        _finalize_encoding(
                            self.tokenizer,
                            _FilteredEncoding(windows[0][0], [1] * len(windows[0][0])),
                            DOC_LEN,
                            added=self._added_specials,
                            pad_id=self._pad_id,
                            out_ids=stage_ids,
                            out_mask=stage_mask,
                        )
                        dt_w0 = (time.perf_counter() - t_win0) * 1000.0
                        preprocess_ms += dt_w0
                        self._record_preprocess(stage_name, dt_w0)

                        # Complete any prior in-flight item before mutating InferRequest tensors.
                        if pending is not None:
                            _finish_pending()

                        in_views = self._stage_input_views.get(stage_name)
                        can_async = in_views is not None and self._can_async(stage_name, req)
                        win_vecs: list[np.ndarray] = []
                        win_weights: list[float] = []

                        for w_idx in range(len(windows)):
                            next_prepped = False
                            if in_views is not None:
                                self._copy_into_view(in_views["input_ids"], stage_ids)
                                self._copy_into_view(in_views["attention_mask"], stage_mask)
                                t_inf0 = time.perf_counter()
                                if can_async and w_idx + 1 < len(windows):
                                    req.start_async()
                                    try:
                                        # Overlap next window finalization on CPU with accelerator inference.
                                        t_nf0 = time.perf_counter()
                                        nxt_ids = windows[w_idx + 1][0]
                                        _finalize_encoding(
                                            self.tokenizer,
                                            _FilteredEncoding(nxt_ids, [1] * len(nxt_ids)),
                                            DOC_LEN,
                                            added=self._added_specials,
                                            pad_id=self._pad_id,
                                            out_ids=stage_ids,
                                            out_mask=stage_mask,
                                        )
                                        dt_nf = (time.perf_counter() - t_nf0) * 1000.0
                                        preprocess_ms += dt_nf
                                        self._record_preprocess(stage_name, dt_nf)
                                        next_prepped = True
                                    finally:
                                        req.wait()
                                else:
                                    req.infer()
                                dt_ms = (time.perf_counter() - t_inf0) * 1000.0
                            else:
                                t_inf0 = time.perf_counter()
                                self._stage_input_views.pop(stage_name, None)
                                req.infer({"input_ids": stage_ids.copy(), "attention_mask": stage_mask.copy()})
                                dt_ms = (time.perf_counter() - t_inf0) * 1000.0

                            infer_ms += dt_ms
                            self._record_infer(stage_name, dt_ms)
                            win_vecs.append(self._extract_sentence_embedding(stage_name, compiled, req))
                            win_weights.append(float(windows[w_idx][1]))

                            if w_idx + 1 < len(windows) and not next_prepped:
                                t_nf0 = time.perf_counter()
                                nxt_ids = windows[w_idx + 1][0]
                                _finalize_encoding(
                                    self.tokenizer,
                                    _FilteredEncoding(nxt_ids, [1] * len(nxt_ids)),
                                    DOC_LEN,
                                    added=self._added_specials,
                                    pad_id=self._pad_id,
                                    out_ids=stage_ids,
                                    out_mask=stage_mask,
                                )
                                dt_nf = (time.perf_counter() - t_nf0) * 1000.0
                                preprocess_ms += dt_nf
                                self._record_preprocess(stage_name, dt_nf)

                        if len(win_vecs) == 1:
                            vectors[idx] = win_vecs[0]
                        else:
                            np = _np()
                            stacked = np.stack(win_vecs, axis=0).astype(np.float64)
                            weighted = np.average(stacked, axis=0, weights=win_weights)
                            vectors[idx] = _l2_normalize(weighted)
                        errors[idx] = None
                        continue

                    t_fin0 = time.perf_counter()
                    in_views = self._stage_input_views.get(stage_name)
                    if pending is None and in_views is not None and len(texts) == 1:
                        # Single-item zero-copy finalize directly into OpenVINO pre-allocated tensors.
                        if (
                            in_views["input_ids"].dtype.name == "int64"
                            and in_views["attention_mask"].dtype.name == "int64"
                        ):
                            _finalize_encoding(
                                self.tokenizer,
                                enc,
                                length,
                                added=self._added_specials,
                                pad_id=self._pad_id,
                                out_ids=in_views["input_ids"],
                                out_mask=in_views["attention_mask"],
                            )
                        else:
                            stage_ids, stage_mask = self._get_text_staging(length)
                            _finalize_encoding(
                                self.tokenizer,
                                enc,
                                length,
                                added=self._added_specials,
                                pad_id=self._pad_id,
                                out_ids=stage_ids,
                                out_mask=stage_mask,
                            )
                            self._copy_into_view(in_views["input_ids"], stage_ids)
                            self._copy_into_view(in_views["attention_mask"], stage_mask)
                        fin_ms = (time.perf_counter() - t_fin0) * 1000.0
                        preprocess_ms += fin_ms
                        self._record_preprocess(stage_name, fin_ms)

                        t_inf0 = time.perf_counter()
                        req.infer()
                        dt_ms = (time.perf_counter() - t_inf0) * 1000.0
                        infer_ms += dt_ms
                        self._record_infer(stage_name, dt_ms)
                        vectors[idx] = self._extract_sentence_embedding(stage_name, compiled, req)
                        errors[idx] = None
                        continue

                    # Finalize into reusable staging buffers on CPU (overlaps with `pending` on NPU/GPU!).
                    stage_ids, stage_mask = self._get_text_staging(length)
                    _finalize_encoding(
                        self.tokenizer,
                        enc,
                        length,
                        added=self._added_specials,
                        pad_id=self._pad_id,
                        out_ids=stage_ids,
                        out_mask=stage_mask,
                    )
                    fin_ms = (time.perf_counter() - t_fin0) * 1000.0
                    preprocess_ms += fin_ms
                    self._record_preprocess(stage_name, fin_ms)

                    # Complete prior in-flight item before mutating InferRequest tensors.
                    if pending is not None:
                        _finish_pending()

                    if in_views is not None:
                        self._copy_into_view(in_views["input_ids"], stage_ids)
                        self._copy_into_view(in_views["attention_mask"], stage_mask)
                        if idx < len(texts) - 1 and self._can_async(stage_name, req):
                            t_inf0 = time.perf_counter()
                            req.start_async()
                            pending = (idx, stage_name, compiled, req, t_inf0)
                        else:
                            t_inf0 = time.perf_counter()
                            req.infer()
                            dt_ms = (time.perf_counter() - t_inf0) * 1000.0
                            infer_ms += dt_ms
                            self._record_infer(stage_name, dt_ms)
                            vectors[idx] = self._extract_sentence_embedding(stage_name, compiled, req)
                            errors[idx] = None
                    else:
                        t_inf0 = time.perf_counter()
                        self._stage_input_views.pop(stage_name, None)
                        req.infer({"input_ids": stage_ids.copy(), "attention_mask": stage_mask.copy()})
                        dt_ms = (time.perf_counter() - t_inf0) * 1000.0
                        infer_ms += dt_ms
                        self._record_infer(stage_name, dt_ms)
                        vectors[idx] = self._extract_sentence_embedding(stage_name, compiled, req)
                        errors[idx] = None
                except Exception as error:
                    log(f"text item {idx} failed: {type(error).__name__}: {error}")
                    self._record_stage_error(stage_name)
                    vectors[idx] = None
                    errors[idx] = _format_error(error, 300)
        finally:
            _finish_pending()

        self._items_total += len(texts)
        self._item_errors_total += sum(1 for err in errors if err is not None)
        total_ms = (time.perf_counter() - t_start) * 1000.0
        self._last_timing_ms = {
            "total_ms": round(total_ms, 2),
            "preprocess_ms": round(preprocess_ms, 2),
            "compile_ms": round(self._req_compile_ms, 2),
            "infer_ms": round(infer_ms, 2),
        }
        return vectors, errors

    def embed_images(self, paths: list[str], budget: int | None) -> tuple[list[np.ndarray | None], list[str | None]]:
        t_start = time.perf_counter()
        if self.text_only:
            raise RuntimeError("image embedding requested on a --text-only worker")
        soft_tokens = clamp_vision_budget(budget)
        self._requests_total += 1
        self._req_compile_ms = 0.0
        if not paths:
            self._last_timing_ms = {"total_ms": 0.0, "preprocess_ms": 0.0, "compile_ms": 0.0, "infer_ms": 0.0}
            return [], []

        np = _np()
        img_len = IMAGE_LEN[soft_tokens]
        vis_stage = f"vision_{soft_tokens}"
        txt_stage = f"image_text_{soft_tokens}"
        self._evict_for_stages((vis_stage, txt_stage))
        vis_compiled, vis_req = self._load_stage(
            vis_stage,
            f"vision_encoder_static_{soft_tokens}.onnx",
            allow_cpu_fallback=True,
        )
        txt_compiled, txt_req = self._load_stage(
            txt_stage,
            f"model_image_{soft_tokens}.onnx",
            allow_cpu_fallback=True,
        )
        specials = (
            self._specials["<bos>"],
            self._specials["<|image>"],
            self._specials["<|image|>"],
            self._specials["<image|>"],
            self._specials["<eos>"],
        )
        vis_out_port = self._stage_output(vis_stage, vis_compiled, 0)
        zero_copy = self._ensure_zero_copy_handoff(
            vis_stage, vis_req, vis_out_port, txt_stage, txt_req, "image_features"
        )
        vis_views = self._stage_input_views.get(vis_stage)
        txt_views = self._stage_input_views.get(txt_stage)
        vis_async = self._can_async(vis_stage, vis_req)
        staging_patches = self._get_vision_staging(soft_tokens)

        vectors: list[np.ndarray | None] = [None] * len(paths)
        errors: list[str | None] = [None] * len(paths)
        preprocess_ms = 0.0
        infer_ms = 0.0

        def _prep_one(idx: int) -> tuple[np.ndarray, np.ndarray, int] | None:
            nonlocal preprocess_ms
            t_p0 = time.perf_counter()
            try:
                out_buf = staging_patches if vis_views is not None else None
                res = preprocess_image(paths[idx], soft_tokens, out_patches=out_buf)
                dt_p = (time.perf_counter() - t_p0) * 1000.0
                preprocess_ms += dt_p
                self._record_preprocess(vis_stage, dt_p)
                return res
            except Exception as error:
                dt_p = (time.perf_counter() - t_p0) * 1000.0
                preprocess_ms += dt_p
                self._record_preprocess(vis_stage, dt_p)
                self._record_stage_error(vis_stage)
                log(f"image item {idx} ({paths[idx]!r}) failed: {type(error).__name__}: {error}")
                vectors[idx] = None
                errors[idx] = _format_error(error, 300)
                return None

        next_idx = 0
        cur_idx: int | None = None
        cur_prepped: tuple[np.ndarray, np.ndarray, int] | None = None
        while next_idx < len(paths) and cur_prepped is None:
            cand = _prep_one(next_idx)
            if cand is not None:
                cur_idx = next_idx
                cur_prepped = cand
            next_idx += 1

        while cur_idx is not None and cur_prepped is not None:
            pv, pos, valid_tokens = cur_prepped
            nxt_idx: int | None = None
            nxt_prepped: tuple[np.ndarray, np.ndarray, int] | None = None
            try:
                if vis_views is not None:
                    self._copy_into_view(vis_views["pixel_values"], pv)
                    self._copy_into_view(vis_views["pixel_position_ids"], pos)
                    t_vis0 = time.perf_counter()
                    if vis_async and next_idx < len(paths):
                        vis_req.start_async()
                        try:
                            # Overlap CPU image decode/resize for next item with NPU vision encoder.
                            cand_idx = next_idx
                            next_idx += 1
                            cand = _prep_one(cand_idx)
                            if cand is not None:
                                nxt_idx = cand_idx
                                nxt_prepped = cand
                        finally:
                            vis_req.wait()
                    else:
                        vis_req.infer()
                    dt_vis = (time.perf_counter() - t_vis0) * 1000.0
                else:
                    t_vis0 = time.perf_counter()
                    self._stage_input_views.pop(vis_stage, None)
                    vis_req.infer({"pixel_values": pv, "pixel_position_ids": pos})
                    dt_vis = (time.perf_counter() - t_vis0) * 1000.0
                infer_ms += dt_vis
                self._record_infer(vis_stage, dt_vis)

                ids, mask = self._cached_media_prompt(txt_stage, specials, valid_tokens, img_len)
                t_txt0 = time.perf_counter()
                if txt_views is not None and (zero_copy or "image_features" in txt_views):
                    self._copy_into_view(txt_views["input_ids"], ids)
                    self._copy_into_view(txt_views["attention_mask"], mask)
                    if not zero_copy:
                        vis_out = vis_req.get_tensor(vis_out_port).data
                        dst_feat = txt_views["image_features"]
                        if vis_out.shape == dst_feat.shape:
                            np.copyto(dst_feat, vis_out, casting="unsafe")
                        else:
                            np.copyto(dst_feat, vis_out.reshape(dst_feat.shape), casting="unsafe")
                    txt_req.infer()
                else:
                    feats = np.ascontiguousarray(vis_req.get_tensor(vis_out_port).data, dtype=np.float32)
                    # Dict-form infer() binds new ov.Tensors in OpenVINO, detaching any previously cached input views.
                    self._stage_input_views.pop(txt_stage, None)
                    txt_views = None
                    txt_req.infer({"input_ids": ids, "attention_mask": mask, "image_features": feats})
                dt_txt = (time.perf_counter() - t_txt0) * 1000.0
                infer_ms += dt_txt
                self._record_infer(txt_stage, dt_txt)

                vectors[cur_idx] = self._extract_sentence_embedding(txt_stage, txt_compiled, txt_req)
                errors[cur_idx] = None
            except Exception as error:
                self._record_stage_error(txt_stage)
                log(f"image item {cur_idx} ({paths[cur_idx]!r}) failed: {type(error).__name__}: {error}")
                vectors[cur_idx] = None
                errors[cur_idx] = _format_error(error, 300)

            cur_idx = nxt_idx
            cur_prepped = nxt_prepped
            while next_idx < len(paths) and cur_prepped is None:
                cand = _prep_one(next_idx)
                if cand is not None:
                    cur_idx = next_idx
                    cur_prepped = cand
                next_idx += 1

        self._items_total += len(paths)
        self._item_errors_total += sum(1 for err in errors if err is not None)
        total_ms = (time.perf_counter() - t_start) * 1000.0
        self._last_timing_ms = {
            "total_ms": round(total_ms, 2),
            "preprocess_ms": round(preprocess_ms, 2),
            "compile_ms": round(self._req_compile_ms, 2),
            "infer_ms": round(infer_ms, 2),
        }
        return vectors, errors

    def embed_audio(self, paths: list[str]) -> tuple[list[np.ndarray | None], list[str | None]]:
        t_start = time.perf_counter()
        if self.text_only:
            raise RuntimeError("audio embedding requested on a --text-only worker")
        self._requests_total += 1
        self._req_compile_ms = 0.0
        if not paths:
            self._last_timing_ms = {"total_ms": 0.0, "preprocess_ms": 0.0, "compile_ms": 0.0, "infer_ms": 0.0}
            return [], []

        np = _np()
        self._evict_for_stages(("audio_10s", "audio_text_250"))
        aud_compiled, aud_req = self._load_stage(
            "audio_10s",
            "audio_encoder_static_10s_int8.onnx",
            allow_cpu_fallback=True,
        )
        txt_compiled, txt_req = self._load_stage(
            "audio_text_250",
            "model_audio_250.onnx",
            allow_cpu_fallback=True,
        )
        specials = (
            self._specials["<bos>"],
            self._specials["<|audio>"],
            self._specials["<|audio|>"],
            self._specials["<audio|>"],
            self._specials["<eos>"],
        )
        aud_out_port = self._stage_output("audio_10s", aud_compiled, "audio_features")
        zero_copy = self._ensure_zero_copy_handoff(
            "audio_10s", aud_req, aud_out_port, "audio_text_250", txt_req, "audio_features"
        )
        aud_views = self._stage_input_views.get("audio_10s")
        txt_views = self._stage_input_views.get("audio_text_250")
        aud_async = self._can_async("audio_10s", aud_req)

        vectors: list[np.ndarray | None] = []
        errors: list[str | None] = []
        preprocess_ms = 0.0
        infer_ms = 0.0

        for idx, path in enumerate(paths):
            try:
                t_wav0 = time.perf_counter()
                samples = read_wav_mono_16k(path)
                dt_wav = (time.perf_counter() - t_wav0) * 1000.0
                preprocess_ms += dt_wav
                self._record_preprocess("audio_10s", dt_wav)

                chunks: list[np.ndarray] = []
                for start in range(0, samples.size, AUDIO_WINDOW_SAMPLES):
                    chunk = samples[start : start + AUDIO_WINDOW_SAMPLES]
                    if chunk.size <= AUDIO_HOP_LEN:
                        continue
                    chunks.append(chunk)
                    if len(chunks) >= AUDIO_MAX_WINDOWS:
                        break
                if not chunks:
                    raise ValueError("audio clip too short to embed")

                t_mel0 = time.perf_counter()
                cur_mel = compute_log_mel(chunks[0])
                dt_mel = (time.perf_counter() - t_mel0) * 1000.0
                preprocess_ms += dt_mel
                self._record_preprocess("audio_10s", dt_mel)

                window_vecs: list[np.ndarray] = []
                window_weights: list[float] = []
                for w_idx in range(len(chunks)):
                    feats_in, mask_in, valid_tokens = cur_mel
                    nxt_mel: tuple[np.ndarray, np.ndarray, int] | None = None
                    nxt_mel_err: Exception | None = None

                    if aud_views is not None:
                        self._copy_into_view(aud_views["input_features"], feats_in)
                        self._copy_into_view(aud_views["input_features_mask"], mask_in)
                        t_aud0 = time.perf_counter()
                        if aud_async and w_idx + 1 < len(chunks):
                            aud_req.start_async()
                            try:
                                # Overlap next window's log-mel computation on CPU with accelerator audio encoder.
                                t_nm0 = time.perf_counter()
                                try:
                                    nxt_mel = compute_log_mel(chunks[w_idx + 1])
                                except Exception as mel_exc:
                                    nxt_mel_err = mel_exc
                                dt_nm = (time.perf_counter() - t_nm0) * 1000.0
                                preprocess_ms += dt_nm
                                self._record_preprocess("audio_10s", dt_nm)
                            finally:
                                aud_req.wait()
                        else:
                            aud_req.infer()
                        dt_aud = (time.perf_counter() - t_aud0) * 1000.0
                    else:
                        t_aud0 = time.perf_counter()
                        self._stage_input_views.pop("audio_10s", None)
                        aud_req.infer({"input_features": feats_in, "input_features_mask": mask_in})
                        dt_aud = (time.perf_counter() - t_aud0) * 1000.0
                    infer_ms += dt_aud
                    self._record_infer("audio_10s", dt_aud)

                    ids, mask = self._cached_media_prompt("audio_text_250", specials, valid_tokens, AUDIO_LEN)
                    t_txt0 = time.perf_counter()
                    if txt_views is not None and (zero_copy or "audio_features" in txt_views):
                        self._copy_into_view(txt_views["input_ids"], ids)
                        self._copy_into_view(txt_views["attention_mask"], mask)
                        if not zero_copy:
                            aud_out = aud_req.get_tensor(aud_out_port).data
                            dst_feat = txt_views["audio_features"]
                            if aud_out.shape == dst_feat.shape:
                                np.copyto(dst_feat, aud_out, casting="unsafe")
                            else:
                                np.copyto(dst_feat, aud_out.reshape(dst_feat.shape), casting="unsafe")
                        txt_req.infer()
                    else:
                        aud_feats = np.ascontiguousarray(aud_req.get_tensor(aud_out_port).data, dtype=np.float32)
                        # Dict-form infer() binds new ov.Tensors in OpenVINO, detaching any previously cached input views.
                        self._stage_input_views.pop("audio_text_250", None)
                        txt_views = None
                        txt_req.infer({"input_ids": ids, "attention_mask": mask, "audio_features": aud_feats})
                    dt_txt = (time.perf_counter() - t_txt0) * 1000.0
                    infer_ms += dt_txt
                    self._record_infer("audio_text_250", dt_txt)

                    window_vecs.append(self._extract_sentence_embedding("audio_text_250", txt_compiled, txt_req))
                    window_weights.append(float(valid_tokens))

                    if nxt_mel_err is not None:
                        raise nxt_mel_err
                    if w_idx + 1 < len(chunks):
                        if nxt_mel is not None:
                            cur_mel = nxt_mel
                        else:
                            t_nm0 = time.perf_counter()
                            cur_mel = compute_log_mel(chunks[w_idx + 1])
                            dt_nm = (time.perf_counter() - t_nm0) * 1000.0
                            preprocess_ms += dt_nm
                            self._record_preprocess("audio_10s", dt_nm)

                if len(window_vecs) == 1:
                    vectors.append(window_vecs[0])
                else:
                    stacked = np.stack(window_vecs, axis=0).astype(np.float64)
                    weighted = np.average(stacked, axis=0, weights=window_weights)
                    vectors.append(_l2_normalize(weighted))
                errors.append(None)
            except Exception as error:
                self._record_stage_error("audio_10s")
                log(f"audio item {idx} ({path!r}) failed: {type(error).__name__}: {error}")
                vectors.append(None)
                errors.append(_format_error(error, 300))

        self._items_total += len(paths)
        self._item_errors_total += sum(1 for err in errors if err is not None)
        total_ms = (time.perf_counter() - t_start) * 1000.0
        self._last_timing_ms = {
            "total_ms": round(total_ms, 2),
            "preprocess_ms": round(preprocess_ms, 2),
            "compile_ms": round(self._req_compile_ms, 2),
            "infer_ms": round(infer_ms, 2),
        }
        return vectors, errors

    def close(self) -> None:
        for txt_stage, feat_name in list(self._stage_orig_feature_tensors.keys()):
            self._restore_zero_copy_tensor(txt_stage, feat_name)
        self._zero_copy_bindings.clear()
        self._stage_orig_feature_tensors.clear()
        self._stages.clear()
        self._stage_outputs.clear()
        self._stage_input_views.clear()
        self._media_prompt_cache.clear()
        self._text_staging.clear()
        self._vision_staging.clear()
        gc.collect()


def pack_vectors(vectors: list[Any], dim: int = DIM, errors: list[str | None] | None = None) -> str:
    """Validate shape, finiteness, and error/norm parity of every vector and base64-encode as float32 LE."""
    np = _np()
    if isinstance(dim, bool) or not isinstance(dim, int) or dim <= 0:
        raise ValueError(f"invalid embedding dim: {dim!r}")
    if errors is not None and len(errors) != len(vectors):
        raise ValueError(f"errors length {len(errors)} does not match vector count {len(vectors)}")
    if not vectors:
        return ""
    matrix = np.zeros((len(vectors), dim), dtype="<f4")
    for idx, vec in enumerate(vectors):
        err = errors[idx] if errors is not None else None
        if vec is None:
            if errors is not None and err is None:
                raise ValueError(f"vector {idx} is None without an item error")
            continue
        arr = np.asarray(vec, dtype=np.float32)
        if arr.shape != (dim,):
            raise ValueError(f"vector {idx} has shape {arr.shape}, expected ({dim},)")
        if not np.all(np.isfinite(arr)):
            raise ValueError(f"vector {idx} contains non-finite values")
        if errors is not None and err is None:
            max_abs = float(np.max(np.abs(arr)))
            if not math.isfinite(max_abs) or max_abs <= _MIN_NORM:
                raise ValueError(f"vector {idx} has zero or degenerate norm without an item error")
        matrix[idx] = arr.astype("<f4", copy=False)
    return base64.b64encode(matrix.tobytes()).decode("ascii")


def serve(embedder: Any) -> int:
    if not _safe_reply({"ready": True, "info": embedder.info}):
        return 0
    stdin_iter = iter(sys.stdin)
    while True:
        try:
            raw_line = next(stdin_iter)
        except StopIteration:
            break
        except OSError as error:
            if not _is_broken_pipe(error):
                log(f"stdin read failed: {type(error).__name__}: {error}")
            return 0
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line, parse_constant=_reject_json_constant)
        except (json.JSONDecodeError, ValueError, RecursionError) as error:
            log(f"bad json on stdin: {error}")
            if not _safe_reply({"id": None, "ok": False, "error": sanitize_text(f"bad json: {error}")[:500]}):
                return 0
            continue

        if not isinstance(req, dict):
            log(f"non-object json on stdin: {type(req).__name__}")
            if not _safe_reply({"id": None, "ok": False, "error": "request must be a JSON object"}):
                return 0
            continue

        req_id = _sanitize_req_id(req.get("id"))
        op = req.get("op")
        try:
            if op == "quit":
                _safe_reply({"id": req_id, "ok": True})
                break
            if op == "info":
                if not _safe_reply({"id": req_id, "ok": True, "info": embedder.info}):
                    return 0
                continue
            raw_inputs = req.get("inputs")
            if raw_inputs is None:
                inputs = []
            elif isinstance(raw_inputs, list):
                inputs = raw_inputs
            else:
                inputs = [raw_inputs]
            t_op0 = time.perf_counter()
            if hasattr(embedder, "_last_timing_ms"):
                embedder._last_timing_ms = None
            if op == "text":
                result = embedder.embed_texts(inputs)
                if isinstance(result, tuple) and len(result) == 2:
                    vecs, errors = result
                else:
                    vecs = result
                    errors = [None] * len(vecs)
            elif op == "image":
                vecs, errors = embedder.embed_images(inputs, req.get("budget"))
            elif op == "audio":
                vecs, errors = embedder.embed_audio(inputs)
            else:
                if not _safe_reply({"id": req_id, "ok": False, "error": sanitize_text(f"unknown op: {op}")[:500]}):
                    return 0
                continue

            if len(vecs) != len(inputs):
                raise RuntimeError(f"embedder returned {len(vecs)} vector(s) for {len(inputs)} input(s)")
            if len(errors) != len(vecs):
                raise RuntimeError(f"embedder returned {len(errors)} error(s) for {len(vecs)} vector(s)")
            packed = pack_vectors(vecs, DIM, errors=errors)
            timing = getattr(embedder, "_last_timing_ms", None)
            if not isinstance(timing, dict):
                timing = {
                    "total_ms": round((time.perf_counter() - t_op0) * 1000.0, 2),
                    "preprocess_ms": 0.0,
                    "compile_ms": 0.0,
                    "infer_ms": 0.0,
                }
            if not _safe_reply(
                {
                    "id": req_id,
                    "ok": True,
                    "dim": DIM,
                    "count": len(vecs),
                    "vectors": packed,
                    "errors": errors,
                    "timing_ms": timing,
                }
            ):
                return 0
        except Exception as error:
            if _is_broken_pipe(error, allow_einval=False):
                return 0
            log(f"op={op!r} id={req_id} failed: {type(error).__name__}: {error}")
            if not _safe_reply({"id": _sanitize_req_id(req_id), "ok": False, "error": _format_error(error, 500)}):
                return 0
    return 0


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="DigUp EmbeddingGemma 2 OpenVINO worker (Intel NPU / Intel GPU)")
    parser.add_argument(
        "--probe",
        action="store_true",
        help="Check Intel NPU / Intel GPU OpenVINO availability and exit",
    )
    parser.add_argument("--model", help="Path to the OpenVINO ONNX model directory")
    parser.add_argument("--text-only", action="store_true", help="Load text-only pipeline (skip vision/audio)")
    parser.add_argument("--cache-dir", default=None, help="Directory for OpenVINO compiled model caches")
    parser.add_argument(
        "--device",
        default=None,
        help="OpenVINO device target (e.g. NPU, GPU, GPU.0, AUTO; overrides DIGUP_OPENVINO_DEVICE)",
    )
    # Kept for CLI compatibility with older launchers.
    parser.add_argument("--dispatch-lib-dir", default=None, help=argparse.SUPPRESS)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None, *, fast_probe_exit: bool = False) -> int:
    configure_stdio()
    _install_signal_handlers()
    args = parse_args(argv)
    isolate_protocol_stdout()
    try:
        if args.probe:
            result = probe_npu(device=args.device)
            _safe_reply(result)
            code = 0 if result["available"] else 1
            if fast_probe_exit:
                _close_protocol_stdout()
                try:
                    sys.stdout.flush()
                    sys.stderr.flush()
                except Exception:
                    pass
                # On Windows (or when a GPU query thread timed out), Intel OpenCL / Level Zero DLL teardown
                # during Py_Finalize can hang indefinitely after the JSON line has already been flushed.
                if os.name == "nt" or "timed out" in str(result.get("gpu_error") or ""):
                    os._exit(code)
            return code

        if not args.model:
            _safe_reply({"ready": False, "error": "--model is required unless --probe is passed"})
            return 2

        try:
            embedder = OpenVINONPUEmbedder(
                model_dir=args.model,
                text_only=args.text_only,
                cache_dir=args.cache_dir,
                device=args.device,
            )
        except Exception as error:
            log(f"startup failed: {type(error).__name__}: {error}")
            _safe_reply({"ready": False, "error": _format_error(error, 500)})
            return 1

        try:
            return serve(embedder)
        except KeyboardInterrupt:
            return 0
        finally:
            embedder.close()
    finally:
        _close_protocol_stdout()


if __name__ == "__main__":
    raise SystemExit(main(fast_probe_exit=True))
