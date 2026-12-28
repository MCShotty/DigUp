"""DigUp embedding worker: EmbeddingGemma 2 on MLX (mlx-vlm), one process per session.

Protocol: one JSON object per line on stdin, one JSON reply per line on stdout. Logs go to stderr.
The first line the worker prints is {"ready": true, "info": {...}} once the model is loaded.

  {"id": 1, "op": "info"}
  {"id": 2, "op": "text",  "inputs": ["task: search result | query: cat", ...]}
  {"id": 3, "op": "image", "inputs": ["/tmp/a.jpg", ...], "budget": 280}
  {"id": 4, "op": "audio", "inputs": ["/tmp/a.wav", ...]}
  {"id": 5, "op": "quit"}

Reply: {"id": 2, "ok": true, "dim": 768, "count": N, "vectors": "<base64 float32 LE, N x dim>", "errors": [...]}.
A failed item gets a zero vector and a message in "errors"; a failed request gets {"ok": false, "error": "..."}.
Text inputs arrive already prompted ("task: search result | query: ..."); prompts are the caller's business.
All MLX work stays on this one thread (MLX streams are per-thread).
"""

from __future__ import annotations

import argparse
import base64
import errno
import gc
import json
import math
import os
import re
import signal
import sys
import time
from pathlib import Path
from typing import Any

import numpy as np

DIM = 768
BATCH = {"text": 16, "image": 4, "audio": 2}
BUDGETS = (70, 140, 280, 560, 1120)
MAX_TEXT_CHARS = 65_536
_MIN_NORM = 1e-30
_PROTOCOL_OUT: Any = None
_SURROGATE_RE = re.compile(r"[\ud800-\udfff]")
_WS_SPACES_RE = re.compile(r"[ \t]{4,}")
_WS_NEWLINES_RE = re.compile(r"\n{4,}")
_DISALLOWED_URI_PREFIXES = ("http://", "https://", "file://", "data:", "ftp://")

# Default Gemma 4 / EmbeddingGemma 2 special token IDs (looked up from the tokenizer first).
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
_SPECIAL_LITERAL_RE = re.compile(
    "|".join(re.escape(tok) for tok in sorted(DEFAULT_SPECIAL_IDS.keys(), key=len, reverse=True))
)


def _neutralize_special_literals(text: str) -> str:
    """Break literal control tokens like `<bos>` or `<|image|>` into `< bos>` / `< |image|>`."""
    return _SPECIAL_LITERAL_RE.sub(lambda m: m.group(0)[0] + " " + m.group(0)[1:], text)


def _resolve_tokenizer_special_ids(tokenizer: Any) -> dict[str, int]:
    ids: dict[str, int] = {}
    unk_id = getattr(tokenizer, "unk_token_id", None)
    token_to_id = getattr(tokenizer, "token_to_id", None)
    convert = getattr(tokenizer, "convert_tokens_to_ids", None)
    for token, fallback in DEFAULT_SPECIAL_IDS.items():
        tid = None
        if callable(token_to_id):
            tid = token_to_id(token)
        elif callable(convert):
            candidate = convert(token)
            if isinstance(candidate, int) and (token == "<unk>" or candidate != unk_id):
                tid = candidate
        ids[token] = int(tid) if isinstance(tid, int) and not isinstance(tid, bool) and tid >= 0 else fallback
    return ids


def configure_stdio() -> None:
    """Force UTF-8 and LF newlines on stdio streams."""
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

    Called before loading MLX/transformers so native C/C++ stdout chatter goes to
    stderr and can never corrupt the JSON-lines protocol on stdout.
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
    """Convert SIGTERM/SIGINT into SystemExit(0) for clean shutdown."""

    def _handle_shutdown(signum: int, _frame: Any) -> None:
        try:
            os.write(2, f"[worker] received signal {signum}; shutting down\n".encode("ascii", "replace"))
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
        print("[worker]", *parts, file=sys.stderr, flush=True)
    except OSError:
        pass


