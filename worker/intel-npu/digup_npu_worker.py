"""DigUp Intel NPU embedding worker: EmbeddingGemma 2 on native OpenVINO.

Runs EmbeddingGemma 2 (text, images, and audio) directly on Intel Core Ultra NPUs
(Meteor Lake, Arrow Lake, Lunar Lake, Panther Lake, Wildcat Lake) on Windows and
Linux using static-shape ONNX graphs and OpenVINO's native NPU blob cache.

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

Also supports `--probe` to check whether OpenVINO detects an Intel NPU without
loading a model.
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
import signal
import struct
import sys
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
IMAGE_LEN = {70: 80, 140: 144}
AUDIO_LEN = 256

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
_RESAMPLE_KERNEL_CACHE: dict[tuple[int, int], Any] = {}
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
        ("stdin", "replace", None),
        ("stdout", "strict", "\n"),
        ("stderr", "replace", "\n"),
    ):
        stream = getattr(sys, name, None)
        if stream is not None and hasattr(stream, "reconfigure"):
            try:
                kwargs: dict[str, Any] = {"encoding": "utf-8", "errors": errors}
                if newline is not None:
                    kwargs["newline"] = newline
                stream.reconfigure(**kwargs)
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


def _is_broken_pipe(exc: BaseException) -> bool:
    if isinstance(exc, BrokenPipeError):
        return True
    if isinstance(exc, OSError) and exc.errno in (errno.EPIPE, errno.ESHUTDOWN):
        return True
    return False


def _install_signal_handlers() -> None:
    """Convert SIGTERM/SIGINT into SystemExit(0) so `finally: embedder.close()` runs cleanly."""

    def _handle_shutdown(signum: int, _frame: Any) -> None:
        log(f"received signal {signum}; shutting down")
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
        text = _WS_SPACES_RE.sub("    ", text)
        text = _WS_NEWLINES_RE.sub("\n\n\n", text)
        if len(text) > max_chars:
            text = text[:max_chars]
    if _SURROGATE_RE.search(text):
        text = _SURROGATE_RE.sub("\ufffd", text)
    return text


def log(*parts: Any) -> None:
    try:
        print("[intel-npu worker]", *parts, file=sys.stderr, flush=True)
    except OSError:
        pass


def reply(message: dict[str, Any]) -> None:
    payload = json.dumps(message, separators=(",", ":"), allow_nan=False) + "\n"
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


def _resolve_openvino_device(available_devices: list[str], target: str) -> str | None:
    """Match an exact OpenVINO device name or numbered variant (e.g. `NPU` -> `NPU.0`)."""
    if target in available_devices:
        return target
    prefix = f"{target}."
    for dev in available_devices:
        if dev.startswith(prefix):
            return dev
    return None


def probe_npu() -> dict[str, Any]:
    """Check OpenVINO Intel NPU device availability and required Python packages."""
    result: dict[str, Any] = {
        "available": False,
        "platform": sys.platform,
        "arch": platform.machine(),
        "devices": [],
        "npu_name": None,
        "npu_arch": None,
        "openvino_version": None,
        "error": None,
    }
    try:
        _np()
    except Exception as error:
        result["error"] = f"numpy not importable: {error}"
        return result

    try:
        import PIL.Image  # noqa: F401
    except Exception as error:
        result["error"] = f"Pillow (PIL) not importable: {error}"
        return result

    try:
        import tokenizers  # noqa: F401
    except Exception as error:
        result["error"] = f"tokenizers not importable: {error}"
        return result

    try:
        import openvino as ov
    except Exception as error:
        result["error"] = f"openvino not importable: {error}"
        return result

    result["openvino_version"] = getattr(ov, "__version__", "unknown")

    try:
        core = ov.Core()
        devices = list(core.available_devices)
        result["devices"] = devices
    except Exception as error:
        result["error"] = f"OpenVINO Core initialization failed: {error}"
        return result

    override = os.environ.get("DIGUP_NPU_OPENVINO_DEVICE", "").strip().upper()
    target = override or "NPU"
    resolved = _resolve_openvino_device(devices, target)
    if resolved is None:
        if target == "NPU":
            result["error"] = f"no Intel NPU reported by OpenVINO (devices: {devices})"
        else:
            result["error"] = f"OpenVINO device '{target}' not reported (devices: {devices})"
        return result

    npu_name = "Intel NPU"
    try:
        npu_name = str(core.get_property(resolved, "FULL_DEVICE_NAME"))
    except Exception:
        pass
    result["npu_name"] = npu_name

    try:
        result["npu_arch"] = str(core.get_property(resolved, "DEVICE_ARCHITECTURE"))
    except Exception:
        pass

    result["available"] = True
    return result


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


def _encode_user_text(
    tokenizer: Any,
    text: str,
    forbidden_ids: frozenset[int] | None = None,
) -> Any:
    """Encode untrusted user text without letting literal special tokens inject control IDs."""
    clean = sanitize_text(text, max_chars=MAX_TEXT_CHARS)
    if getattr(tokenizer, "encode_special_tokens", None) is False:
        try:
            tokenizer.encode_special_tokens = True
        except Exception:
            pass
    enc = tokenizer.encode(clean, add_special_tokens=False)
    if forbidden_ids is None:
        forbidden_ids = frozenset(_resolve_tokenizer_special_ids(tokenizer).values())
    if forbidden_ids and any(tid in forbidden_ids for tid in enc.ids):
        # Fallback if tokenizer.json marks media/control tokens as non-special added tokens
        # or if a tokenizer implementation ignores `encode_special_tokens`.
        neutralized = _neutralize_special_literals(clean)
        if neutralized != clean:
            enc = tokenizer.encode(neutralized, add_special_tokens=False)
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


def _finalize_encoding(
    tokenizer: Any,
    enc: Any,
    length: int,
    *,
    added: int | None = None,
    pad_id: int | None = None,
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
        ids = list(enc.ids)
        mask = list(enc.attention_mask)
        if added >= 2 and bos_id is not None and eos_id is not None:
            ids = [int(bos_id)] + ids + [int(eos_id)]
            mask = [1] + mask + [1]
        elif added >= 1 and bos_id is not None:
            ids = [int(bos_id)] + ids
            mask = [1] + mask
    else:
        processed = tokenizer.post_process(enc, add_special_tokens=True)
        ids = list(processed.ids)
        mask = list(processed.attention_mask)

    if pad_id is None:
        pad_id = _read_pad_id(tokenizer)

    ids = ids[:length]
    mask = mask[:length]
    pad_count = length - len(ids)
    if pad_count > 0:
        ids.extend([pad_id] * pad_count)
        mask.extend([0] * pad_count)

    if not any(mask):
        # Guarantee at least one attended token so attention softmax never divides by zero (NaN).
        bos_id = tokenizer.token_to_id("<bos>")
        if bos_id is not None:
            ids[0] = int(bos_id)
        mask[0] = 1

    return (
        np.asarray([ids], dtype=np.int64),
        np.asarray([mask], dtype=np.int64),
    )


def encode_fixed_text(tokenizer: Any, text: str, length: int) -> tuple[np.ndarray, np.ndarray]:
    """Tokenize text to exact static `length`, truncating before post-processing so <bos>/<eos> survive."""
    enc = _encode_user_text(tokenizer, text)
    return _finalize_encoding(tokenizer, enc, length)


def text_fits(tokenizer: Any, text: str, length: int) -> bool:
    """Return True if `text` plus special tokens fits within `length` without truncation."""
    if isinstance(text, str) and len(text) > MAX_TEXT_CHARS:
        return False
    enc = _encode_user_text(tokenizer, text)
    return len(enc.ids) + _special_token_count(tokenizer) <= length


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
    ids = [bos, begin] + [media] * media_tokens + [end, eos]
    if len(ids) > length:
        raise ValueError(f"media prompt length {len(ids)} exceeds static graph length {length}")
    mask = [1] * len(ids)
    pad_count = length - len(ids)
    if pad_count > 0:
        ids.extend([pad_id] * pad_count)
        mask.extend([0] * pad_count)
    return (
        np.asarray([ids], dtype=np.int64),
        np.asarray([mask], dtype=np.int64),
    )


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
    arr = np.asarray(img, dtype=np.float32)
    if not np.all(np.isfinite(arr)):
        arr = np.nan_to_num(arr, nan=0.0, posinf=1.0, neginf=0.0)
    mode = img.mode
    if mode.startswith("I;16"):
        scaled = np.clip(arr / 65535.0, 0.0, 1.0)
    elif mode == "F":
        lo = float(np.min(arr)) if arr.size else 0.0
        hi = float(np.max(arr)) if arr.size else 0.0
        if lo >= 0.0 and hi <= 1.0:
            scaled = arr
        elif lo >= 0.0 and hi <= 255.0:
            scaled = arr / 255.0
        elif hi > lo:
            scaled = (arr - lo) / (hi - lo)
        else:
            scaled = np.zeros_like(arr)
    else:
        lo = float(np.min(arr)) if arr.size else 0.0
        hi = float(np.max(arr)) if arr.size else 0.0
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
            resized_l = l_img.resize((tw, th), Image.Resampling.BICUBIC) if l_img.size != (tw, th) else l_img
            if resized_l is not l_img:
                intermediates.append(resized_l)
            return resized_l.convert("RGB")

        if _image_has_alpha(img):
            rgba = img if img.mode == "RGBA" else img.convert("RGBA")
            if rgba is not img:
                intermediates.append(rgba)
            # Resize RGBA before compositing onto white to avoid full-resolution scratch buffers.
            small_rgba = rgba.resize((tw, th), Image.Resampling.BICUBIC) if rgba.size != (tw, th) else rgba
            if small_rgba is not rgba:
                intermediates.append(small_rgba)
            bg = Image.new("RGBA", (tw, th), (255, 255, 255, 255))
            intermediates.append(bg)
            composited = Image.alpha_composite(bg, small_rgba)
            intermediates.append(composited)
            return composited.convert("RGB")

        if img.mode == "RGB":
            return img.resize((tw, th), Image.Resampling.BICUBIC) if img.size != (tw, th) else img.copy()

        if img.mode == "L":
            resized_l = img.resize((tw, th), Image.Resampling.BICUBIC) if img.size != (tw, th) else img
            if resized_l is not img:
                intermediates.append(resized_l)
            return resized_l.convert("RGB")

        rgb = img.convert("RGB")
        intermediates.append(rgb)
        return rgb.resize((tw, th), Image.Resampling.BICUBIC) if rgb.size != (tw, th) else rgb.copy()
    finally:
        for item in intermediates:
            try:
                item.close()
            except Exception:
                pass


def preprocess_image(path: str, soft_tokens: int) -> tuple[np.ndarray, np.ndarray, int]:
    """Preprocess an image into static `(pixel_values [1, P, 768], pixel_position_ids [1, P, 2], valid_tokens)`."""
    from PIL import Image, ImageOps

    np = _np()
    if isinstance(soft_tokens, bool) or not isinstance(soft_tokens, int) or soft_tokens <= 0:
        raise ValueError(f"soft_tokens must be a positive integer, got {soft_tokens!r}")

    file_path = Path(path)
    if not file_path.is_file():
        raise FileNotFoundError(f"image not found: {path}")

    with Image.open(file_path) as raw:
        orig_w, orig_h = raw.size
        orient = 1
        try:
            exif = raw.getexif()
            if exif:
                orient = int(exif.get(274, 1))
        except Exception:
            orient = 1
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

        transposed = raw
        try:
            transposed = ImageOps.exif_transpose(raw)
        except Exception as exc:
            log(f"exif_transpose failed for {file_path.name} ({exc}); using raw orientation")
            transposed = raw

        rgb_img = None
        try:
            tw_src, th_src = transposed.size
            th, tw = vision_target_size(th_src, tw_src, soft_tokens)
            rgb_img = _to_rgb_resized(transposed, tw, th)
            rgb = np.asarray(rgb_img, dtype=np.float32) / 255.0
        finally:
            if rgb_img is not None:
                try:
                    rgb_img.close()
                except Exception:
                    pass
            if transposed is not raw:
                try:
                    transposed.close()
                except Exception:
                    pass

    ph = th // VISION_PATCH
    pw = tw // VISION_PATCH
    num_patches = ph * pw
    max_patches = soft_tokens * VISION_POOL * VISION_POOL

    # Patch layout: each patch is (16 rows, 16 cols, 3 RGB) flattened to 768 floats.
    patches = (
        rgb.reshape(ph, VISION_PATCH, pw, VISION_PATCH, 3)
        .transpose(0, 2, 1, 3, 4)
        .reshape(num_patches, VISION_PATCH_DIM)
    )
    xs, ys = np.meshgrid(np.arange(pw, dtype=np.int64), np.arange(ph, dtype=np.int64), indexing="xy")
    positions = np.stack([xs, ys], axis=-1).reshape(num_patches, 2)

    pad_count = max_patches - num_patches
    if pad_count > 0:
        patches = np.pad(patches, ((0, pad_count), (0, 0)), mode="constant", constant_values=0.0)
        positions = np.pad(positions, ((0, pad_count), (0, 0)), mode="constant", constant_values=-1)

    valid_tokens = (ph // VISION_POOL) * (pw // VISION_POOL)
    return (
        np.ascontiguousarray(patches[None, :, :], dtype=np.float32),
        np.ascontiguousarray(positions[None, :, :], dtype=np.int64),
        valid_tokens,
    )


def _audio_tables() -> tuple[np.ndarray, np.ndarray]:
    """Build cached periodic Hann window [320] (float32) and HTK mel filterbank [257, 128] (float64)."""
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

    _AUDIO_TABLES_CACHE = (window, filters)
    return _AUDIO_TABLES_CACHE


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

    window, filters = _audio_tables()
    half = AUDIO_FRAME_LEN // 2
    padded = np.pad(arr, (half, AUDIO_FRAME_LEN), mode="constant", constant_values=0.0)

    # Zero-copy stride-trick framing: frame i covers padded[i * HOP : i * HOP + FRAME].
    strided = np.lib.stride_tricks.sliding_window_view(padded, AUDIO_FRAME_LEN)
    frames_view = strided[::AUDIO_HOP_LEN][:valid_frames]
    frames_f32 = frames_view * window[None, :]
    spec = np.fft.rfft(frames_f32.astype(np.float64), n=AUDIO_FFT_LEN, axis=-1)
    mag = np.abs(spec)
    mel_energy = mag @ filters
    log_mel = np.log(mel_energy + AUDIO_MEL_FLOOR).astype(np.float32)

    features = np.zeros((1, AUDIO_FRAMES, AUDIO_MELS), dtype=np.float32)
    features[0, :valid_frames, :] = log_mel
    mask = np.zeros((1, AUDIO_FRAMES), dtype=bool)
    mask[0, :valid_frames] = True

    # Two stride-2 convolutions in the audio encoder.
    valid_tokens = math.ceil(math.ceil(valid_frames / 2) / 2)
    return features, mask, valid_tokens


def _lowpass_kernel(src_rate: int, dst_rate: int) -> np.ndarray:
    """Cached Kaiser-windowed sinc anti-aliasing FIR kernel for downsampling `src_rate -> dst_rate`."""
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
    kernel = (kernel / np.sum(kernel)).astype(np.float32)
    if len(_RESAMPLE_KERNEL_CACHE) >= 32:
        _RESAMPLE_KERNEL_CACHE.clear()
    _RESAMPLE_KERNEL_CACHE[key] = kernel
    return kernel


def _resample_audio(samples: np.ndarray, src_rate: int, dst_rate: int = AUDIO_SAMPLE_RATE) -> np.ndarray:
    """Anti-aliased resampling using Kaiser-sinc low-pass filtering + exact-step chunked interpolation."""
    np = _np()
    arr = np.asarray(samples, dtype=np.float32).reshape(-1)
    if src_rate == dst_rate or arr.size == 0:
        return arr

    if src_rate > dst_rate and arr.size > 1:
        kernel = _lowpass_kernel(src_rate, dst_rate)
        num_taps = int(kernel.size)
        half = num_taps // 2
        padded = np.pad(arr, (half, half), mode="edge")
        if num_taps <= 65:
            filtered = np.convolve(padded, kernel, mode="valid").astype(np.float32, copy=False)
        else:
            block = 65_536
            fft_len = 1 << (block + num_taps - 1).bit_length()
            k_fft = np.fft.rfft(kernel, n=fft_len)
            filtered = np.empty(arr.size, dtype=np.float32)
            for start in range(0, arr.size, block):
                end = min(arr.size, start + block)
                seg = padded[start : end + num_taps - 1]
                conv = np.fft.irfft(np.fft.rfft(seg, n=fft_len) * k_fft, n=fft_len)
                filtered[start:end] = conv[num_taps - 1 : num_taps - 1 + (end - start)].astype(np.float32)
    else:
        filtered = arr

    out_len = max(1, int(round(arr.size * (float(dst_rate) / float(src_rate)))))
    if src_rate > dst_rate and src_rate % dst_rate == 0:
        stride = src_rate // dst_rate
        return np.ascontiguousarray(filtered[::stride][:out_len], dtype=np.float32)

    step = float(src_rate) / float(dst_rate)
    out = np.empty(out_len, dtype=np.float32)
    last_idx = filtered.size - 1
    chunk = 32_768
    for start in range(0, out_len, chunk):
        end = min(out_len, start + chunk)
        pos = np.arange(start, end, dtype=np.float64) * step
        idx0 = np.floor(pos).astype(np.int64)
        frac = (pos - idx0).astype(np.float32)
        np.clip(idx0, 0, last_idx, out=idx0)
        idx1 = np.minimum(idx0 + 1, last_idx)
        out[start:end] = filtered[idx0] * (1.0 - frac) + filtered[idx1] * frac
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
    """Read a PCM/IEEE-float/extensible WAV file into 16 kHz mono float32 samples, capped at `max_seconds`."""
    np = _np()
    if not math.isfinite(max_seconds) or max_seconds <= 0.0:
        raise ValueError(f"max_seconds must be positive and finite, got {max_seconds!r}")

    file_path = Path(path)
    if not file_path.is_file():
        raise FileNotFoundError(f"audio not found: {path}")

    file_size = file_path.stat().st_size
    if file_size < 12:
        raise ValueError("file is too small to be a valid WAV")

    fmt_info: tuple[int, int, int, int] | None = None
    data_offset: int | None = None
    data_size: int | None = None

    with open(file_path, "rb") as fh:
        header = fh.read(12)
        if len(header) < 12:
            raise ValueError("truncated WAV header")
        riff_id, _riff_size, wave_id = struct.unpack("<4sI4s", header)
        if riff_id not in (b"RIFF", b"RF64") or wave_id != b"WAVE":
            raise ValueError("file is not a RIFF/WAVE audio file")

        chunks_seen = 0
        while chunks_seen < MAX_WAV_CHUNKS:
            chunk_hdr = fh.read(8)
            if len(chunk_hdr) < 8:
                break
            chunks_seen += 1
            chunk_id, chunk_size = struct.unpack("<4sI", chunk_hdr)
            chunk_start = fh.tell()

            if chunk_id == b"fmt ":
                if chunk_size < 16 or chunk_size > 4096:
                    raise ValueError(f"invalid WAV fmt chunk size: {chunk_size}")
                fmt_bytes = fh.read(chunk_size)
                if len(fmt_bytes) < chunk_size:
                    raise ValueError("truncated WAV fmt chunk")
                fmt_info = _parse_wav_fmt(fmt_bytes)
                if chunk_size & 1:
                    fh.seek(1, os.SEEK_CUR)
                if data_offset is not None:
                    break
            elif chunk_id == b"data":
                data_offset = chunk_start
                data_size = chunk_size
                if fmt_info is not None:
                    break
                next_pos = chunk_start + chunk_size + (chunk_size & 1)
                if next_pos < chunk_start or next_pos >= file_size:
                    break
                fh.seek(next_pos)
            else:
                next_pos = chunk_start + chunk_size + (chunk_size & 1)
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
        declared_bytes = available_bytes if data_size == 0xFFFFFFFF else min(data_size, available_bytes)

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
            samples = (np.frombuffer(raw, dtype=np.uint8).astype(np.float32) - 128.0) / 128.0
        elif sampwidth == 2:
            samples = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
        elif sampwidth == 3:
            raw_u8 = np.frombuffer(raw, dtype=np.uint8).reshape(-1, 3)
            vals = (
                raw_u8[:, 0].astype(np.int32)
                | (raw_u8[:, 1].astype(np.int32) << 8)
                | (raw_u8[:, 2].astype(np.int32) << 16)
            )
            vals = np.where(vals & 0x800000, vals - 0x1000000, vals)
            samples = vals.astype(np.float32) / 8388608.0
        elif sampwidth == 4:
            samples = np.frombuffer(raw, dtype="<i4").astype(np.float32) / 2147483648.0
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
        samples = samples.reshape(-1, channels).mean(axis=1, dtype=np.float32)

    if rate != AUDIO_SAMPLE_RATE:
        samples = _resample_audio(samples, rate, AUDIO_SAMPLE_RATE)

    return samples


@contextlib.contextmanager
def _file_lock(lock_path: Path, timeout_seconds: float = 180.0) -> Iterator[None]:
    """Cross-process exclusive file lock (POSIX `fcntl.flock`, Windows `msvcrt.locking`)."""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fh = open(lock_path, "a+b")
    locked = False
    try:
        if os.name == "nt":
            import msvcrt

            fh.seek(0, os.SEEK_END)
            if fh.tell() == 0:
                fh.write(b"\0")
                fh.flush()
            deadline = time.monotonic() + timeout_seconds
            while True:
                fh.seek(0)
                try:
                    msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
                    locked = True
                    break
                except OSError:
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
                except BlockingIOError:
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
    """EmbeddingGemma 2 running on Intel NPU via native OpenVINO static ONNX graphs."""

    def __init__(
        self,
        model_dir: str,
        text_only: bool,
        cache_dir: str | None = None,
        max_non_pinned_stages: int | None = None,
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

        self.core = ov.Core()
        available_devices = list(self.core.available_devices)
        override = os.environ.get("DIGUP_NPU_OPENVINO_DEVICE", "").strip().upper()
        target = override or "NPU"
        resolved = _resolve_openvino_device(available_devices, target)
        if resolved is None:
            raise RuntimeError(
                f"OpenVINO device '{target}' is not available (devices: {available_devices})"
            )
        self.device = resolved

        started = time.perf_counter()
        self.tokenizer = Tokenizer.from_file(str(self.model_dir / "tokenizer.json"))
        self._pad_id, self._added_specials, self._specials = configure_tokenizer(self.tokenizer)
        self._forbidden_special_ids = frozenset(self._specials.values())

        self._stages: OrderedDict[str, tuple[Any, Any]] = OrderedDict()
        self._stage_outputs: dict[str, dict[Any, Any]] = {}
        self._stage_devices: dict[str, str] = {}

        # Compile the query text graph up front and keep it pinned (fast on cold start, ~40 ms from blob cache).
        # Document, vision, and audio stages compile lazily and are LRU-evicted to keep RAM bounded.
        self._load_stage("text_q32", "model_text_q32.onnx", allow_cpu_fallback=False)

        # Warm up query pipeline on NPU and verify it yields a valid finite unit vector.
        warm_vecs, warm_errs = self.embed_texts(["task: search result | query: warm up"])
        if not warm_vecs or warm_errs[0] is not None or warm_vecs[0] is None:
            raise RuntimeError(f"query warmup failed: {warm_errs[0] if warm_errs else 'no output'}")

        load_seconds = round(time.perf_counter() - started, 2)
        self.info: dict[str, Any] = {
            "model": "google/embeddinggemma-2",
            "revision": MODEL_REVISION,
            "runtime": RUNTIME_TAG,
            "dtype": DTYPE_TAG,
            "dim": DIM,
            "text_only": text_only,
            "load_seconds": load_seconds,
            "stage_devices": self._stage_devices,
        }
        log(
            f"ready in {load_seconds} s ({'text-only' if text_only else 'full'}, "
            f"device={self.device}, dir={self.model_dir.name}, cache={self.cache_root})"
        )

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
            if entry.is_file():
                try:
                    entry.unlink()
                    removed += 1
                except OSError:
                    pass
        return removed

    def _compile_on(
        self,
        onnx_path: Path,
        stage_name: str,
        device: str,
        use_cache: bool = True,
    ) -> tuple[Any, Any]:
        config: dict[str, Any] = {}
        stage_cache = self._stage_cache_dir(stage_name, device, use_cache=use_cache)
        t0 = time.perf_counter()

        if stage_cache is None:
            compiled = self.core.compile_model(str(onnx_path), device, config)
        else:
            config["CACHE_DIR"] = str(stage_cache)
            lock_path = stage_cache.parent / f".{stage_cache.name}.lock"
            with _file_lock(lock_path):
                had_cached_files = any(p.is_file() for p in stage_cache.iterdir())
                try:
                    # Compiling straight from path lets OpenVINO load cached .blob files without reading .onnx_data.
                    compiled = self.core.compile_model(str(onnx_path), device, config)
                except Exception as first_error:
                    purged = self._purge_stage_cache(stage_cache)
                    if not had_cached_files:
                        raise
                    log(
                        f"stage {stage_name} failed to load cached blob on {device} ({first_error}); "
                        f"purged {purged} file(s) and retrying once"
                    )
                    try:
                        compiled = self.core.compile_model(str(onnx_path), device, config)
                    except Exception:
                        self._purge_stage_cache(stage_cache)
                        raise

        req = compiled.create_infer_request()
        elapsed = time.perf_counter() - t0
        log(f"stage {stage_name} ready on {device} in {elapsed:.2f} s")
        return compiled, req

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
            del self._stages[victim]
            self._stage_outputs.pop(victim, None)
            evicted.append(victim)
            non_pinned_count -= 1

        if evicted:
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
            pair = self._compile_on(onnx_path, stage_name, self.device, use_cache=True)
            self._stages[stage_name] = pair
            self._stage_outputs[stage_name] = {}
            self._stage_devices[stage_name] = self.device
            return pair
        except Exception as error:
            if not allow_cpu_fallback or self.device == "CPU":
                raise
            log(f"stage {stage_name} failed on {self.device} ({error}); falling back to OpenVINO CPU")
            # Do not write CPU fallback blobs into CACHE_DIR so cached NPU stage inspection stays accurate.
            pair = self._compile_on(onnx_path, stage_name, "CPU", use_cache=False)
            self._stages[stage_name] = pair
            self._stage_outputs[stage_name] = {}
            self._stage_devices[stage_name] = "CPU"
            return pair

    def _stage_output(self, stage_name: str, compiled: Any, key: Any) -> Any:
        ports = self._stage_outputs.setdefault(stage_name, {})
        port = ports.get(key)
        if port is None:
            port = compiled.output(key)
            ports[key] = port
        return port

    def _extract_sentence_embedding(self, stage_name: str, compiled: Any, req: Any) -> np.ndarray:
        np = _np()
        port = self._stage_output(stage_name, compiled, "sentence_embedding")
        out = req.get_tensor(port).data
        vec = np.asarray(out, dtype=np.float64).reshape(-1)
        if vec.size != DIM:
            raise RuntimeError(f"unexpected embedding dim {vec.size} (expected {DIM})")
        return _l2_normalize(vec)

    def embed_texts(self, texts: list[str]) -> tuple[list[np.ndarray | None], list[str | None]]:
        if not texts:
            return [], []
        vectors: list[np.ndarray | None] = []
        errors: list[str | None] = []
        for idx, text in enumerate(texts):
            try:
                enc = _encode_user_text(self.tokenizer, text, forbidden_ids=self._forbidden_special_ids)
                use_query = len(enc.ids) + self._added_specials <= QUERY_LEN
            except Exception as error:
                log(f"text item {idx} tokenization failed: {type(error).__name__}: {error}")
                vectors.append(None)
                errors.append(f"{type(error).__name__}: {error}")
                continue

            # Stage loading errors are fatal to the request; inference/output errors are isolated per item.
            if use_query:
                stage_name = "text_q32"
                compiled, req = self._load_stage("text_q32", "model_text_q32.onnx", allow_cpu_fallback=False)
                length = QUERY_LEN
            else:
                stage_name = "text_d256"
                compiled, req = self._load_stage("text_d256", "model_text_d256.onnx", allow_cpu_fallback=False)
                length = DOC_LEN

            try:
                ids, mask = _finalize_encoding(
                    self.tokenizer,
                    enc,
                    length,
                    added=self._added_specials,
                    pad_id=self._pad_id,
                )
                req.infer({"input_ids": ids, "attention_mask": mask})
                vectors.append(self._extract_sentence_embedding(stage_name, compiled, req))
                errors.append(None)
            except Exception as error:
                log(f"text item {idx} failed: {type(error).__name__}: {error}")
                vectors.append(None)
                errors.append(f"{type(error).__name__}: {error}")
        return vectors, errors

    def embed_images(self, paths: list[str], budget: int | None) -> tuple[list[np.ndarray | None], list[str | None]]:
        if self.text_only:
            raise RuntimeError("image embedding requested on a --text-only worker")
        soft_tokens = clamp_vision_budget(budget)
        if not paths:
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
        pad_id = self._pad_id
        vis_out_port = self._stage_output(vis_stage, vis_compiled, 0)

        vectors: list[np.ndarray | None] = []
        errors: list[str | None] = []
        for path in paths:
            try:
                pv, pos, valid_tokens = preprocess_image(path, soft_tokens)
                vis_req.infer({"pixel_values": pv, "pixel_position_ids": pos})
                feats = np.ascontiguousarray(vis_req.get_tensor(vis_out_port).data, dtype=np.float32)
                ids, mask = build_media_prompt(specials, valid_tokens, img_len, pad_id=pad_id)
                txt_req.infer({"input_ids": ids, "attention_mask": mask, "image_features": feats})
                vectors.append(self._extract_sentence_embedding(txt_stage, txt_compiled, txt_req))
                errors.append(None)
            except Exception as error:
                vectors.append(None)
                errors.append(str(error))
        return vectors, errors

    def embed_audio(self, paths: list[str]) -> tuple[list[np.ndarray | None], list[str | None]]:
        if self.text_only:
            raise RuntimeError("audio embedding requested on a --text-only worker")
        if not paths:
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
        pad_id = self._pad_id
        aud_out_port = self._stage_output("audio_10s", aud_compiled, "audio_features")

        vectors: list[np.ndarray | None] = []
        errors: list[str | None] = []
        for path in paths:
            try:
                samples = read_wav_mono_16k(path)
                window_vecs: list[np.ndarray] = []
                window_weights: list[float] = []
                for start in range(0, samples.size, AUDIO_WINDOW_SAMPLES):
                    chunk = samples[start : start + AUDIO_WINDOW_SAMPLES]
                    if chunk.size <= AUDIO_HOP_LEN:
                        continue
                    feats_in, mask_in, valid_tokens = compute_log_mel(chunk)
                    aud_req.infer({"input_features": feats_in, "input_features_mask": mask_in})
                    aud_feats = np.ascontiguousarray(aud_req.get_tensor(aud_out_port).data, dtype=np.float32)
                    ids, mask = build_media_prompt(specials, valid_tokens, AUDIO_LEN, pad_id=pad_id)
                    txt_req.infer({"input_ids": ids, "attention_mask": mask, "audio_features": aud_feats})
                    window_vecs.append(self._extract_sentence_embedding("audio_text_250", txt_compiled, txt_req))
                    window_weights.append(float(valid_tokens))
                    if len(window_vecs) >= AUDIO_MAX_WINDOWS:
                        break
                if not window_vecs:
                    raise ValueError("audio clip too short to embed")
                if len(window_vecs) == 1:
                    vectors.append(window_vecs[0])
                else:
                    stacked = np.stack(window_vecs, axis=0).astype(np.float64)
                    weighted = np.average(stacked, axis=0, weights=window_weights)
                    vectors.append(_l2_normalize(weighted))
                errors.append(None)
            except Exception as error:
                vectors.append(None)
                errors.append(str(error))
        return vectors, errors

    def close(self) -> None:
        self._stages.clear()
        self._stage_outputs.clear()
        gc.collect()


def pack_vectors(vectors: list[Any], dim: int = DIM) -> str:
    """Validate shape and finiteness of every vector and base64-encode as little-endian float32."""
    np = _np()
    if isinstance(dim, bool) or not isinstance(dim, int) or dim <= 0:
        raise ValueError(f"invalid embedding dim: {dim!r}")
    if not vectors:
        return ""
    matrix = np.zeros((len(vectors), dim), dtype="<f4")
    for idx, vec in enumerate(vectors):
        if vec is None:
            continue
        arr = np.asarray(vec, dtype=np.float32)
        if arr.shape != (dim,):
            raise ValueError(f"vector {idx} has shape {arr.shape}, expected ({dim},)")
        if not np.all(np.isfinite(arr)):
            raise ValueError(f"vector {idx} contains non-finite values")
        matrix[idx] = arr.astype("<f4", copy=False)
    return base64.b64encode(matrix.tobytes()).decode("ascii")


def serve(embedder: Any) -> int:
    if not _safe_reply({"ready": True, "info": embedder.info}):
        return 0
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except (json.JSONDecodeError, ValueError, RecursionError) as error:
            log(f"bad json on stdin: {error}")
            if not _safe_reply({"id": None, "ok": False, "error": f"bad json: {error}"}):
                return 0
            continue

        if not isinstance(req, dict):
            log(f"non-object json on stdin: {type(req).__name__}")
            if not _safe_reply({"id": None, "ok": False, "error": "request must be a JSON object"}):
                return 0
            continue

        req_id = req.get("id")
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
            if op == "text":
                result = embedder.embed_texts(inputs)
                if isinstance(result, tuple) and len(result) == 2:
                    vecs, errors = result
                else:
                    vecs = result
                    errors = [None] * len(vecs)
                if not _safe_reply(
                    {
                        "id": req_id,
                        "ok": True,
                        "dim": DIM,
                        "count": len(vecs),
                        "vectors": pack_vectors(vecs, DIM),
                        "errors": errors,
                    }
                ):
                    return 0
            elif op == "image":
                vecs, errors = embedder.embed_images(inputs, req.get("budget"))
                if not _safe_reply(
                    {
                        "id": req_id,
                        "ok": True,
                        "dim": DIM,
                        "count": len(vecs),
                        "vectors": pack_vectors(vecs, DIM),
                        "errors": errors,
                    }
                ):
                    return 0
            elif op == "audio":
                vecs, errors = embedder.embed_audio(inputs)
                if not _safe_reply(
                    {
                        "id": req_id,
                        "ok": True,
                        "dim": DIM,
                        "count": len(vecs),
                        "vectors": pack_vectors(vecs, DIM),
                        "errors": errors,
                    }
                ):
                    return 0
            else:
                if not _safe_reply({"id": req_id, "ok": False, "error": f"unknown op: {op}"}):
                    return 0
        except Exception as error:
            if _is_broken_pipe(error):
                return 0
            log(f"op={op!r} id={req_id} failed: {type(error).__name__}: {error}")
            if not _safe_reply({"id": req_id, "ok": False, "error": f"{type(error).__name__}: {error}"}):
                return 0
    return 0


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="DigUp EmbeddingGemma 2 Intel NPU worker (OpenVINO)")
    parser.add_argument("--probe", action="store_true", help="Check Intel NPU / OpenVINO availability and exit")
    parser.add_argument("--model", help="Path to the OpenVINO ONNX model directory")
    parser.add_argument("--text-only", action="store_true", help="Load text-only pipeline (skip vision/audio)")
    parser.add_argument("--cache-dir", default=None, help="Directory for OpenVINO compiled NPU blob caches")
    # Kept for CLI compatibility with older launchers.
    parser.add_argument("--dispatch-lib-dir", default=None, help=argparse.SUPPRESS)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    configure_stdio()
    _install_signal_handlers()
    args = parse_args(argv)
    isolate_protocol_stdout()
    try:
        if args.probe:
            result = probe_npu()
            _safe_reply(result)
            return 0 if result["available"] else 1

        if not args.model:
            _safe_reply({"ready": False, "error": "--model is required unless --probe is passed"})
            return 2

        try:
            embedder = OpenVINONPUEmbedder(
                model_dir=args.model,
                text_only=args.text_only,
                cache_dir=args.cache_dir,
            )
        except Exception as error:
            log(f"startup failed: {type(error).__name__}: {error}")
            _safe_reply({"ready": False, "error": f"{type(error).__name__}: {error}"})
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
    raise SystemExit(main())
