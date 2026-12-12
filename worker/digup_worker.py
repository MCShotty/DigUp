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
_MIN_NORM = 1e-30
_SURROGATE_RE = re.compile(r"[\ud800-\udfff]")


def configure_stdio() -> None:
    """Force UTF-8 and LF newlines on stdio streams."""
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


def _is_broken_pipe(exc: BaseException) -> bool:
    if isinstance(exc, BrokenPipeError):
        return True
    if isinstance(exc, OSError) and exc.errno in (errno.EPIPE, errno.ESHUTDOWN):
        return True
    return False


def _install_signal_handlers() -> None:
    """Convert SIGTERM/SIGINT into SystemExit(0) for clean shutdown."""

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
    if arr.size == 0:
        if arr.ndim == 2 and arr.shape != (0, dim):
            raise ValueError(f"unexpected empty vectors shape {arr.shape}, expected (0, {dim})")
        return ""
    if arr.ndim != 2 or arr.shape[1] != dim:
        raise ValueError(f"unexpected vectors shape {arr.shape}, expected (N, {dim})")
    if not np.all(np.isfinite(arr)):
        raise ValueError("packed vectors contain non-finite values")
    if errors is not None:
        if len(errors) != arr.shape[0]:
            raise ValueError(f"errors length {len(errors)} does not match vector count {arr.shape[0]}")
        for idx, err in enumerate(errors):
            if err is None:
                row64 = arr[idx].astype(np.float64)
                max_abs = float(np.max(np.abs(row64)))
                if not math.isfinite(max_abs) or max_abs <= _MIN_NORM:
                    raise ValueError(f"vector {idx} has zero or degenerate norm without an item error")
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
    def __init__(self, model: str, text_only: bool) -> None:
        import mlx.core as mx

        self.mx = mx
        self.text_only = text_only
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
        self.info = {
            "model": model,
            "revision": Path(path).name,
            "runtime": f"mlx-{mx.__version__}+mlx-vlm-{mlx_vlm_source()}",
            "dtype": "bf16",
            "dim": DIM,
            "text_only": text_only,
            "load_seconds": round(time.perf_counter() - started, 2),
        }

    def _clear_cache(self) -> None:
        clear = getattr(self.mx, "clear_cache", None)
        if clear is None:
            metal = getattr(self.mx, "metal", None)
            clear = getattr(metal, "clear_cache", None) if metal is not None else None
        if callable(clear):
            try:
                clear()
            except Exception:
                pass

    def _vectors(self, output: Any) -> np.ndarray:
        raw = np.array(output.text_embeds.astype(self.mx.float32))
        return validate_and_normalize_rows(raw, DIM)

    def _text_batch(self, batch: list[str]) -> np.ndarray:
        clean_batch = [sanitize_text(item) for item in batch]
        tokens = self.tokenizer(clean_batch, padding=True, truncation=True, max_length=2048, return_tensors="np")
        return self._vectors(self.model(**{k: self.mx.array(v) for k, v in tokens.items()}))

    def text(self, inputs: list[Any]) -> tuple[np.ndarray, list[str | None]]:
        if not inputs:
            return np.zeros((0, DIM), dtype=np.float32), []
        rows: list[np.ndarray] = []
        errors: list[str | None] = []
        size = BATCH["text"]
        for i in range(0, len(inputs), size):
            batch = inputs[i : i + size]
            try:
                rows.append(self._text_batch(batch))
                errors.extend([None] * len(batch))
            except Exception as batch_error:
                log(f"text batch failed ({type(batch_error).__name__}: {batch_error}); retrying item by item")
                self._clear_cache()
                for item in batch:
                    try:
                        rows.append(self._text_batch([item]))
                        errors.append(None)
                    except Exception as item_error:
                        rows.append(np.zeros((1, DIM), dtype=np.float32))
                        errors.append(f"{type(item_error).__name__}: {item_error}"[:300])
        return np.concatenate(rows, axis=0), errors

    def media(self, kind: str, inputs: list[Any], budget: int | None = None) -> tuple[np.ndarray, list[str | None]]:
        if self.processor is None:
            raise RuntimeError("this worker was started --text-only")
        if kind == "image":
            resolved_budget = 280 if budget is None else budget
            if isinstance(resolved_budget, bool) or resolved_budget not in BUDGETS:
                raise ValueError(f"budget must be one of {BUDGETS}, got {resolved_budget!r}")
            self.processor.image_processor.max_soft_tokens = resolved_budget
        if not inputs:
            return np.zeros((0, DIM), dtype=np.float32), []
        rows: list[np.ndarray] = []
        errors: list[str | None] = []
        size = BATCH[kind]
        for i in range(0, len(inputs), size):
            batch = inputs[i : i + size]
            try:
                rows.append(self._media_batch(kind, batch))
                errors.extend([None] * len(batch))
            except Exception as batch_error:
                log(f"{kind} batch failed ({type(batch_error).__name__}: {batch_error}); retrying item by item")
                self._clear_cache()
                # One unreadable file must not sink its neighbours: retry the batch item by item.
                for path in batch:
                    try:
                        rows.append(self._media_batch(kind, [path]))
                        errors.append(None)
                    except Exception as item_error:
                        rows.append(np.zeros((1, DIM), dtype=np.float32))
                        errors.append(f"{type(item_error).__name__}: {item_error}"[:300])
        return np.concatenate(rows, axis=0), errors

    def _media_batch(self, kind: str, paths: list[Any]) -> np.ndarray:
        conversations = [[{"role": "user", "content": [{"type": kind, "url": str(p)}]}] for p in paths]
        inputs = self.processor.apply_chat_template(conversations, tokenize=True, return_dict=True, return_tensors="mlx")
        return self._vectors(self.model(**inputs))


