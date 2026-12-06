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
import json
import math
import os
import platform
import re
import sys
import time
import wave
from pathlib import Path
from typing import Any

os.environ.setdefault("OPENVINO_TELEMETRY_OPT_OUT", "1")

import numpy as np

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

# Model provenance & index fingerprint tags.
MODEL_REVISION = "1e53edbfc9581825c13a0e057e098418dbab5196"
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

_AUDIO_TABLES_CACHE: tuple[np.ndarray, np.ndarray] | None = None
_SURROGATE_RE = re.compile(r"[\ud800-\udfff]")


def configure_stdio() -> None:
    """Force UTF-8 on stdio streams (Windows `-I` mode defaults pipes to cp1252)."""
    for name, errors in (("stdin", "replace"), ("stdout", "strict"), ("stderr", "replace")):
        stream = getattr(sys, name, None)
        if stream is not None and hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors=errors)
            except Exception:
                pass


def sanitize_text(text: Any) -> str:
    """Coerce input to a valid UTF-8 str so Rust `tokenizers` never fails on lone surrogates or non-str values."""
    if text is None:
        return ""
    if not isinstance(text, str):
        text = str(text)
    if _SURROGATE_RE.search(text):
        text = _SURROGATE_RE.sub("\ufffd", text)
    return text


def log(*parts: Any) -> None:
    print("[intel-npu worker]", *parts, file=sys.stderr, flush=True)


