"""Unit tests for the DigUp Intel NPU worker (OpenVINO static ONNX)."""

from __future__ import annotations

import base64
import io
import json
import math
import tempfile
import unittest
import wave
from pathlib import Path
from unittest import mock

import numpy as np
from PIL import Image

import digup_npu_worker as worker


class _FakeEncoding:
    def __init__(self, ids: list[int], attention_mask: list[int] | None = None) -> None:
        self.ids = list(ids)
        self.attention_mask = list(attention_mask) if attention_mask is not None else [1] * len(ids)

    def truncate(self, max_length: int, stride: int = 0, direction: str = "right") -> None:
        self.ids = self.ids[:max_length]
        self.attention_mask = self.attention_mask[:max_length]


class _FakePostProcessor:
    def num_special_tokens_to_add(self, is_pair: bool) -> int:
        return 2


class _FakeTokenizer:
    post_processor = _FakePostProcessor()
    padding = {"pad_id": 0}

    def encode(self, text: str, add_special_tokens: bool = True) -> _FakeEncoding:
        words = text.split()
        ids = [100 + i for i in range(len(words))]
        if add_special_tokens:
            ids = [2] + ids + [1]
        return _FakeEncoding(ids)

    def post_process(self, enc: _FakeEncoding, add_special_tokens: bool = True) -> _FakeEncoding:
        if add_special_tokens:
            ids = [2] + list(enc.ids) + [1]
        else:
            ids = list(enc.ids)
        return _FakeEncoding(ids)

    def token_to_id(self, token: str) -> int | None:
        return worker.DEFAULT_SPECIAL_IDS.get(token)


class _FakeEmbedder:
    def __init__(self) -> None:
        self.info = {
            "model": "google/embeddinggemma-2",
            "revision": worker.MODEL_REVISION,
            "runtime": worker.RUNTIME_TAG,
            "dtype": worker.DTYPE_TAG,
            "dim": worker.DIM,
            "text_only": False,
            "load_seconds": 0.12,
        }
        self.seen_budgets: list[int | None] = []

    def embed_texts(self, texts: list[str]) -> list[np.ndarray]:
        out = []
        for idx, _ in enumerate(texts):
            v = np.zeros(worker.DIM, dtype=np.float32)
            v[idx % worker.DIM] = 1.0
            out.append(v)
        return out

    def embed_images(self, paths: list[str], budget: int | None):
        self.seen_budgets.append(budget)
        vecs: list[np.ndarray | None] = []
        errs: list[str | None] = []
        for path in paths:
            if path.endswith("missing.png"):
                vecs.append(None)
                errs.append("image not found")
            else:
                v = np.zeros(worker.DIM, dtype=np.float32)
                v[0] = 1.0
                vecs.append(v)
                errs.append(None)
        return vecs, errs

    def embed_audio(self, paths: list[str]):
        vecs: list[np.ndarray | None] = []
        errs: list[str | None] = []
        for _ in paths:
            v = np.zeros(worker.DIM, dtype=np.float32)
            v[1] = 1.0
            vecs.append(v)
            errs.append(None)
        return vecs, errs