def reply(message: dict[str, Any]) -> None:
    payload = json.dumps(message, separators=(",", ":"), allow_nan=False) + "\n"
    sys.stdout.write(payload)
    sys.stdout.flush()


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

    for line in sys.stdin:
        stripped = line.strip()
        if not stripped:
            continue
        request_id = None
        op = None
        try:
            request = json.loads(stripped)
            if not isinstance(request, dict):
                log(f"non-object json on stdin: {type(request).__name__}")
                if not _safe_reply({"id": None, "ok": False, "error": "request must be a JSON object"}):
                    return 0
                continue
            request_id = request.get("id")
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
            if op == "text":
                vectors, errors = embedder.text(inputs)
            elif op in ("image", "audio"):
                vectors, errors = embedder.media(op, inputs, request.get("budget"))
            else:
                raise ValueError(f"unknown op {op!r}")
            packed = pack_vectors(vectors, errors=errors, dim=DIM)
            if not _safe_reply(
                {
                    "id": request_id,
                    "ok": True,
                    "dim": DIM,
                    "count": len(inputs),
                    "vectors": packed,
                    "errors": errors,
                }
            ):
                return 0
        except Exception as error:
            if _is_broken_pipe(error):
                return 0
            log(f"op={op!r} id={request_id} failed: {type(error).__name__}: {error}")
            if not _safe_reply({"id": request_id, "ok": False, "error": f"{type(error).__name__}: {error}"[:500]}):
                return 0
    return 0


def main(argv: list[str] | None = None) -> int:
    configure_stdio()
    _install_signal_handlers()
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--model", default="google/embeddinggemma-2")
    parser.add_argument("--text-only", action="store_true", help="load only the 271M text part (for queries)")
    args = parser.parse_args(argv)

    try:
        embedder = Embedder(args.model, args.text_only)
    except Exception as error:
        log(f"startup failed: {type(error).__name__}: {error}")
        _safe_reply({"ready": False, "error": f"{type(error).__name__}: {error}"})
        return 1
    log(f"ready in {embedder.info['load_seconds']} s ({'text-only' if args.text_only else 'full'})")
    try:
        return serve(embedder)
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
