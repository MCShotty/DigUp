"""DigUp Intel NPU embedding worker: EmbeddingGemma 2 on LiteRT-LM + OpenVINO.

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

Also supports `--probe` to check whether OpenVINO detects an Intel NPU and
LiteRT-LM can load its OpenVINO dispatch library without loading a model.
"""

from __future__ import annotations

import argparse
import base64
import ctypes
import importlib.metadata
import importlib.resources
import io
import json
import os
import platform
import re
import sys
import time
import wave
from pathlib import Path
from typing import Any

import numpy as np

DIM = 768
TEXT_BATCH = 16
# LiteRT-LM EmbeddingGemma 2 bundles expose 70 and 140 vision soft-token signatures.
SUPPORTED_VISION_BUDGETS = (70, 140)
MAX_AUDIO_SECONDS = 30.0

MODEL_REPO = "litert-community/embeddinggemma-2-740m-litert-lm"
MODEL_REVISION = "66011bd4f00a8b36a1d3c4ae7bf908b4891b4881"
PTL_MODEL_FILE = "embeddinggemma-2-740m_Intel_PTL.litertlm"
UNCOMPILED_MODEL_FILE = "embeddinggemma-2-740m_NPU_Uncompiled.litertlm"

# Versioned runtime tag for DigUp's index fingerprint (like llama.cpp-vectors1).
# Only bump this if a LiteRT-LM/OpenVINO change alters the embedding space.
RUNTIME_TAG = "litert-lm-intel-npu-v1"
DTYPE_TAG = "litert-qat-int4+int8"

_DISPATCH_LIB_NAMES = (
    "LiteRtDispatch.dll",
    "libLiteRtDispatch.so",
    "libLiteRtDispatch_OpenVino.so",
    "libLiteRtDispatch_IntelOpenVino.so",
)


def log(*parts: Any) -> None:
    print("[intel-npu worker]", *parts, file=sys.stderr, flush=True)