class IntelNPUWorkerTests(unittest.TestCase):
    def test_clamp_vision_budget(self) -> None:
        self.assertEqual(worker.clamp_vision_budget(None), 140)
        self.assertEqual(worker.clamp_vision_budget(70), 70)
        self.assertEqual(worker.clamp_vision_budget(50), 70)
        self.assertEqual(worker.clamp_vision_budget(140), 140)
        self.assertEqual(worker.clamp_vision_budget(280), 140)
        self.assertEqual(worker.clamp_vision_budget(1120), 140)

    def test_encode_fixed_text_preserves_bos_and_eos_when_truncating(self) -> None:
        tok = _FakeTokenizer()
        short_text = "hello world"
        self.assertTrue(worker.text_fits(tok, short_text, 32))
        ids, mask = worker.encode_fixed_text(tok, short_text, 32)
        self.assertEqual(ids.shape, (1, 32))
        self.assertEqual(mask.shape, (1, 32))
        self.assertEqual(ids[0, 0], 2)
        self.assertEqual(ids[0, 3], 1)
        self.assertTrue(np.all(ids[0, 4:] == 0))
        self.assertTrue(np.all(mask[0, :4] == 1))
        self.assertTrue(np.all(mask[0, 4:] == 0))

        long_text = " ".join(f"w{i}" for i in range(50))
        self.assertFalse(worker.text_fits(tok, long_text, 32))
        ids_t, mask_t = worker.encode_fixed_text(tok, long_text, 32)
        self.assertEqual(ids_t[0, 0], 2)
        self.assertEqual(ids_t[0, 31], 1)
        self.assertTrue(np.all(mask_t[0] == 1))

    def test_build_media_prompt_pads_with_zero_not_media_token(self) -> None:
        specials = (2, 255999, 258880, 258882, 1)
        ids, mask = worker.build_media_prompt(specials, media_tokens=10, length=80)
        self.assertEqual(ids.shape, (1, 80))
        self.assertEqual(ids[0, 0], 2)
        self.assertEqual(ids[0, 1], 255999)
        self.assertTrue(np.all(ids[0, 2:12] == 258880))
        self.assertEqual(ids[0, 12], 258882)
        self.assertEqual(ids[0, 13], 1)
        self.assertTrue(np.all(ids[0, 14:] == 0))
        self.assertTrue(np.all(mask[0, :14] == 1))
        self.assertTrue(np.all(mask[0, 14:] == 0))

    def test_vision_target_size_and_preprocess_image(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bmp = Path(tmp) / "picture.bmp"
            Image.new("RGB", (960, 720), color=(64, 128, 192)).save(bmp, format="BMP")

            for budget in (70, 140):
                pv, pos, valid_tokens = worker.preprocess_image(str(bmp), budget)
                expected_patches = budget * 9
                self.assertEqual(pv.shape, (1, expected_patches, 768))
                self.assertEqual(pos.shape, (1, expected_patches, 2))
                self.assertEqual(pv.dtype, np.float32)
                self.assertEqual(pos.dtype, np.int64)
                self.assertGreater(valid_tokens, 0)
                self.assertLessEqual(valid_tokens, budget)
                real_mask = (pos[0] >= 0).all(axis=-1)
                real_pos = pos[0][real_mask]
                w_p, h_p = int(real_pos[:, 0].max() + 1), int(real_pos[:, 1].max() + 1)
                self.assertEqual((h_p // 3) * (w_p // 3), valid_tokens)

            # Extreme aspect ratio must stay within multiples of 48 and valid token limits.
            th, tw = worker.vision_target_size(10, 5000, 140)
            self.assertEqual(th % 48, 0)
            self.assertEqual(tw % 48, 0)
            self.assertLessEqual((th // 48) * (tw // 48), 140)

    def test_read_wav_and_compute_log_mel(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wav_path = Path(tmp) / "tone.wav"
            sr = 16000
            seconds = 12
            t = np.arange(sr * seconds, dtype=np.float64) / sr
            wave_f32 = (0.5 * np.sin(2.0 * math.pi * 440.0 * t)).astype(np.float32)
            pcm = (wave_f32 * 32767.0).astype("<i2")
            with wave.open(str(wav_path), "wb") as writer:
                writer.setnchannels(1)
                writer.setsampwidth(2)
                writer.setframerate(sr)
                writer.writeframes(pcm.tobytes())

            samples = worker.read_wav_mono_16k(str(wav_path))
            self.assertEqual(samples.size, sr * seconds)
            self.assertEqual(samples.dtype, np.float32)

            feats, mask, tokens = worker.compute_log_mel(samples[: worker.AUDIO_WINDOW_SAMPLES])
            self.assertEqual(feats.shape, (1, 999, 128))
            self.assertEqual(mask.shape, (1, 999))
            self.assertEqual(mask.dtype, np.dtype(bool))
            self.assertEqual(int(mask.sum()), 999)
            self.assertEqual(tokens, 250)
            self.assertTrue(np.all(np.isfinite(feats)))

            # Short clip (0.5 s) produces padded frames with False mask and fewer tokens.
            short_feats, short_mask, short_tokens = worker.compute_log_mel(samples[:8011])
            self.assertEqual(int(short_mask.sum()), 50)
            self.assertEqual(short_tokens, 13)
            self.assertTrue(np.all(short_feats[0, 50:] == 0.0))

    def test_resolve_model_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            nested = root / "intel-npu"
            nested.mkdir()
            (nested / "tokenizer.json").write_text("{}")
            (nested / "model_text_q32.onnx").write_bytes(b"onnx")
            self.assertEqual(worker.resolve_model_dir(str(root)), nested)
            self.assertEqual(worker.resolve_model_dir(str(nested)), nested)

    def test_serve_json_lines_protocol(self) -> None:
        embedder = _FakeEmbedder()
        requests = [
            {"id": 1, "op": "info"},
            {"id": 2, "op": "text", "inputs": ["hello", "world"]},
            {"id": 3, "op": "image", "inputs": ["ok.png", "missing.png"], "budget": 280},
            {"id": 4, "op": "audio", "inputs": ["clip.wav"]},
            {"id": 5, "op": "quit"},
        ]
        stdin = io.StringIO("\n".join(json.dumps(r) for r in requests) + "\n")
        stdout = io.StringIO()
        with mock.patch.object(worker.sys, "stdin", stdin), mock.patch.object(worker.sys, "stdout", stdout):
            code = worker.serve(embedder)
        self.assertEqual(code, 0)
        lines = [json.loads(line) for line in stdout.getvalue().splitlines() if line.strip()]
        self.assertEqual(len(lines), 6)
        self.assertTrue(lines[0]["ready"])
        self.assertEqual(lines[0]["info"]["runtime"], worker.RUNTIME_TAG)
        self.assertEqual(lines[1]["id"], 1)
        self.assertEqual(lines[2]["count"], 2)
        decoded = np.frombuffer(base64.b64decode(lines[2]["vectors"]), dtype="<f4").reshape(2, worker.DIM)
        self.assertAlmostEqual(float(decoded[0, 0]), 1.0)
        self.assertAlmostEqual(float(decoded[1, 1]), 1.0)
        self.assertEqual(lines[3]["errors"], [None, "image not found"])
        self.assertEqual(embedder.seen_budgets, [280])
        self.assertEqual(lines[4]["count"], 1)
        self.assertTrue(lines[5]["ok"])

    def test_probe_npu_reports_device_and_arch(self) -> None:
        fake_ov = mock.MagicMock()
        fake_ov.__version__ = "2026.5.0"
        fake_core = mock.MagicMock()
        fake_core.available_devices = ["CPU", "GPU", "NPU"]
        fake_core.get_property.side_effect = lambda dev, prop: (
            "Intel(R) AI Boost" if prop == "FULL_DEVICE_NAME" else "4000"
        )
        fake_ov.Core.return_value = fake_core
        fake_tok = mock.MagicMock()

        with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok}):
            res = worker.probe_npu()
        self.assertTrue(res["available"])
        self.assertEqual(res["npu_name"], "Intel(R) AI Boost")
        self.assertEqual(res["npu_arch"], "4000")
        self.assertEqual(res["openvino_version"], "2026.5.0")

        fake_core.available_devices = ["CPU", "GPU"]
        with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok}):
            res_missing = worker.probe_npu()
        self.assertFalse(res_missing["available"])
        self.assertIn("no Intel NPU", res_missing["error"])

    def test_openvino_embedder_lazy_stages_and_cache(self) -> None:
        class _FakeTensor:
            def __init__(self, data: np.ndarray) -> None:
                self.data = data

        class _FakeReq:
            def __init__(self, name: str) -> None:
                self.name = name
                self.last_inputs = None

            def infer(self, inputs):
                self.last_inputs = inputs

            def get_tensor(self, port):
                if port == "sentence_embedding":
                    v = np.zeros((1, worker.DIM), dtype=np.float32)
                    v[0, 3] = 2.0
                    return _FakeTensor(v)
                if port == "audio_features":
                    return _FakeTensor(np.ones((250, 512), dtype=np.float32))
                return _FakeTensor(np.ones((140, 512), dtype=np.float32))

        class _FakeCompiled:
            def __init__(self, path: str) -> None:
                self.path = path

            def create_infer_request(self):
                return _FakeReq(Path(self.path).name)

            def output(self, key):
                return key

        compiled_calls: list[tuple[str, str, dict]] = []

        class _FakeCore:
            available_devices = ["CPU", "NPU"]

            def compile_model(self, path, device, config):
                compiled_calls.append((Path(path).name, device, dict(config)))
                return _FakeCompiled(path)

        fake_ov = mock.MagicMock()
        fake_ov.Core.return_value = _FakeCore()
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            model_dir.mkdir()
            for name in worker.REQUIRED_TEXT_FILES + worker.REQUIRED_MULTIMODAL_FILES:
                (model_dir / name).write_bytes(b"x")
            cache_dir = root / "cache"
            img_path = root / "pic.png"
            Image.new("RGB", (300, 200), color=(10, 20, 30)).save(img_path, format="PNG")

            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False, cache_dir=str(cache_dir))
                # Only text_q32 compiled at startup.
                self.assertEqual([c[0] for c in compiled_calls], ["model_text_q32.onnx"])
                self.assertEqual(compiled_calls[0][1], "NPU")
                self.assertIn("CACHE_DIR", compiled_calls[0][2])

                # Short text reuses q32; long text lazily compiles d256.
                v_short = emb.embed_texts(["short query"])[0]
                self.assertAlmostEqual(float(np.linalg.norm(v_short)), 1.0, places=5)
                self.assertEqual(len(compiled_calls), 1)

                _ = emb.embed_texts([" ".join(f"tok{i}" for i in range(40))])
                self.assertEqual(compiled_calls[-1][0], "model_text_d256.onnx")

                # Image budget 280 clamps to 140 and lazily compiles vision_140 + image_text_140.
                vecs, errs = emb.embed_images([str(img_path)], budget=280)
                self.assertEqual(errs, [None])
                self.assertAlmostEqual(float(np.linalg.norm(vecs[0])), 1.0, places=5)
                self.assertIn("vision_encoder_static_140.onnx", [c[0] for c in compiled_calls])
                self.assertIn("model_image_140.onnx", [c[0] for c in compiled_calls])

    def test_sanitize_text_handles_lone_surrogates_and_non_str(self) -> None:
        self.assertEqual(worker.sanitize_text(None), "")
        self.assertEqual(worker.sanitize_text(42), "42")
        self.assertEqual(worker.sanitize_text("hello 🚀 world"), "hello 🚀 world")
        self.assertEqual(worker.sanitize_text("bad \ud83d surrogate \udfff end"), "bad \ufffd surrogate \ufffd end")

        class _StrictUTF8Tokenizer(_FakeTokenizer):
            def encode(self, text: str, add_special_tokens: bool = True) -> _FakeEncoding:
                if not isinstance(text, str):
                    raise TypeError("TextInputSequence must be str")
                try:
                    text.encode("utf-8")
                except UnicodeEncodeError as exc:
                    raise TypeError("TextInputSequence must be str") from exc
                return super().encode(text, add_special_tokens=add_special_tokens)

        tok = _StrictUTF8Tokenizer()
        broken = "title: pdf | text: hello \ud800 world \udc00"
        self.assertTrue(worker.text_fits(tok, broken, 32))
        ids, mask = worker.encode_fixed_text(tok, broken, 32)
        self.assertEqual(ids.shape, (1, 32))
        self.assertEqual(mask.shape, (1, 32))
        self.assertEqual(ids[0, 0], 2)

    def test_serve_logs_errors_to_stderr(self) -> None:
        class _FailingEmbedder(_FakeEmbedder):
            def embed_texts(self, texts: list[str]) -> list[np.ndarray]:
                raise RuntimeError("boom")

        stdin = io.StringIO(json.dumps({"id": 7, "op": "text", "inputs": ["hi"]}) + "\n")
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(worker.sys, "stdin", stdin),
            mock.patch.object(worker.sys, "stdout", stdout),
            mock.patch.object(worker.sys, "stderr", stderr),
        ):
            code = worker.serve(_FailingEmbedder())
        self.assertEqual(code, 0)
        lines = [json.loads(line) for line in stdout.getvalue().splitlines() if line.strip()]
        self.assertFalse(lines[1]["ok"])
        self.assertIn("RuntimeError: boom", lines[1]["error"])
        self.assertIn("RuntimeError: boom", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