def validate_and_normalize_rows(rows: Any, dim: int = DIM) -> np.ndarray:
    """Validate shape `(N, dim)` and finiteness, L2-normalizing each row in float64."""
    arr = np.asarray(rows, dtype=np.float64)
    if arr.ndim == 1:
        arr = arr.reshape(1, -1)
    if arr.ndim != 2 or arr.shape[1] != dim:
        raise ValueError(f"unexpected embeddings shape {arr.shape}, expected (N, {dim})")
    if arr.shape[0] == 0:
        return np.zeros((0, dim), dtype=np.float32)
    if not np.all(np.isfinite(arr)):
        raise ValueError("embeddings contain non-finite values (NaN or Inf)")

    out = np.empty(arr.shape, dtype=np.float32)
    for idx in range(arr.shape[0]):
        row = arr[idx]
        max_abs = float(np.max(np.abs(row)))
        if not math.isfinite(max_abs) or max_abs <= _MIN_NORM:
            raise ValueError(f"embedding row {idx} has zero or degenerate norm (max_abs={max_abs})")
        scaled = row / max_abs
        scaled_norm = float(np.linalg.norm(scaled))
        actual_norm = scaled_norm * max_abs
        if not math.isfinite(scaled_norm) or scaled_norm <= 0.0 or not math.isfinite(actual_norm) or actual_norm <= _MIN_NORM:
            raise ValueError(f"embedding row {idx} has zero or degenerate norm ({actual_norm})")
        normed = (scaled / scaled_norm).astype(np.float32, copy=False)
        if not np.all(np.isfinite(normed)):
            raise ValueError(f"normalized embedding row {idx} contains non-finite values")
        out[idx] = normed
    return out


def pack_vectors(vectors: Any, errors: list[str | None] | None = None, dim: int = DIM) -> str:
    """Validate `(N, dim)` shape, finiteness, and non-zero norms on valid rows, then base64-encode float32 LE."""
    if isinstance(dim, bool) or not isinstance(dim, int) or dim <= 0:
        raise ValueError(f"invalid embedding dim: {dim!r}")
    arr = np.asarray(vectors, dtype=np.float32)
    if arr.ndim != 2 or arr.shape[1] != dim:
        raise ValueError(f"unexpected vectors shape {arr.shape}, expected (N, {dim})")
    if errors is not None and len(errors) != arr.shape[0]:
        raise ValueError(f"errors length {len(errors)} does not match vector count {arr.shape[0]}")
    if arr.shape[0] == 0:
        return ""
    if not np.all(np.isfinite(arr)):
        raise ValueError("packed vectors contain non-finite values")
    if errors is not None:
        valid_indices = [idx for idx, err in enumerate(errors) if err is None]
        if valid_indices:
            valid_rows = arr[valid_indices]
            max_abs = np.max(np.abs(valid_rows), axis=1)
            bad_mask = (~np.isfinite(max_abs)) | (max_abs <= _MIN_NORM)
            if np.any(bad_mask):
                bad_idx = valid_indices[int(np.flatnonzero(bad_mask)[0])]
                raise ValueError(f"vector {bad_idx} has zero or degenerate norm without an item error")
    return base64.b64encode(arr.astype("<f4", copy=False).tobytes()).decode("ascii")


def resolve_model(model: str) -> str:
    if os.path.isdir(model):
        return model
    from huggingface_hub import snapshot_download

    try:
        return snapshot_download(model, local_files_only=True)
    except Exception:
        log(f"downloading {model} (first run only)")
        return snapshot_download(model)


def mlx_vlm_source() -> str:
    """The git commit (or version) of mlx-vlm, for the index fingerprint."""
    from importlib import metadata

    dist = metadata.distribution("mlx-vlm")
    try:
        direct = json.loads(dist.read_text("direct_url.json") or "{}")
        commit = direct.get("vcs_info", {}).get("commit_id")
        if commit:
            return f"git-{commit[:7]}"
    except Exception:
        pass
    return dist.version