def reply(message: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(message, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def clamp_vision_budget(budget: int | None) -> int:
    """Map DigUp's vision budgets (70/140/280/560/1120) to LiteRT-LM's (70/140)."""
    if budget is not None and budget <= 70:
        return 70
    return 140


def _prepend_env_path(var_name: str, directory: str) -> None:
    current = os.environ.get(var_name, "")
    parts = [p for p in current.split(os.pathsep) if p]
    if sys.platform == "win32":
        exists = any(p.lower() == directory.lower() for p in parts)
    else:
        exists = directory in parts
    if not exists:
        os.environ[var_name] = os.pathsep.join([directory] + parts)


def _dir_has_dispatch_lib(directory: Path) -> bool:
    if not directory.is_dir():
        return False
    try:
        entries = list(directory.iterdir())
    except OSError:
        return False
    for entry in entries:
        if not entry.is_file():
            continue
        lower = entry.name.lower()
        if lower.startswith("litertdispatch") and lower.endswith(".dll"):
            return True
        if lower.startswith("liblitertdispatch") and (lower.endswith(".so") or ".so." in lower):
            return True
    return False


def _register_openvino_libs(ov_module: Any) -> str | None:
    """Ensure OpenVINO's native libraries are discoverable by the dynamic loader."""
    ov_file = getattr(ov_module, "__file__", None)
    if not ov_file:
        return None
    libs_dir = Path(ov_file).resolve().parent / "libs"
    if not libs_dir.is_dir():
        return None
    libs_str = str(libs_dir)
    if sys.platform == "win32":
        _prepend_env_path("PATH", libs_str)
        add_dll_directory = getattr(os, "add_dll_directory", None)
        if add_dll_directory is not None:
            try:
                add_dll_directory(libs_str)
            except OSError:
                pass
    else:
        _prepend_env_path("LD_LIBRARY_PATH", libs_str)
        # Preload libopenvino so dlopen'd LiteRT dispatch plugins resolve symbols
        # even when LD_LIBRARY_PATH was modified after process startup.
        for candidate in ("libtbb.so.12", "libopenvino.so"):
            so_path = libs_dir / candidate
            if so_path.is_file():
                try:
                    ctypes.CDLL(str(so_path), mode=ctypes.RTLD_GLOBAL)
                except OSError:
                    pass
    return libs_str


def find_dispatch_lib_dir(explicit: str | None = None) -> str | None:
    """Locate the Intel OpenVINO LiteRT dispatch library directory."""
    candidates: list[Path] = []
    for raw in (
        explicit,
        os.environ.get("DIGUP_LITERT_DISPATCH_DIR"),
        os.environ.get("LITERT_DISPATCH_LIB_DIR"),
    ):
        if raw:
            candidates.append(Path(raw))

    # Bundled beside this worker script (packaged installs or custom staging).
    worker_dir = Path(__file__).resolve().parent
    candidates.append(worker_dir / "dispatch")
    candidates.append(worker_dir / "vendors" / "intel_openvino" / "dispatch")

    # Inside the installed litert_lm wheel (Windows x64 ships LiteRtDispatch.dll here).
    try:
        pkg_root = Path(str(importlib.resources.files("litert_lm")))
        candidates.append(pkg_root / "vendors" / "intel_openvino" / "dispatch")
    except Exception:
        pass

    # Inside ai_edge_litert if installed (Linux & Windows vendor dispatch location).
    try:
        litert_root = Path(str(importlib.resources.files("ai_edge_litert")))
        candidates.append(litert_root / "vendors" / "intel_openvino" / "dispatch")
    except Exception:
        pass

    if sys.platform != "win32":
        candidates.extend(
            [
                Path("/usr/lib/litert/intel_openvino"),
                Path("/usr/local/lib/litert/intel_openvino"),
                Path("/opt/intel/litert/dispatch"),
            ]
        )

    for candidate in candidates:
        if _dir_has_dispatch_lib(candidate):
            return str(candidate)
    return None


def _recommended_model_variant(npu_name: str) -> str:
    """Pick 'ptl' for Panther Lake (NPU 5 / 50xx) and 'uncompiled' otherwise."""
    upper = npu_name.upper()
    if any(token in upper for token in ("PANTHER", "PTL", "NPU 5", "50XX", "5000", "SERIES 3")):
        return "ptl"
    return "uncompiled"


def probe_npu(dispatch_lib_dir: str | None = None) -> dict[str, Any]:
    """Check OpenVINO NPU device availability and LiteRT-LM readiness."""
    result: dict[str, Any] = {
        "available": False,
        "platform": sys.platform,
        "arch": platform.machine(),
        "devices": [],
        "npu_name": None,
        "recommended_model": "uncompiled",
        "dispatch_lib_dir": None,
        "litert_lm_version": None,
        "openvino_version": None,
        "error": None,
    }
    try:
        import litert_lm  # noqa: F401
    except Exception as error:
        result["error"] = f"litert_lm not importable: {error}"
        return result

    try:
        result["litert_lm_version"] = importlib.metadata.version("litert-lm-api")
    except Exception:
        result["litert_lm_version"] = "unknown"

    try:
        import openvino as ov
    except Exception as error:
        result["error"] = f"openvino not importable: {error}"
        return result

    result["openvino_version"] = getattr(ov, "__version__", "unknown")
    _register_openvino_libs(ov)

    try:
        core = ov.Core()
        devices = list(core.available_devices)
        result["devices"] = devices
    except Exception as error:
        result["error"] = f"OpenVINO Core initialization failed: {error}"
        return result

    if "NPU" not in devices:
        result["error"] = f"no Intel NPU reported by OpenVINO (devices: {devices})"
        return result

    npu_name = "Intel NPU"
    try:
        npu_name = str(core.get_property("NPU", "FULL_DEVICE_NAME"))
    except Exception:
        pass
    result["npu_name"] = npu_name
    result["recommended_model"] = _recommended_model_variant(npu_name)

    resolved_dispatch = find_dispatch_lib_dir(dispatch_lib_dir)
    result["dispatch_lib_dir"] = resolved_dispatch
    if resolved_dispatch is None:
        result["error"] = (
            "LiteRT Intel OpenVINO dispatch library not found; "
            "set DIGUP_LITERT_DISPATCH_DIR or install a wheel with Intel OpenVINO dispatch"
        )
        return result

    result["available"] = True
    return result


def resolve_model_path(model_arg: str) -> Path:
    """Resolve a .litertlm file path from a file, directory, or HF cache."""
    path = Path(model_arg)
    if path.is_file():
        return path
    if path.is_dir():
        for name in (PTL_MODEL_FILE, UNCOMPILED_MODEL_FILE):
            candidate = path / name
            if candidate.is_file():
                return candidate
        litert_files = sorted(path.glob("*.litertlm"))
        if litert_files:
            return litert_files[0]
        raise FileNotFoundError(f"no .litertlm model file found in {path}")
    raise FileNotFoundError(f"model path does not exist: {path}")


def load_image_content(path: str, content_cls: Any) -> Any:
    """Read an image file into LiteRT-LM Content, transcoding non-PNG/JPEG formats."""
    file_path = Path(path)
    if not file_path.is_file():
        raise FileNotFoundError(f"image not found: {path}")
    suffix = file_path.suffix.lower()
    if suffix in (".jpg", ".jpeg", ".png"):
        return content_cls.ImageFile(str(file_path))

    # BMP (used by `digup speed --model`), WebP, GIF, TIFF, etc.: normalize to RGB PNG bytes.
    from PIL import Image

    with Image.open(file_path) as image:
        rgb = image.convert("RGB")
        buffer = io.BytesIO()
        rgb.save(buffer, format="PNG")
        return content_cls.ImageBytes(buffer.getvalue())


def load_audio_content(path: str, content_cls: Any, max_seconds: float = MAX_AUDIO_SECONDS) -> Any:
    """Read an audio file into LiteRT-LM Content, capping WAV clips to `max_seconds`."""
    file_path = Path(path)
    if not file_path.is_file():
        raise FileNotFoundError(f"audio not found: {path}")

    if file_path.suffix.lower() == ".wav":
        try:
            with wave.open(str(file_path), "rb") as reader:
                rate = reader.getframerate()
                frames = reader.getnframes()
                max_frames = int(rate * max_seconds)
                if rate > 0 and frames > max_frames:
                    params = reader.getparams()
                    clipped = reader.readframes(max_frames)
                    buffer = io.BytesIO()
                    with wave.open(buffer, "wb") as writer:
                        writer.setnchannels(params.nchannels)
                        writer.setsampwidth(params.sampwidth)
                        writer.setframerate(params.framerate)
                        writer.writeframes(clipped)
                    return content_cls.AudioBytes(buffer.getvalue())
        except wave.Error:
            # Let LiteRT-LM attempt decoding if it is a non-PCM WAV container.
            pass

    return content_cls.AudioFile(str(file_path))


def _l2_normalize(vector: np.ndarray) -> np.ndarray:
    norm = float(np.linalg.norm(vector))
    if norm > 0.0 and np.isfinite(norm):
        return (vector / norm).astype(np.float32, copy=False)
    return np.zeros(vector.shape, dtype=np.float32)


def _create_embedding_engine(litert_lm: Any, engine_kwargs: dict[str, Any]) -> Any:
    """Create a LiteRT-LM EmbeddingEngine, clamping max_input_length if the model's signature is shorter."""
    try:
        return litert_lm.EmbeddingEngine(**engine_kwargs)
    except Exception as error:
        match = re.search(r"maximum available signature length \((\d+)\)", str(error))
        requested = engine_kwargs.get("max_input_length")
        if match and isinstance(requested, int):
            cap = int(match.group(1))
            if 0 < cap < requested:
                log(f"clamping max_input_length from {requested} to model signature limit {cap}")
                clamped = dict(engine_kwargs)
                clamped["max_input_length"] = cap
                return litert_lm.EmbeddingEngine(**clamped)
        raise


class IntelNPUEmbedder:
    """EmbeddingGemma 2 running on Intel NPU via LiteRT-LM + OpenVINO."""

    def __init__(
        self,
        model_path: str,
        text_only: bool,
        cache_dir: str | None = None,
        dispatch_lib_dir: str | None = None,
    ) -> None:
        import litert_lm
        import openvino as ov

        self._litert_lm = litert_lm
        self.text_only = text_only
        resolved_model = resolve_model_path(model_path)

        _register_openvino_libs(ov)
        core = ov.Core()
        available_devices = list(core.available_devices)
        if "NPU" not in available_devices:
            raise RuntimeError(
                f"Intel NPU is not available in OpenVINO (devices: {available_devices})"
            )

        resolved_dispatch = find_dispatch_lib_dir(dispatch_lib_dir)
        if resolved_dispatch is None:
            raise RuntimeError(
                "LiteRT Intel OpenVINO dispatch library not found; "
                "set DIGUP_LITERT_DISPATCH_DIR or install litert-lm-api with Intel OpenVINO dispatch"
            )

        if cache_dir:
            Path(cache_dir).mkdir(parents=True, exist_ok=True)

        started = time.perf_counter()
        npu_backend = litert_lm.Backend.NPU(litert_dispatch_lib_dir=resolved_dispatch)
        vision_backend = None if text_only else npu_backend
        audio_backend = None if text_only else npu_backend

        # Initialize with the largest vision budget supported by EmbeddingGemma 2 .litertlm (140),
        # so per-request budgets of both 70 (video frames) and 140 (photos/screenshots/pages) work.
        # Official EmbeddingGemma 2 Intel NPU .litertlm bundles expose a maximum signature length of 1024.
        engine_kwargs: dict[str, Any] = {
            "model_path": str(resolved_model),
            "backend": npu_backend,
            "vision_backend": vision_backend,
            "audio_backend": audio_backend,
            "cache_dir": cache_dir,
            "max_input_length": 512 if text_only else 1024,
        }
        if not text_only:
            engine_kwargs["vision_tokens_per_image"] = max(SUPPORTED_VISION_BUDGETS)

        self.engine = _create_embedding_engine(litert_lm, engine_kwargs)

        # Warm up NPU pipelines at load time (matches LlamaEmbedder & digup_worker.py).
        warmup_opts = self._text_options()
        for _ in range(2):
            _ = self.engine.compute_embedding(
                "task: search result | query: warm up",
                options=warmup_opts,
            )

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
            f"model={resolved_model.name}, dispatch={resolved_dispatch})"
        )

    def _text_options(self) -> Any:
        return self._litert_lm.EmbeddingOptions(
            normalize=True,
            insert_special_tokens=True,
            input_overflow_strategy=self._litert_lm.InputOverflowStrategy.TRUNCATE,
            output_size=DIM,
        )

    def _image_options(self, budget: int | None) -> Any:
        return self._litert_lm.EmbeddingOptions(
            normalize=True,
            insert_special_tokens=True,
            output_size=DIM,
            vision_tokens_per_image=clamp_vision_budget(budget),
        )

    def _audio_options(self) -> Any:
        return self._litert_lm.EmbeddingOptions(
            normalize=True,
            insert_special_tokens=True,
            output_size=DIM,
        )

    def _extract_vector(self, response: Any) -> np.ndarray:
        vec = np.asarray(response.embedding, dtype=np.float32)
        if vec.shape != (DIM,):
            raise ValueError(f"expected {DIM}-dim embedding, got shape {vec.shape}")
        if not np.all(np.isfinite(vec)):
            raise ValueError("embedding contained non-finite values")
        return _l2_normalize(vec)

    def text(self, inputs: list[str]) -> tuple[np.ndarray, list[str | None]]:
        if not inputs:
            return np.zeros((0, DIM), dtype=np.float32), []
        options = self._text_options()
        rows: list[np.ndarray] = []
        errors: list[str | None] = []
        for start in range(0, len(inputs), TEXT_BATCH):
            batch = inputs[start : start + TEXT_BATCH]
            try:
                responses = self.engine.compute_embedding_batch(batch, options=options)
                for response in responses:
                    rows.append(self._extract_vector(response))
                errors.extend([None] * len(batch))
            except Exception:
                # Isolate failures item by item so one bad input never drops its batch.
                for item in batch:
                    try:
                        response = self.engine.compute_embedding(item, options=options)
                        rows.append(self._extract_vector(response))
                        errors.append(None)
                    except Exception as item_error:
                        rows.append(np.zeros(DIM, dtype=np.float32))
                        errors.append(f"{type(item_error).__name__}: {item_error}"[:300])
        return np.vstack(rows).astype(np.float32, copy=False), errors

    def image(self, paths: list[str], budget: int | None = None) -> tuple[np.ndarray, list[str | None]]:
        if self.text_only:
            raise RuntimeError("this worker was started --text-only")
        if not paths:
            return np.zeros((0, DIM), dtype=np.float32), []
        options = self._image_options(budget)
        rows: list[np.ndarray] = []
        errors: list[str | None] = []
        for path in paths:
            try:
                content = load_image_content(path, self._litert_lm.Content)
                response = self.engine.compute_embedding([content], options=options)
                rows.append(self._extract_vector(response))
                errors.append(None)
            except Exception as item_error:
                rows.append(np.zeros(DIM, dtype=np.float32))
                errors.append(f"{type(item_error).__name__}: {item_error}"[:300])
        return np.vstack(rows).astype(np.float32, copy=False), errors

    def audio(self, paths: list[str]) -> tuple[np.ndarray, list[str | None]]:
        if self.text_only:
            raise RuntimeError("this worker was started --text-only")
        if not paths:
            return np.zeros((0, DIM), dtype=np.float32), []
        options = self._audio_options()
        rows: list[np.ndarray] = []
        errors: list[str | None] = []
        for path in paths:
            try:
                content = load_audio_content(path, self._litert_lm.Content)
                response = self.engine.compute_embedding([content], options=options)
                rows.append(self._extract_vector(response))
                errors.append(None)
            except Exception as item_error:
                rows.append(np.zeros(DIM, dtype=np.float32))
                errors.append(f"{type(item_error).__name__}: {item_error}"[:300])
        return np.vstack(rows).astype(np.float32, copy=False), errors

    def close(self) -> None:
        if getattr(self, "engine", None) is not None:
            self.engine.close()


def serve(embedder: Any, stdin: Any = None) -> int:
    """Serve DigUp's JSON-lines embedding protocol until quit or EOF."""
    stream = stdin if stdin is not None else sys.stdin
    reply({"ready": True, "info": embedder.info})
    try:
        for line in stream:
            if not line.strip():
                continue
            request_id = None
            try:
                request = json.loads(line)
                request_id = request.get("id")
                op = request.get("op")
                if op == "quit":
                    reply({"id": request_id, "ok": True})
                    break
                if op == "info":
                    reply({"id": request_id, "ok": True, "info": embedder.info})
                    continue
                inputs = request.get("inputs") or []
                if op == "text":
                    vectors, errors = embedder.text(inputs)
                elif op == "image":
                    vectors, errors = embedder.image(inputs, request.get("budget"))
                elif op == "audio":
                    vectors, errors = embedder.audio(inputs)
                else:
                    raise ValueError(f"unknown op {op!r}")
                reply(
                    {
                        "id": request_id,
                        "ok": True,
                        "dim": DIM,
                        "count": len(inputs),
                        "vectors": base64.b64encode(vectors.astype("<f4").tobytes()).decode("ascii"),
                        "errors": errors,
                    }
                )
            except Exception as error:
                reply({"id": request_id, "ok": False, "error": f"{type(error).__name__}: {error}"[:500]})
    finally:
        embedder.close()
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--probe", action="store_true", help="check Intel NPU & LiteRT-LM availability as JSON")
    parser.add_argument("--model", help="path to a .litertlm file or a folder containing one")
    parser.add_argument("--text-only", action="store_true", help="load only the text tower (for queries)")
    parser.add_argument("--cache-dir", help="directory for OpenVINO compiled NPU model cache")
    parser.add_argument("--dispatch-lib-dir", help="directory containing the LiteRT Intel OpenVINO dispatch library")
    args = parser.parse_args(argv)

    if args.probe:
        reply(probe_npu(dispatch_lib_dir=args.dispatch_lib_dir))
        return 0

    if not args.model:
        reply({"ready": False, "error": "--model is required"})
        return 1

    try:
        embedder = IntelNPUEmbedder(
            model_path=args.model,
            text_only=args.text_only,
            cache_dir=args.cache_dir,
            dispatch_lib_dir=args.dispatch_lib_dir,
        )
    except Exception as error:
        reply({"ready": False, "error": f"{type(error).__name__}: {error}"})
        return 1

    return serve(embedder)


if __name__ == "__main__":
    sys.exit(main())