def reply(message: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(message, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def clamp_vision_budget(budget: int | None) -> int:
    """Map DigUp's vision budgets (70/140/280/560/1120) to static NPU budgets (70/140)."""
    if budget is not None and budget <= 70:
        return 70
    return 140


def _l2_normalize(vector: np.ndarray) -> np.ndarray:
    arr = np.asarray(vector, dtype=np.float32).reshape(-1)
    norm = float(np.linalg.norm(arr))
    if norm > 0.0 and np.isfinite(norm):
        return (arr / norm).astype(np.float32, copy=False)
    return np.zeros(arr.shape, dtype=np.float32)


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
    if target not in devices:
        result["error"] = f"no Intel NPU reported by OpenVINO (devices: {devices})"
        return result

    npu_name = "Intel NPU"
    try:
        npu_name = str(core.get_property(target, "FULL_DEVICE_NAME"))
    except Exception:
        pass
    result["npu_name"] = npu_name

    try:
        result["npu_arch"] = str(core.get_property(target, "DEVICE_ARCHITECTURE"))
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


def _special_token_count(tokenizer: Any) -> int:
    post = getattr(tokenizer, "post_processor", None)
    if post is not None and hasattr(post, "num_special_tokens_to_add"):
        try:
            return int(post.num_special_tokens_to_add(False))
        except Exception:
            return 2
    return 2


def _finalize_encoding(tokenizer: Any, enc: Any, length: int) -> tuple[np.ndarray, np.ndarray]:
    """Truncate a raw encoding before post-processing and pad to exact static `length`."""
    added = _special_token_count(tokenizer)
    if length <= added:
        raise ValueError(f"length {length} leaves no room past {added} special tokens")
    enc.truncate(length - added, stride=0, direction="right")
    processed = tokenizer.post_process(enc, add_special_tokens=True)
    pad_id = 0
    padding = getattr(tokenizer, "padding", None)
    if isinstance(padding, dict) and "pad_id" in padding:
        pad_id = int(padding["pad_id"])
    elif tokenizer.token_to_id("<pad>") is not None:
        pad_id = int(tokenizer.token_to_id("<pad>"))

    ids = list(processed.ids)[:length]
    mask = list(processed.attention_mask)[:length]
    pad_count = length - len(ids)
    if pad_count > 0:
        ids.extend([pad_id] * pad_count)
        mask.extend([0] * pad_count)
    return (
        np.asarray([ids], dtype=np.int64),
        np.asarray([mask], dtype=np.int64),
    )


def encode_fixed_text(tokenizer: Any, text: str, length: int) -> tuple[np.ndarray, np.ndarray]:
    """Tokenize text to exact static `length`, truncating before post-processing so <bos>/<eos> survive."""
    clean = sanitize_text(text)
    enc = tokenizer.encode(clean, add_special_tokens=False)
    return _finalize_encoding(tokenizer, enc, length)


def text_fits(tokenizer: Any, text: str, length: int) -> bool:
    """Return True if `text` plus special tokens fits within `length` without truncation."""
    clean = sanitize_text(text)
    enc = tokenizer.encode(clean, add_special_tokens=False)
    return len(enc.ids) + _special_token_count(tokenizer) <= length


def build_media_prompt(
    specials: tuple[int, int, int, int, int],
    media_tokens: int,
    length: int,
    pad_id: int = 0,
) -> tuple[np.ndarray, np.ndarray]:
    """Build `[bos, begin, media * N, end, eos]` padded with `pad_id` and `mask=0` to static `length`."""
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


def preprocess_image(path: str, soft_tokens: int) -> tuple[np.ndarray, np.ndarray, int]:
    """Preprocess an image into static `(pixel_values [1, P, 768], pixel_position_ids [1, P, 2], valid_tokens)`."""
    from PIL import Image, ImageOps

    file_path = Path(path)
    if not file_path.is_file():
        raise FileNotFoundError(f"image not found: {path}")

    with Image.open(file_path) as raw:
        img = ImageOps.exif_transpose(raw).convert("RGB")
        orig_w, orig_h = img.size
        th, tw = vision_target_size(orig_h, orig_w, soft_tokens)
        resized = img.resize((tw, th), Image.Resampling.BICUBIC)
        rgb = np.asarray(resized, dtype=np.float32) / 255.0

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

    n = np.arange(AUDIO_FRAME_LEN, dtype=np.float64)
    window = (0.5 - 0.5 * np.cos(2.0 * np.pi * n / float(AUDIO_FRAME_LEN))).astype(np.float32)

    def hz_to_mel(hz: float) -> float:
        return 2595.0 * math.log10(1.0 + hz / 700.0)

    def mel_to_hz(mel: np.ndarray) -> np.ndarray:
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

    # Stride-trick framing: frame i covers padded[i * HOP : i * HOP + FRAME].
    indices = np.arange(valid_frames, dtype=np.int64)[:, None] * AUDIO_HOP_LEN + np.arange(
        AUDIO_FRAME_LEN, dtype=np.int64
    )[None, :]
    frames_f32 = padded[indices] * window[None, :]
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


def read_wav_mono_16k(path: str, max_seconds: float = AUDIO_WINDOW_SECONDS * AUDIO_MAX_WINDOWS) -> np.ndarray:
    """Read a PCM WAV file into 16 kHz mono float32 samples in [-1, 1], capped at `max_seconds`."""
    file_path = Path(path)
    if not file_path.is_file():
        raise FileNotFoundError(f"audio not found: {path}")

    with wave.open(str(file_path), "rb") as reader:
        rate = reader.getframerate()
        channels = reader.getnchannels()
        sampwidth = reader.getsampwidth()
        total_frames = reader.getnframes()
        if rate <= 0 or channels <= 0:
            raise ValueError(f"invalid WAV header (rate={rate}, channels={channels})")
        max_frames = int(math.ceil(rate * max_seconds))
        read_frames = min(total_frames, max_frames) if max_frames > 0 else total_frames
        raw = reader.readframes(read_frames)

    if not raw:
        raise ValueError("WAV file contains no audio frames")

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
        raise ValueError(f"unsupported WAV sample width: {sampwidth} bytes")

    if channels > 1:
        samples = samples.reshape(-1, channels).mean(axis=1, dtype=np.float32)

    if rate != AUDIO_SAMPLE_RATE:
        out_len = max(1, int(round(samples.size * (AUDIO_SAMPLE_RATE / float(rate)))))
        src_x = np.linspace(0.0, float(samples.size - 1), num=samples.size, dtype=np.float64)
        dst_x = np.linspace(0.0, float(samples.size - 1), num=out_len, dtype=np.float64)
        samples = np.interp(dst_x, src_x, samples.astype(np.float64)).astype(np.float32)

    return samples


class OpenVINONPUEmbedder:
    """EmbeddingGemma 2 running on Intel NPU via native OpenVINO static ONNX graphs."""

    def __init__(
        self,
        model_dir: str,
        text_only: bool,
        cache_dir: str | None = None,
    ) -> None:
        import openvino as ov
        from tokenizers import Tokenizer

        self.text_only = text_only
        self.model_dir = resolve_model_dir(model_dir)
        self.cache_root = Path(cache_dir) if cache_dir else None
        if self.cache_root is not None:
            self.cache_root.mkdir(parents=True, exist_ok=True)

        self.core = ov.Core()
        available_devices = list(self.core.available_devices)
        override = os.environ.get("DIGUP_NPU_OPENVINO_DEVICE", "").strip().upper()
        self.device = override or "NPU"
        if self.device not in available_devices:
            raise RuntimeError(
                f"OpenVINO device '{self.device}' is not available (devices: {available_devices})"
            )

        started = time.perf_counter()
        self.tokenizer = Tokenizer.from_file(str(self.model_dir / "tokenizer.json"))
        self._specials = self._resolve_special_ids()

        self._stages: dict[str, tuple[Any, Any]] = {}
        self._stage_devices: dict[str, str] = {}

        # Compile the query text graph up front (fast on cold start, ~40 ms from blob cache).
        # Document, vision, and audio stages compile lazily on first use so `search-service`
        # stays lean and fast.
        self._load_stage("text_q32", "model_text_q32.onnx", allow_cpu_fallback=False)

        # Warm up query pipeline on NPU.
        _ = self.embed_texts(["task: search result | query: warm up"])

        load_seconds = round(time.perf_counter() - started, 2)
        self.info = {
            "model": "google/embeddinggemma-2",
            "revision": MODEL_REVISION,
            "runtime": RUNTIME_TAG,
            "dtype": DTYPE_TAG,
            "dim": DIM,
            "text_only": text_only,
            "load_seconds": load_seconds,
        }
        log(
            f"ready in {load_seconds} s ({'text-only' if text_only else 'full'}, "
            f"device={self.device}, dir={self.model_dir.name}, cache={self.cache_root})"
        )

    def _resolve_special_ids(self) -> dict[str, int]:
        ids: dict[str, int] = {}
        for token, fallback in DEFAULT_SPECIAL_IDS.items():
            tid = self.tokenizer.token_to_id(token)
            ids[token] = int(tid) if tid is not None else fallback
        return ids

    def _stage_cache_dir(self, stage_name: str, device: str) -> Path | None:
        if self.cache_root is None:
            return None
        dev = "".join(ch if ch.isalnum() else "_" for ch in device)
        path = self.cache_root / f"{MODEL_REVISION[:12]}-{dev}-{stage_name}"
        path.mkdir(parents=True, exist_ok=True)
        return path

    def _compile_on(self, onnx_path: Path, stage_name: str, device: str) -> tuple[Any, Any]:
        config: dict[str, Any] = {}
        stage_cache = self._stage_cache_dir(stage_name, device)
        if stage_cache is not None:
            config["CACHE_DIR"] = str(stage_cache)
        t0 = time.perf_counter()
        # Compiling straight from path lets OpenVINO load cached .blob files without reading .onnx_data.
        compiled = self.core.compile_model(str(onnx_path), device, config)
        req = compiled.create_infer_request()
        elapsed = time.perf_counter() - t0
        log(f"stage {stage_name} ready on {device} in {elapsed:.2f} s")
        return compiled, req

    def _load_stage(self, stage_name: str, filename: str, allow_cpu_fallback: bool) -> tuple[Any, Any]:
        if stage_name in self._stages:
            return self._stages[stage_name]
        onnx_path = self.model_dir / filename
        if not onnx_path.is_file():
            raise FileNotFoundError(f"missing OpenVINO ONNX graph: {onnx_path}")
        try:
            pair = self._compile_on(onnx_path, stage_name, self.device)
            self._stages[stage_name] = pair
            self._stage_devices[stage_name] = self.device
            return pair
        except Exception as error:
            if not allow_cpu_fallback or self.device == "CPU":
                raise
            log(f"stage {stage_name} failed on {self.device} ({error}); falling back to OpenVINO CPU")
            pair = self._compile_on(onnx_path, stage_name, "CPU")
            self._stages[stage_name] = pair
            self._stage_devices[stage_name] = "CPU"
            return pair

    @staticmethod
    def _extract_sentence_embedding(compiled: Any, req: Any) -> np.ndarray:
        out = req.get_tensor(compiled.output("sentence_embedding")).data
        vec = np.asarray(out, dtype=np.float32).reshape(-1)
        if vec.size < DIM:
            raise RuntimeError(f"unexpected embedding dim {vec.size} (expected {DIM})")
        return _l2_normalize(vec[:DIM])

    def embed_texts(self, texts: list[str]) -> list[np.ndarray]:
        vectors: list[np.ndarray] = []
        added = _special_token_count(self.tokenizer)
        for text in texts:
            clean = sanitize_text(text)
            enc = self.tokenizer.encode(clean, add_special_tokens=False)
            if len(enc.ids) + added <= QUERY_LEN:
                compiled, req = self._load_stage("text_q32", "model_text_q32.onnx", allow_cpu_fallback=False)
                length = QUERY_LEN
            else:
                compiled, req = self._load_stage("text_d256", "model_text_d256.onnx", allow_cpu_fallback=False)
                length = DOC_LEN
            ids, mask = _finalize_encoding(self.tokenizer, enc, length)
            req.infer({"input_ids": ids, "attention_mask": mask})
            vectors.append(self._extract_sentence_embedding(compiled, req))
        return vectors

    def embed_images(self, paths: list[str], budget: int | None) -> tuple[list[np.ndarray | None], list[str | None]]:
        if self.text_only:
            raise RuntimeError("image embedding requested on a --text-only worker")
        soft_tokens = clamp_vision_budget(budget)
        img_len = IMAGE_LEN[soft_tokens]
        vis_compiled, vis_req = self._load_stage(
            f"vision_{soft_tokens}",
            f"vision_encoder_static_{soft_tokens}.onnx",
            allow_cpu_fallback=True,
        )
        txt_compiled, txt_req = self._load_stage(
            f"image_text_{soft_tokens}",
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
        pad_id = self._specials["<pad>"]
        vis_out_port = vis_compiled.output(0)

        vectors: list[np.ndarray | None] = []
        errors: list[str | None] = []
        for path in paths:
            try:
                pv, pos, valid_tokens = preprocess_image(path, soft_tokens)
                vis_req.infer({"pixel_values": pv, "pixel_position_ids": pos})
                feats = np.ascontiguousarray(vis_req.get_tensor(vis_out_port).data, dtype=np.float32)
                ids, mask = build_media_prompt(specials, valid_tokens, img_len, pad_id=pad_id)
                txt_req.infer({"input_ids": ids, "attention_mask": mask, "image_features": feats})
                vectors.append(self._extract_sentence_embedding(txt_compiled, txt_req))
                errors.append(None)
            except Exception as error:
                vectors.append(None)
                errors.append(str(error))
        return vectors, errors

    def embed_audio(self, paths: list[str]) -> tuple[list[np.ndarray | None], list[str | None]]:
        if self.text_only:
            raise RuntimeError("audio embedding requested on a --text-only worker")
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
        pad_id = self._specials["<pad>"]
        aud_out_port = aud_compiled.output("audio_features")

        vectors: list[np.ndarray | None] = []
        errors: list[str | None] = []
        for path in paths:
            try:
                samples = read_wav_mono_16k(path)
                window_vecs: list[np.ndarray] = []
                for start in range(0, samples.size, AUDIO_WINDOW_SAMPLES):
                    chunk = samples[start : start + AUDIO_WINDOW_SAMPLES]
                    if chunk.size <= AUDIO_HOP_LEN:
                        continue
                    feats_in, mask_in, valid_tokens = compute_log_mel(chunk)
                    aud_req.infer({"input_features": feats_in, "input_features_mask": mask_in})
                    aud_feats = np.ascontiguousarray(aud_req.get_tensor(aud_out_port).data, dtype=np.float32)
                    ids, mask = build_media_prompt(specials, valid_tokens, AUDIO_LEN, pad_id=pad_id)
                    txt_req.infer({"input_ids": ids, "attention_mask": mask, "audio_features": aud_feats})
                    window_vecs.append(self._extract_sentence_embedding(txt_compiled, txt_req))
                    if len(window_vecs) >= AUDIO_MAX_WINDOWS:
                        break
                if not window_vecs:
                    raise ValueError("audio clip too short to embed")
                if len(window_vecs) == 1:
                    vectors.append(window_vecs[0])
                else:
                    vectors.append(_l2_normalize(np.mean(window_vecs, axis=0)))
                errors.append(None)
            except Exception as error:
                vectors.append(None)
                errors.append(str(error))
        return vectors, errors

    def close(self) -> None:
        self._stages.clear()


def pack_vectors(vectors: list[np.ndarray | None], dim: int = DIM) -> str:
    if not vectors:
        return ""
    matrix = np.zeros((len(vectors), dim), dtype="<f4")
    for idx, vec in enumerate(vectors):
        if vec is not None:
            matrix[idx] = vec.astype("<f4", copy=False)
    return base64.b64encode(matrix.tobytes()).decode("ascii")


def serve(embedder: Any) -> int:
    reply({"ready": True, "info": embedder.info})
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as error:
            log(f"bad json on stdin: {error}")
            reply({"id": None, "ok": False, "error": f"bad json: {error}"})
            continue

        req_id = req.get("id")
        op = req.get("op")
        try:
            if op == "quit":
                reply({"id": req_id, "ok": True})
                break
            if op == "info":
                reply({"id": req_id, "ok": True, "info": embedder.info})
                continue
            raw_inputs = req.get("inputs")
            if raw_inputs is None:
                inputs = []
            elif isinstance(raw_inputs, list):
                inputs = raw_inputs
            else:
                inputs = [raw_inputs]
            if op == "text":
                vecs = embedder.embed_texts(inputs)
                reply(
                    {
                        "id": req_id,
                        "ok": True,
                        "dim": DIM,
                        "count": len(vecs),
                        "vectors": pack_vectors(vecs, DIM),
                        "errors": [None] * len(vecs),
                    }
                )
            elif op == "image":
                vecs, errors = embedder.embed_images(inputs, req.get("budget"))
                reply(
                    {
                        "id": req_id,
                        "ok": True,
                        "dim": DIM,
                        "count": len(vecs),
                        "vectors": pack_vectors(vecs, DIM),
                        "errors": errors,
                    }
                )
            elif op == "audio":
                vecs, errors = embedder.embed_audio(inputs)
                reply(
                    {
                        "id": req_id,
                        "ok": True,
                        "dim": DIM,
                        "count": len(vecs),
                        "vectors": pack_vectors(vecs, DIM),
                        "errors": errors,
                    }
                )
            else:
                reply({"id": req_id, "ok": False, "error": f"unknown op: {op}"})
        except Exception as error:
            log(f"op={op!r} id={req_id} failed: {type(error).__name__}: {error}")
            reply({"id": req_id, "ok": False, "error": f"{type(error).__name__}: {error}"})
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
    args = parse_args(argv)
    if args.probe:
        result = probe_npu()
        reply(result)
        return 0 if result["available"] else 1

    if not args.model:
        reply({"ready": False, "error": "--model is required unless --probe is passed"})
        return 2

    try:
        embedder = OpenVINONPUEmbedder(
            model_dir=args.model,
            text_only=args.text_only,
            cache_dir=args.cache_dir,
        )
    except Exception as error:
        log(f"startup failed: {type(error).__name__}: {error}")
        reply({"ready": False, "error": f"{type(error).__name__}: {error}"})
        return 1

    try:
        return serve(embedder)
    finally:
        embedder.close()


if __name__ == "__main__":
    raise SystemExit(main())
