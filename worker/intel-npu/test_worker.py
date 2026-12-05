"""Unit tests for the Intel NPU LiteRT-LM + OpenVINO worker (no NPU hardware required)."""

from __future__ import annotations

import base64
import io
import json
import sys
import tempfile
import types
import unittest
import wave
from pathlib import Path
from unittest import mock

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import digup_npu_worker as worker  # noqa: E402


class _FakeContent:
    class ImageFile:
        def __init__(self, absolute_path: str):
            self.absolute_path = absolute_path

    class ImageBytes:
        def __init__(self, data: bytes):
            self.bytes = data

    class AudioFile:
        def __init__(self, absolute_path: str):
            self.absolute_path = absolute_path

    class AudioBytes:
        def __init__(self, data: bytes):
            self.bytes = data


class _FakeEmbeddingResponse:
    def __init__(self, values: list[float]):
        self.embedding = values


class _FakeEmbeddingOptions:
    def __init__(self, **kwargs):
        self.__dict__.update(kwargs)


class _FakeInputOverflowStrategy:
    CHUNK_AND_AVERAGE = 0
    TRUNCATE = 1
    ERROR = 2


class _FakeBackend:
    class NPU:
        def __init__(self, litert_dispatch_lib_dir: str | None = None):
            self.litert_dispatch_lib_dir = litert_dispatch_lib_dir


class _FakeEmbeddingEngine:
    last_init_kwargs = None
    last_options = None
    fail_on_input = None

    def __init__(self, **kwargs):
        _FakeEmbeddingEngine.last_init_kwargs = kwargs
        self.closed = False

    def compute_embedding(self, contents, options=None):
        _FakeEmbeddingEngine.last_options = options
        if _FakeEmbeddingEngine.fail_on_input and contents == _FakeEmbeddingEngine.fail_on_input:
            raise RuntimeError("boom on bad item")
        vec = np.zeros(worker.DIM, dtype=np.float32)
        vec[0] = 3.0
        vec[1] = 4.0
        return _FakeEmbeddingResponse(vec.tolist())

    def compute_embedding_batch(self, contents_batch, options=None):
        _FakeEmbeddingEngine.last_options = options
        if _FakeEmbeddingEngine.fail_on_input in contents_batch:
            raise RuntimeError("batch failure")
        return [self.compute_embedding(item, options=options) for item in contents_batch]

    def close(self):
        self.closed = True


def _make_fake_modules(available_devices: list[str], full_name: str = "Intel(R) AI Boost (Panther Lake)"):
    fake_litert = types.ModuleType("litert_lm")
    fake_litert.Backend = _FakeBackend
    fake_litert.Content = _FakeContent
    fake_litert.EmbeddingEngine = _FakeEmbeddingEngine
    fake_litert.EmbeddingOptions = _FakeEmbeddingOptions
    fake_litert.InputOverflowStrategy = _FakeInputOverflowStrategy

    class _FakeCore:
        @property
        def available_devices(self):
            return available_devices

        def get_property(self, device, prop):
            if device == "NPU" and prop == "FULL_DEVICE_NAME":
                return full_name
            raise KeyError(prop)

    fake_ov = types.ModuleType("openvino")
    fake_ov.__version__ = "2026.5.0"
    fake_ov.Core = _FakeCore
    return fake_litert, fake_ov


def _write_wav(path: Path, seconds: float, rate: int = 16000) -> None:
    frames = int(rate * seconds)
    with wave.open(str(path), "wb") as writer:
        writer.setnchannels(1)
        writer.setsampwidth(2)
        writer.setframerate(rate)
        writer.writeframes(b"\x00\x00" * frames)


def _write_bmp(path: Path, width: int = 8, height: int = 8) -> None:
    row = (width * 3 + 3) // 4 * 4
    pixel_bytes = bytes([128] * (row * height))
    file_size = 54 + len(pixel_bytes)
    header = (
        b"BM"
        + file_size.to_bytes(4, "little")
        + (0).to_bytes(4, "little")
        + (54).to_bytes(4, "little")
        + (40).to_bytes(4, "little")
        + width.to_bytes(4, "little")
        + height.to_bytes(4, "little")
        + (1).to_bytes(2, "little")
        + (24).to_bytes(2, "little")
        + (0).to_bytes(4, "little")
        + len(pixel_bytes).to_bytes(4, "little")
        + (2835).to_bytes(4, "little")
        + (2835).to_bytes(4, "little")
        + (0).to_bytes(4, "little")
        + (0).to_bytes(4, "little")
    )
    path.write_bytes(header + pixel_bytes)


class IntelNPUWorkerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.dispatch_dir = self.root / "dispatch"
        self.dispatch_dir.mkdir()
        (self.dispatch_dir / "libLiteRtDispatch.so").write_bytes(b"stub")
        self.model_file = self.root / worker.PTL_MODEL_FILE
        self.model_file.write_bytes(b"fake-litertlm")
        _FakeEmbeddingEngine.last_init_kwargs = None
        _FakeEmbeddingEngine.last_options = None
        _FakeEmbeddingEngine.fail_on_input = None

    def tearDown(self):
        self.tmp.cleanup()

    def test_clamp_vision_budget(self):
        self.assertEqual(worker.clamp_vision_budget(70), 70)
        self.assertEqual(worker.clamp_vision_budget(140), 140)
        self.assertEqual(worker.clamp_vision_budget(280), 140)
        self.assertEqual(worker.clamp_vision_budget(560), 140)
        self.assertEqual(worker.clamp_vision_budget(None), 140)

    def test_recommended_model_variant(self):
        self.assertEqual(worker._recommended_model_variant("Intel(R) AI Boost NPU 5000 (Panther Lake)"), "ptl")
        self.assertEqual(worker._recommended_model_variant("Intel(R) AI Boost"), "uncompiled")
        self.assertEqual(worker._recommended_model_variant("Intel(R) NPU 4000 Lunar Lake"), "uncompiled")

    def test_probe_with_npu_present(self):
        fake_litert, fake_ov = _make_fake_modules(["CPU", "GPU", "NPU"], "Intel(R) AI Boost Panther Lake")
        with mock.patch.dict(sys.modules, {"litert_lm": fake_litert, "openvino": fake_ov}):
            result = worker.probe_npu(dispatch_lib_dir=str(self.dispatch_dir))
        self.assertTrue(result["available"])
        self.assertEqual(result["recommended_model"], "ptl")
        self.assertEqual(result["dispatch_lib_dir"], str(self.dispatch_dir))
        self.assertIsNone(result["error"])

    def test_dispatch_lib_discovery_linux_and_windows_names(self):
        linux_dir = self.root / "linux-dispatch"
        linux_dir.mkdir()
        (linux_dir / "libLiteRtDispatch_IntelOpenvino.so").write_bytes(b"elf")
        self.assertEqual(worker.find_dispatch_lib_dir(str(linux_dir)), str(linux_dir))

        win_dir = self.root / "win-dispatch"
        win_dir.mkdir()
        (win_dir / "LiteRtDispatch.dll").write_bytes(b"mz")
        self.assertEqual(worker.find_dispatch_lib_dir(str(win_dir)), str(win_dir))

        empty_dir = self.root / "empty-dispatch"
        empty_dir.mkdir()
        self.assertFalse(worker._dir_has_dispatch_lib(empty_dir))

    def test_probe_without_npu(self):
        fake_litert, fake_ov = _make_fake_modules(["CPU", "GPU"])
        with mock.patch.dict(sys.modules, {"litert_lm": fake_litert, "openvino": fake_ov}):
            result = worker.probe_npu(dispatch_lib_dir=str(self.dispatch_dir))
        self.assertFalse(result["available"])
        self.assertIn("no Intel NPU", result["error"])

    def test_resolve_model_from_directory(self):
        self.assertEqual(worker.resolve_model_path(str(self.root)), self.model_file)

    def test_load_image_passes_png_directly_and_transcodes_bmp(self):
        png = self.root / "sample.png"
        png.write_bytes(b"\x89PNG\r\n\x1a\n")
        content = worker.load_image_content(str(png), _FakeContent)
        self.assertIsInstance(content, _FakeContent.ImageFile)

        bmp = self.root / "sample.bmp"
        _write_bmp(bmp)
        try:
            import PIL  # noqa: F401
        except ImportError:
            self.skipTest("Pillow not installed in test Python")
        bmp_content = worker.load_image_content(str(bmp), _FakeContent)
        self.assertIsInstance(bmp_content, _FakeContent.ImageBytes)
        self.assertTrue(bmp_content.bytes.startswith(b"\x89PNG\r\n\x1a\n"))

    def test_load_audio_caps_wav_at_30s(self):
        short_wav = self.root / "short.wav"
        _write_wav(short_wav, seconds=5.0)
        short_content = worker.load_audio_content(str(short_wav), _FakeContent)
        self.assertIsInstance(short_content, _FakeContent.AudioFile)

        long_wav = self.root / "long.wav"
        _write_wav(long_wav, seconds=35.0)
        long_content = worker.load_audio_content(str(long_wav), _FakeContent)
        self.assertIsInstance(long_content, _FakeContent.AudioBytes)
        with wave.open(io.BytesIO(long_content.bytes), "rb") as reader:
            self.assertEqual(reader.getnframes(), 16000 * 30)

    def test_embedder_protocol_and_error_isolation(self):
        fake_litert, fake_ov = _make_fake_modules(["CPU", "NPU"])
        cache_dir = self.root / "cache"
        png = self.root / "pic.png"
        png.write_bytes(b"\x89PNG\r\n\x1a\n")
        wav = self.root / "clip.wav"
        _write_wav(wav, seconds=2.0)

        with mock.patch.dict(sys.modules, {"litert_lm": fake_litert, "openvino": fake_ov}):
            embedder = worker.IntelNPUEmbedder(
                model_path=str(self.model_file),
                text_only=False,
                cache_dir=str(cache_dir),
                dispatch_lib_dir=str(self.dispatch_dir),
            )
            self.assertTrue(cache_dir.is_dir())
            self.assertEqual(_FakeEmbeddingEngine.last_init_kwargs["vision_tokens_per_image"], 140)
            self.assertEqual(_FakeEmbeddingEngine.last_init_kwargs["max_input_length"], 1024)
            self.assertEqual(embedder.info["runtime"], worker.RUNTIME_TAG)
            self.assertEqual(embedder.info["dim"], 768)

            _FakeEmbeddingEngine.fail_on_input = "bad-text"
            requests = "\n".join(
                [
                    json.dumps({"id": 1, "op": "info"}),
                    json.dumps({"id": 2, "op": "text", "inputs": ["good", "bad-text"]}),
                    json.dumps({"id": 3, "op": "image", "inputs": [str(png), str(self.root / "missing.png")], "budget": 280}),
                    json.dumps({"id": 4, "op": "audio", "inputs": [str(wav)]}),
                    json.dumps({"id": 5, "op": "quit"}),
                ]
            ) + "\n"

            captured = io.StringIO()
            with mock.patch.object(sys, "stdout", captured):
                code = worker.serve(embedder, stdin=io.StringIO(requests))

        self.assertEqual(code, 0)
        lines = [json.loads(line) for line in captured.getvalue().splitlines() if line.strip()]
        self.assertEqual(len(lines), 6)
        self.assertTrue(lines[0]["ready"])
        self.assertEqual(lines[1]["info"]["runtime"], worker.RUNTIME_TAG)

        # Text batch isolated the failing item while normalizing the good one (3, 4 -> 0.6, 0.8).
        text_reply = lines[2]
        self.assertTrue(text_reply["ok"])
        self.assertIsNone(text_reply["errors"][0])
        self.assertIn("boom on bad item", text_reply["errors"][1])
        arr = np.frombuffer(base64.b64decode(text_reply["vectors"]), dtype="<f4").reshape(2, worker.DIM)
        self.assertAlmostEqual(float(arr[0, 0]), 0.6, places=5)
        self.assertAlmostEqual(float(arr[0, 1]), 0.8, places=5)
        self.assertEqual(float(np.linalg.norm(arr[1])), 0.0)

        # Image request clamped budget 280 -> 140 and isolated missing file.
        image_reply = lines[3]
        self.assertTrue(image_reply["ok"])
        self.assertIsNone(image_reply["errors"][0])
        self.assertIn("image not found", image_reply["errors"][1])

        # Audio request succeeded.
        audio_reply = lines[4]
        self.assertTrue(audio_reply["ok"])
        self.assertEqual(audio_reply["errors"], [None])

        # Quit closed engine cleanly.
        self.assertTrue(lines[5]["ok"])
        self.assertTrue(embedder.engine.closed)

    def test_text_only_rejects_media(self):
        fake_litert, fake_ov = _make_fake_modules(["CPU", "NPU"])
        with mock.patch.dict(sys.modules, {"litert_lm": fake_litert, "openvino": fake_ov}):
            embedder = worker.IntelNPUEmbedder(
                model_path=str(self.model_file),
                text_only=True,
                dispatch_lib_dir=str(self.dispatch_dir),
            )
            self.assertIsNone(_FakeEmbeddingEngine.last_init_kwargs["vision_backend"])
            self.assertIsNone(_FakeEmbeddingEngine.last_init_kwargs["audio_backend"])
            with self.assertRaises(RuntimeError):
                embedder.image(["a.png"])
            with self.assertRaises(RuntimeError):
                embedder.audio(["a.wav"])
            embedder.close()

    def test_create_embedding_engine_clamps_signature_limit(self):
        attempts: list[int] = []

        class _CappedLitert:
            @staticmethod
            def EmbeddingEngine(**kwargs):
                attempts.append(kwargs["max_input_length"])
                if kwargs["max_input_length"] > 512:
                    raise RuntimeError(
                        "Requested target capacity (1024) exceeds maximum available signature length (512)."
                    )
                return kwargs

        created = worker._create_embedding_engine(_CappedLitert, {"max_input_length": 1024})
        self.assertEqual(attempts, [1024, 512])
        self.assertEqual(created["max_input_length"], 512)


if __name__ == "__main__":
    unittest.main()