class Embedder:
    _base_info: dict[str, Any] | None = None
    _started_monotonic: float = 0.0
    _requests_total: int = 0
    _items_total: int = 0
    _item_errors_total: int = 0
    _batch_retries_total: int = 0
    _last_timing_ms: dict[str, float] | None = None

    def __init__(self, model: str, text_only: bool) -> None:
        import mlx.core as mx

        self.mx = mx
        self.text_only = text_only
        self._started_monotonic = time.monotonic()
        self._requests_total = 0
        self._items_total = 0
        self._item_errors_total = 0
        self._batch_retries_total = 0
        self._last_timing_ms = None
        path = resolve_model(model)
        started = time.perf_counter()
        if text_only:
            from mlx_vlm.embedding_loader import load_embedding_model
            from mlx_vlm.utils import load_config
            from transformers import AutoTokenizer

            config = load_config(path)
            config["audio_config"] = None
            config["vision_config"] = None
            self.model = load_embedding_model(Path(path), config=config)
            self.tokenizer = AutoTokenizer.from_pretrained(path)
            self.processor = None
        else:
            from mlx_vlm import load

            self.model, self.processor = load(path)
            self.tokenizer = self.processor.tokenizer

        # Prevent literal control/media tokens in user text (e.g. `<bos>`, `<|image|>`) from injecting special IDs.
        if hasattr(self.tokenizer, "split_special_tokens"):
            try:
                self.tokenizer.split_special_tokens = True
            except Exception:
                pass
        self._forbidden_special_ids = frozenset(_resolve_tokenizer_special_ids(self.tokenizer).values())

        mx.eval(self.model.parameters())
        mx.set_cache_limit(512 * 1024 * 1024)
        if text_only:
            # The first calls compile kernels (~18 ms instead of ~6 ms): pay that now, while the panel is opening.
            for _ in range(2):
                self._vectors(
                    self.model(
                        **{
                            k: mx.array(v)
                            for k, v in self.tokenizer(
                                ["task: search result | query: warm up"], return_tensors="np"
                            ).items()
                        }
                    )
                )
        self._base_info = {
            "model": model,
            "revision": Path(path).name,
            "runtime": f"mlx-{mx.__version__}+mlx-vlm-{mlx_vlm_source()}",
            "dtype": "bf16",
            "dim": DIM,
            "text_only": text_only,
            "load_seconds": round(time.perf_counter() - started, 2),
        }

    def _query_mlx_memory(self, fn_name: str) -> int | None:
        mx = getattr(self, "mx", None)
        if mx is None:
            return None
        fn = getattr(mx, fn_name, None)
        if fn is None:
            metal = getattr(mx, "metal", None)
            fn = getattr(metal, fn_name, None) if metal is not None else None
        if callable(fn):
            try:
                val = fn()
                if not isinstance(val, bool):
                    return int(val)
            except Exception:
                return None
        return None

    @property
    def info(self) -> dict[str, Any]:
        base = dict(self._base_info) if self._base_info is not None else {
            "model": "google/embeddinggemma-2",
            "dim": DIM,
            "text_only": bool(getattr(self, "text_only", False)),
        }
        uptime = round(time.monotonic() - self._started_monotonic, 2) if self._started_monotonic > 0.0 else 0.0
        base["telemetry"] = {
            "memory": {
                "active_bytes": self._query_mlx_memory("get_active_memory"),
                "peak_bytes": self._query_mlx_memory("get_peak_memory"),
                "cache_bytes": self._query_mlx_memory("get_cache_memory"),
                "rss_bytes": _process_rss_bytes(),
            },
            "counters": {
                "requests_total": int(self._requests_total),
                "items_total": int(self._items_total),
                "item_errors_total": int(self._item_errors_total),
                "batch_retries_total": int(self._batch_retries_total),
                "uptime_seconds": uptime,
            },
        }
        return base

    def _clear_cache(self) -> None:
        mx = getattr(self, "mx", None)
        if mx is None:
            return
        clear = getattr(mx, "clear_cache", None)
        if clear is None:
            metal = getattr(mx, "metal", None)
            clear = getattr(metal, "clear_cache", None) if metal is not None else None
        if callable(clear):
            try:
                clear()
            except Exception:
                pass

    def _vectors(self, output: Any) -> np.ndarray:
        raw = np.array(output.text_embeds.astype(self.mx.float32))
        return validate_and_normalize_rows(raw, DIM)

    def _special_token_role_ids(self) -> tuple[frozenset[int], int, int | None, int | None]:
        forbidden_ids = getattr(self, "_forbidden_special_ids", None)
        if forbidden_ids is None:
            forbidden_ids = frozenset(_resolve_tokenizer_special_ids(self.tokenizer).values())
            self._forbidden_special_ids = forbidden_ids
        raw_pad = getattr(self.tokenizer, "pad_token_id", None)
        pad_id = (
            int(raw_pad)
            if isinstance(raw_pad, int) and not isinstance(raw_pad, bool) and raw_pad >= 0
            else DEFAULT_SPECIAL_IDS["<pad>"]
        )
        raw_bos = getattr(self.tokenizer, "bos_token_id", None)
        bos_id = (
            int(raw_bos)
            if isinstance(raw_bos, int) and not isinstance(raw_bos, bool) and raw_bos >= 0
            else DEFAULT_SPECIAL_IDS["<bos>"]
        )
        raw_eos = getattr(self.tokenizer, "eos_token_id", None)
        eos_id = (
            int(raw_eos)
            if isinstance(raw_eos, int) and not isinstance(raw_eos, bool) and raw_eos >= 0
            else DEFAULT_SPECIAL_IDS["<eos>"]
        )
        return forbidden_ids, pad_id, bos_id, eos_id

    @staticmethod
    def _row_has_injected_special(
        ids: np.ndarray,
        mask: np.ndarray | None,
        forbidden_ids: frozenset[int],
        bos_id: int | None,
        eos_id: int | None,
    ) -> list[int]:
        if not forbidden_ids or ids.size == 0:
            return []
        active = np.flatnonzero(mask != 0) if mask is not None else np.arange(ids.size)
        if active.size == 0:
            return []
        first_pos = int(active[0])
        last_pos = int(active[-1])
        bad: list[int] = []
        for pos in active:
            p = int(pos)
            tid = int(ids[p])
            if tid not in forbidden_ids:
                continue
            if p == first_pos and bos_id is not None and tid == bos_id:
                continue
            if p == last_pos and eos_id is not None and tid == eos_id:
                continue
            bad.append(p)
        return bad

    def _tokenize_text_batch(self, clean_batch: list[str], max_length: int = 2048) -> dict[str, Any]:
        tokens = self.tokenizer(
            clean_batch, padding=True, truncation=True, max_length=max_length, return_tensors="np"
        )
        raw_ids = tokens.get("input_ids") if isinstance(tokens, dict) or hasattr(tokens, "get") else None
        if raw_ids is None:
            return tokens
        forbidden_ids, pad_id, bos_id, eos_id = self._special_token_role_ids()
        if not forbidden_ids:
            return tokens

        input_ids = np.asarray(raw_ids)
        if input_ids.ndim != 2:
            return tokens
        raw_mask = tokens.get("attention_mask")
        attention_mask = np.asarray(raw_mask) if raw_mask is not None else None

        flagged: list[int] = []
        for row_idx in range(input_ids.shape[0]):
            row_mask = attention_mask[row_idx] if attention_mask is not None else None
            if self._row_has_injected_special(input_ids[row_idx], row_mask, forbidden_ids, bos_id, eos_id):
                flagged.append(row_idx)
        if not flagged:
            return tokens

        # Fallback if tokenizer.json marks media/control tokens as non-special added tokens
        # or if a tokenizer implementation ignores `split_special_tokens`.
        updated_batch = list(clean_batch)
        neutralized_any = False
        for row_idx in flagged:
            neutralized = _neutralize_special_literals(updated_batch[row_idx])
            if neutralized != updated_batch[row_idx]:
                updated_batch[row_idx] = neutralized
                neutralized_any = True
        if neutralized_any:
            tokens = self.tokenizer(
                updated_batch, padding=True, truncation=True, max_length=max_length, return_tensors="np"
            )
            input_ids = np.asarray(tokens["input_ids"])
            raw_mask = tokens.get("attention_mask")
            attention_mask = np.asarray(raw_mask) if raw_mask is not None else None

        left_pad = getattr(self.tokenizer, "padding_side", "right") == "left"
        filtered_ids = np.array(input_ids, copy=True)
        filtered_mask = np.array(attention_mask, copy=True) if attention_mask is not None else None
        changed = False
        for row_idx in range(filtered_ids.shape[0]):
            row_mask = filtered_mask[row_idx] if filtered_mask is not None else None
            bad_positions = self._row_has_injected_special(
                filtered_ids[row_idx], row_mask, forbidden_ids, bos_id, eos_id
            )
            if not bad_positions:
                continue
            changed = True
            bad_set = set(bad_positions)
            seq_len = filtered_ids.shape[1]
            kept_ids: list[int] = []
            kept_mask: list[int] = []
            for pos in range(seq_len):
                if pos in bad_set:
                    continue
                if row_mask is not None and row_mask[pos] == 0:
                    continue
                kept_ids.append(int(filtered_ids[row_idx, pos]))
                kept_mask.append(int(row_mask[pos]) if row_mask is not None else 1)
            pad_len = seq_len - len(kept_ids)
            if left_pad:
                new_ids = ([pad_id] * pad_len) + kept_ids
                new_mask = ([0] * pad_len) + kept_mask
            else:
                new_ids = kept_ids + ([pad_id] * pad_len)
                new_mask = kept_mask + ([0] * pad_len)
            filtered_ids[row_idx] = np.asarray(new_ids, dtype=filtered_ids.dtype)
            if filtered_mask is not None:
                filtered_mask[row_idx] = np.asarray(new_mask, dtype=filtered_mask.dtype)

        if changed:
            out_tokens = dict(tokens)
            out_tokens["input_ids"] = filtered_ids
            if filtered_mask is not None:
                out_tokens["attention_mask"] = filtered_mask
            return out_tokens
        return tokens

    def _text_batch(self, batch: list[Any], *, pre_sanitized: bool = False) -> np.ndarray:
        clean_batch = batch if pre_sanitized else [sanitize_text(item, max_chars=MAX_TEXT_CHARS) for item in batch]
        tokens = self._tokenize_text_batch(clean_batch, max_length=2048)
        return self._vectors(self.model(**{k: self.mx.array(v) for k, v in tokens.items()}))

    def text(self, inputs: list[Any]) -> tuple[np.ndarray, list[str | None]]:
        t_start = time.perf_counter()
        self._requests_total += 1
        if not inputs:
            self._last_timing_ms = {"total_ms": 0.0, "preprocess_ms": 0.0, "compile_ms": 0.0, "infer_ms": 0.0}
            return np.zeros((0, DIM), dtype=np.float32), []

        t_prep0 = time.perf_counter()
        cleaned = [sanitize_text(item, max_chars=MAX_TEXT_CHARS) for item in inputs]
        size = BATCH["text"]
        if len(cleaned) > size:
            # Sort multi-batch requests by character length so batches pack similar lengths together.
            order = sorted(range(len(cleaned)), key=lambda idx: len(cleaned[idx]))
        else:
            order = list(range(len(cleaned)))
        preprocess_ms = (time.perf_counter() - t_prep0) * 1000.0

        out = np.zeros((len(cleaned), DIM), dtype=np.float32)
        errors: list[str | None] = [None] * len(cleaned)
        infer_ms = 0.0

        for i in range(0, len(order), size):
            batch_indices = order[i : i + size]
            batch = [cleaned[idx] for idx in batch_indices]
            t_inf0 = time.perf_counter()
            try:
                vecs = self._text_batch(batch, pre_sanitized=True)
                infer_ms += (time.perf_counter() - t_inf0) * 1000.0
                for pos, orig_idx in enumerate(batch_indices):
                    out[orig_idx] = vecs[pos]
                    errors[orig_idx] = None
            except Exception as batch_error:
                infer_ms += (time.perf_counter() - t_inf0) * 1000.0
                if len(batch) == 1:
                    orig_idx = batch_indices[0]
                    log(f"text item failed ({type(batch_error).__name__}: {batch_error})")
                    errors[orig_idx] = _format_error(batch_error, 300)
                    continue
                log(f"text batch failed ({type(batch_error).__name__}: {batch_error}); retrying item by item")
                self._batch_retries_total += 1
                self._clear_cache()
                for orig_idx, item in zip(batch_indices, batch):
                    t_item0 = time.perf_counter()
                    try:
                        vec = self._text_batch([item], pre_sanitized=True)
                        infer_ms += (time.perf_counter() - t_item0) * 1000.0
                        out[orig_idx] = vec[0]
                        errors[orig_idx] = None
                    except Exception as item_error:
                        infer_ms += (time.perf_counter() - t_item0) * 1000.0
                        errors[orig_idx] = _format_error(item_error, 300)

        self._items_total += len(inputs)
        self._item_errors_total += sum(1 for err in errors if err is not None)
        total_ms = (time.perf_counter() - t_start) * 1000.0
        self._last_timing_ms = {
            "total_ms": round(total_ms, 2),
            "preprocess_ms": round(preprocess_ms, 2),
            "compile_ms": 0.0,
            "infer_ms": round(infer_ms, 2),
        }
        return out, errors

    def media(self, kind: str, inputs: list[Any], budget: int | None = None) -> tuple[np.ndarray, list[str | None]]:
        t_start = time.perf_counter()
        if self.processor is None:
            raise RuntimeError("this worker was started --text-only")
        if kind == "image":
            resolved_budget = 280 if budget is None else budget
            if isinstance(resolved_budget, bool) or not isinstance(resolved_budget, int) or resolved_budget not in BUDGETS:
                raise ValueError(f"budget must be one of {BUDGETS}, got {resolved_budget!r}")
            self.processor.image_processor.max_soft_tokens = resolved_budget
        self._requests_total += 1
        if not inputs:
            self._last_timing_ms = {"total_ms": 0.0, "preprocess_ms": 0.0, "compile_ms": 0.0, "infer_ms": 0.0}
            return np.zeros((0, DIM), dtype=np.float32), []
        rows: list[np.ndarray] = []
        errors: list[str | None] = []
        size = BATCH[kind]
        infer_ms = 0.0
        for i in range(0, len(inputs), size):
            batch = inputs[i : i + size]
            t_inf0 = time.perf_counter()
            try:
                rows.append(self._media_batch(kind, batch))
                infer_ms += (time.perf_counter() - t_inf0) * 1000.0
                errors.extend([None] * len(batch))
            except Exception as batch_error:
                infer_ms += (time.perf_counter() - t_inf0) * 1000.0
                if len(batch) == 1:
                    log(f"{kind} item failed ({type(batch_error).__name__}: {batch_error})")
                    rows.append(np.zeros((1, DIM), dtype=np.float32))
                    errors.append(_format_error(batch_error, 300))
                    continue
                log(f"{kind} batch failed ({type(batch_error).__name__}: {batch_error}); retrying item by item")
                self._batch_retries_total += 1
                self._clear_cache()
                # One unreadable file must not sink its neighbours: retry the batch item by item.
                for path in batch:
                    t_item0 = time.perf_counter()
                    try:
                        rows.append(self._media_batch(kind, [path]))
                        infer_ms += (time.perf_counter() - t_item0) * 1000.0
                        errors.append(None)
                    except Exception as item_error:
                        infer_ms += (time.perf_counter() - t_item0) * 1000.0
                        rows.append(np.zeros((1, DIM), dtype=np.float32))
                        errors.append(_format_error(item_error, 300))
        self._items_total += len(inputs)
        self._item_errors_total += sum(1 for err in errors if err is not None)
        total_ms = (time.perf_counter() - t_start) * 1000.0
        self._last_timing_ms = {
            "total_ms": round(total_ms, 2),
            "preprocess_ms": 0.0,
            "compile_ms": 0.0,
            "infer_ms": round(infer_ms, 2),
        }
        return np.concatenate(rows, axis=0), errors

    def _media_batch(self, kind: str, paths: list[Any]) -> np.ndarray:
        validated: list[str] = []
        for p in paths:
            if not isinstance(p, str) or not p.strip():
                raise ValueError(f"{kind} path must be a non-empty string, got {p!r}")
            stripped = p.strip()
            if stripped.lower().startswith(_DISALLOWED_URI_PREFIXES):
                raise ValueError(f"remote/URI {kind} paths are not allowed: {p!r}")
            file_path = Path(p)
            if not file_path.is_file():
                raise FileNotFoundError(f"{kind} not found: {p}")
            validated.append(str(file_path))
        conversations = [[{"role": "user", "content": [{"type": kind, "url": p}]}] for p in validated]
        inputs = self.processor.apply_chat_template(conversations, tokenize=True, return_dict=True, return_tensors="mlx")
        return self._vectors(self.model(**inputs))

    def close(self) -> None:
        """Release model/processor references and flush MLX memory cache (safe to call twice)."""
        self._clear_cache()
        self.model = None
        self.processor = None
        self.tokenizer = None
        gc.collect()


def reply(message: dict[str, Any]) -> None:
    clean_message = _sanitize_json_value(message)
    payload = json.dumps(clean_message, separators=(",", ":"), allow_nan=False) + "\n"
    stream = _protocol_stream()
    stream.write(payload)
    stream.flush()


def _safe_reply(message: dict[str, Any]) -> bool:
    try:
        reply(message)
        return True
    except OSError as exc:
        if _is_broken_pipe(exc):
            return False
        raise


def serve(embedder: Any) -> int:
    if not _safe_reply({"ready": True, "info": embedder.info}):
        return 0

    stdin_iter = iter(sys.stdin)
    while True:
        try:
            line = next(stdin_iter)
        except StopIteration:
            break
        except OSError as error:
            if not _is_broken_pipe(error):
                log(f"stdin read failed: {type(error).__name__}: {error}")
            return 0
        stripped = line.strip()
        if not stripped:
            continue
        request_id: int | str | None = None
        op = None
        try:
            request = json.loads(stripped, parse_constant=_reject_json_constant)
            if not isinstance(request, dict):
                log(f"non-object json on stdin: {type(request).__name__}")
                if not _safe_reply({"id": None, "ok": False, "error": "request must be a JSON object"}):
                    return 0
                continue
            request_id = _sanitize_req_id(request.get("id"))
            op = request.get("op")
            if op == "quit":
                _safe_reply({"id": request_id, "ok": True})
                break
            if op == "info":
                if not _safe_reply({"id": request_id, "ok": True, "info": embedder.info}):
                    return 0
                continue
            raw_inputs = request.get("inputs")
            if raw_inputs is None:
                inputs: list[Any] = []
            elif isinstance(raw_inputs, list):
                inputs = raw_inputs
            else:
                inputs = [raw_inputs]
            t_op0 = time.perf_counter()
            if hasattr(embedder, "_last_timing_ms"):
                embedder._last_timing_ms = None
            if op == "text":
                vectors, errors = embedder.text(inputs)
            elif op in ("image", "audio"):
                vectors, errors = embedder.media(op, inputs, request.get("budget"))
            else:
                raise ValueError(f"unknown op {op!r}")
            if len(vectors) != len(inputs):
                raise RuntimeError(f"embedder returned {len(vectors)} vector(s) for {len(inputs)} input(s)")
            if len(errors) != len(inputs):
                raise RuntimeError(f"embedder returned {len(errors)} error(s) for {len(inputs)} input(s)")
            packed = pack_vectors(vectors, errors=errors, dim=DIM)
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
                    "id": request_id,
                    "ok": True,
                    "dim": DIM,
                    "count": len(inputs),
                    "vectors": packed,
                    "errors": errors,
                    "timing_ms": timing,
                }
            ):
                return 0
        except Exception as error:
            if _is_broken_pipe(error, allow_einval=False):
                return 0
            log(f"op={op!r} id={request_id} failed: {type(error).__name__}: {error}")
            if not _safe_reply({"id": _sanitize_req_id(request_id), "ok": False, "error": _format_error(error, 500)}):
                return 0
    return 0


def main(argv: list[str] | None = None) -> int:
    configure_stdio()
    _install_signal_handlers()
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--model", default="google/embeddinggemma-2")
    parser.add_argument("--text-only", action="store_true", help="load only the 271M text part (for queries)")
    args = parser.parse_args(argv)
    isolate_protocol_stdout()
    try:
        try:
            embedder = Embedder(args.model, args.text_only)
        except Exception as error:
            log(f"startup failed: {type(error).__name__}: {error}")
            _safe_reply({"ready": False, "error": _format_error(error, 500)})
            return 1
        log(f"ready in {embedder.info['load_seconds']} s ({'text-only' if args.text_only else 'full'})")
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
