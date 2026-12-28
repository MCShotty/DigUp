"""Unit tests for the DigUp Intel NPU worker (OpenVINO) and MLX reference worker."""

from __future__ import annotations

import base64
import errno
import hashlib
import io
import json
import math
import signal
import struct
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from typing import Any
from unittest import mock

import numpy as np
from PIL import Image

import digup_npu_worker as worker

_WORKER_PARENT = str(Path(__file__).resolve().parent.parent)
if _WORKER_PARENT not in sys.path:
    sys.path.insert(0, _WORKER_PARENT)
import digup_worker as mlx_worker  # noqa: E402


class _FakeEncoding:
    def __init__(self, ids: list[int], attention_mask: list[int] | None = None) -> None:
        self.ids = list(ids)
        self.attention_mask = list(attention_mask) if attention_mask is not None else [1] * len(ids)

    def truncate(self, max_length: int, stride: int = 0, direction: str = "right") -> None:
        del stride, direction
        self.ids = self.ids[:max_length]
        self.attention_mask = self.attention_mask[:max_length]


class _FakePostProcessor:
    def num_special_tokens_to_add(self, is_pair: bool) -> int:
        del is_pair
        return 2


class _FakeTokenizer:
    def __init__(self) -> None:
        self.post_processor: Any = _FakePostProcessor()
        self.padding: dict | None = {"pad_id": 0}
        self.truncation: dict | None = {"max_length": 16}
        self.encode_special_tokens: bool = False
        self.no_padding_called = False
        self.no_truncation_called = False

    def no_padding(self) -> None:
        self.no_padding_called = True
        self.padding = None

    def no_truncation(self) -> None:
        self.no_truncation_called = True
        self.truncation = None

    def encode(self, text: str, add_special_tokens: bool = True) -> _FakeEncoding:
        words = text.split()
        ids: list[int] = []
        for idx, word in enumerate(words):
            if not self.encode_special_tokens and word in worker.DEFAULT_SPECIAL_IDS:
                ids.append(worker.DEFAULT_SPECIAL_IDS[word])
            else:
                ids.append(100 + idx)
        if add_special_tokens:
            ids = [2] + ids + [1]
        return _FakeEncoding(ids)

    def post_process(self, enc: _FakeEncoding, add_special_tokens: bool = True) -> _FakeEncoding:
        if add_special_tokens and self.post_processor is not None:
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
        self.closed = False

    def embed_texts(self, texts: list[str]) -> tuple[list[np.ndarray | None], list[str | None]]:
        out: list[np.ndarray | None] = []
        errs: list[str | None] = []
        for idx, _ in enumerate(texts):
            v = np.zeros(worker.DIM, dtype=np.float32)
            v[idx % worker.DIM] = 1.0
            out.append(v)
            errs.append(None)
        return out, errs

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

    def close(self) -> None:
        self.closed = True


def _write_custom_wav(
    path: Path,
    audio_format: int,
    channels: int,
    rate: int,
    bits_per_sample: int,
    data: bytes,
    *,
    extensible_subformat: bytes | None = None,
    extra_chunks: list[tuple[bytes, bytes]] | None = None,
    declared_data_size: int | None = None,
) -> None:
    """Build a raw RIFF/WAVE file supporting PCM, IEEE float, extensible, extra chunks, and truncation."""
    block_align = channels * (bits_per_sample // 8)
    byte_rate = rate * block_align
    if extensible_subformat is not None:
        fmt_body = (
            struct.pack(
                "<HHIIHHHHI",
                0xFFFE,
                channels,
                rate,
                byte_rate,
                block_align,
                bits_per_sample,
                22,
                bits_per_sample,
                0,
            )
            + extensible_subformat
        )
    else:
        fmt_body = struct.pack("<HHIIHH", audio_format, channels, rate, byte_rate, block_align, bits_per_sample)

    parts: list[bytes] = []
    if extra_chunks:
        for cid, cbody in extra_chunks:
            pad = b"\x00" if (len(cbody) & 1) else b""
            parts.append(struct.pack("<4sI", cid, len(cbody)) + cbody + pad)
    pad_fmt = b"\x00" if (len(fmt_body) & 1) else b""
    parts.append(struct.pack("<4sI", b"fmt ", len(fmt_body)) + fmt_body + pad_fmt)
    dsize = len(data) if declared_data_size is None else declared_data_size
    parts.append(struct.pack("<4sI", b"data", dsize) + data)
    body = b"".join(parts)
    header = struct.pack("<4sI4s", b"RIFF", 4 + len(body), b"WAVE")
    path.write_bytes(header + body)


def _populate_model_dir(model_dir: Path, include_multimodal: bool = True) -> None:
    model_dir.mkdir(parents=True, exist_ok=True)
    files = worker.REQUIRED_TEXT_FILES + (worker.REQUIRED_MULTIMODAL_FILES if include_multimodal else ())
    for name in files:
        (model_dir / name).write_bytes(b"x")


class IntelNPUWorkerTests(unittest.TestCase):
    def test_model_revision_combines_all_three_repos(self) -> None:
        expected = hashlib.sha256(
            f"{worker.TEXT_REVISION}:{worker.VISION_REVISION}:{worker.AUDIO_REVISION}".encode("ascii")
        ).hexdigest()
        self.assertEqual(worker.MODEL_REVISION, expected)
        self.assertEqual(worker.MODEL_REVISION, "346875cca1891b4e27514ffbbb6d987d3225c12c65ba8cde9544d95e045387a1")

    def test_l2_normalize_float64_overflow_underflow_and_rejections(self) -> None:
        # Normal vector.
        v = worker._l2_normalize(np.array([3.0, 4.0], dtype=np.float32))
        self.assertEqual(v.dtype, np.float32)
        np.testing.assert_allclose(v, np.array([0.6, 0.8], dtype=np.float32), atol=1e-6)

        # Float32 norm overflow (1e25^2 overflows float32 to inf) must succeed accurately via float64.
        huge = np.full(worker.DIM, 1e25, dtype=np.float32)
        normed_huge = worker._l2_normalize(huge)
        self.assertTrue(np.all(np.isfinite(normed_huge)))
        self.assertAlmostEqual(float(np.linalg.norm(normed_huge.astype(np.float64))), 1.0, places=5)

        # Float32 norm underflow (1e-25^2 underflows float32 to 0) must succeed accurately via float64.
        tiny = np.full(worker.DIM, 1e-25, dtype=np.float32)
        normed_tiny = worker._l2_normalize(tiny)
        self.assertTrue(np.all(np.isfinite(normed_tiny)))
        self.assertAlmostEqual(float(np.linalg.norm(normed_tiny.astype(np.float64))), 1.0, places=5)

        # Reject zero, near-zero degenerate, empty, NaN, +Inf, -Inf.
        for bad in (
            np.zeros(worker.DIM, dtype=np.float32),
            np.full(worker.DIM, 1e-35, dtype=np.float32),
            np.array([], dtype=np.float32),
            np.array([1.0, float("nan"), 0.0], dtype=np.float32),
            np.array([1.0, float("inf"), 0.0], dtype=np.float32),
            np.array([1.0, float("-inf"), 0.0], dtype=np.float32),
        ):
            with self.assertRaises(ValueError):
                worker._l2_normalize(bad)

    def test_pack_vectors_validates_shape_and_finiteness(self) -> None:
        self.assertEqual(worker.pack_vectors([], worker.DIM), "")

        v = np.zeros(worker.DIM, dtype=np.float32)
        v[5] = 1.0
        packed = worker.pack_vectors([v, None], worker.DIM)
        decoded = np.frombuffer(base64.b64decode(packed), dtype="<f4").reshape(2, worker.DIM)
        self.assertAlmostEqual(float(decoded[0, 5]), 1.0)
        self.assertTrue(np.all(decoded[1] == 0.0))

        # Shape (1,) must NOT silently broadcast across 768 dims.
        with self.assertRaises(ValueError):
            worker.pack_vectors([np.array([1.0], dtype=np.float32)], worker.DIM)
        with self.assertRaises(ValueError):
            worker.pack_vectors([np.ones((worker.DIM, 1), dtype=np.float32)], worker.DIM)
        with self.assertRaises(ValueError):
            worker.pack_vectors([np.ones(worker.DIM - 1, dtype=np.float32)], worker.DIM)

        # Non-finite values must be rejected.
        bad_nan = np.zeros(worker.DIM, dtype=np.float32)
        bad_nan[0] = float("nan")
        with self.assertRaises(ValueError):
            worker.pack_vectors([bad_nan], worker.DIM)

        bad_inf = np.zeros(worker.DIM, dtype=np.float32)
        bad_inf[0] = float("inf")
        with self.assertRaises(ValueError):
            worker.pack_vectors([bad_inf], worker.DIM)

        with self.assertRaises(ValueError):
            worker.pack_vectors([v], dim=0)

    def test_clamp_vision_budget_and_guards(self) -> None:
        self.assertEqual(worker.clamp_vision_budget(None), 140)
        self.assertEqual(worker.clamp_vision_budget(70), 70)
        self.assertEqual(worker.clamp_vision_budget(50), 70)
        self.assertEqual(worker.clamp_vision_budget(140), 140)
        self.assertEqual(worker.clamp_vision_budget(280), 140)
        self.assertEqual(worker.clamp_vision_budget(1120), 140)

        for invalid in (0, -70, "140", True, False, 140.5):
            with self.assertRaises(ValueError):
                worker.clamp_vision_budget(invalid)  # type: ignore[arg-type]

        with self.assertRaises(ValueError):
            worker.vision_target_size(100, 100, 0)
        with self.assertRaises(ValueError):
            worker.vision_target_size(100, 100, -10)
        with self.assertRaises(ValueError):
            worker.build_media_prompt((2, 255999, 258880, 258882, 1), media_tokens=0, length=80)
        with self.assertRaises(ValueError):
            worker.build_media_prompt((2, 255999, 258880, 258882, 1), media_tokens=-1, length=80)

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

    def test_tokenizer_special_token_collisions_and_config_cleanup(self) -> None:
        tok = _FakeTokenizer()
        pad_id, added, specials = worker.configure_tokenizer(tok)
        self.assertEqual(pad_id, 0)
        self.assertEqual(added, 2)
        self.assertTrue(tok.no_padding_called)
        self.assertTrue(tok.no_truncation_called)
        self.assertTrue(tok.encode_special_tokens)
        self.assertEqual(specials["<|image|>"], 258880)

        # User text containing literal special tokens must not inject control IDs into content.
        text_with_specials = "source code <bos> <|image|> <|audio|> <eos> <pad> end"
        ids, mask = worker.encode_fixed_text(tok, text_with_specials, 32)
        content_ids = ids[0, 1 : int(mask.sum()) - 1].tolist()
        for forbidden in worker.DEFAULT_SPECIAL_IDS.values():
            self.assertNotIn(forbidden, content_ids)

        # Even if a tokenizer ignores `encode_special_tokens`, fallback neutralizes literal control tokens.
        class _StubbornSpecialTokenizer(_FakeTokenizer):
            def encode(self, text: str, add_special_tokens: bool = True) -> _FakeEncoding:
                words = text.split()
                raw_ids = [
                    worker.DEFAULT_SPECIAL_IDS[w] if w in worker.DEFAULT_SPECIAL_IDS else 200 + i
                    for i, w in enumerate(words)
                ]
                return _FakeEncoding(raw_ids)

        stubborn = _StubbornSpecialTokenizer()
        ids2, mask2 = worker.encode_fixed_text(stubborn, "a <|image|> <bos> b", 32)
        inner = ids2[0, 1 : int(mask2.sum()) - 1].tolist()
        self.assertNotIn(worker.DEFAULT_SPECIAL_IDS["<|image|>"], inner)
        self.assertNotIn(worker.DEFAULT_SPECIAL_IDS["<bos>"], inner)
        self.assertEqual(ids2[0, 0], 2)
        self.assertEqual(ids2[0, int(mask2.sum()) - 1], 1)

        # Empty text with post_processor=None must still yield a non-zero attention mask (no NaN softmax).
        no_post = _FakeTokenizer()
        no_post.post_processor = None
        ids_empty, mask_empty = worker.encode_fixed_text(no_post, "", 32)
        self.assertGreaterEqual(int(mask_empty.sum()), 1)
        self.assertEqual(int(mask_empty[0, 0]), 1)
        self.assertEqual(int(ids_empty[0, 0]), 2)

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

    def test_preprocess_image_rgba_la_palette_16bit_exif_and_draft(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            # 1. Fully transparent black RGBA must composite to WHITE (1.0), not black (0.0).
            rgba_path = root / "transparent.png"
            Image.new("RGBA", (96, 96), color=(0, 0, 0, 0)).save(rgba_path, format="PNG")
            pv, pos, _ = worker.preprocess_image(str(rgba_path), 70)
            real = pv[0][(pos[0] >= 0).all(axis=-1)]
            np.testing.assert_allclose(real, 1.0, atol=1e-5)

            # 2. LA transparent image must composite to WHITE.
            la_path = root / "la.png"
            Image.new("LA", (96, 96), color=(0, 0)).save(la_path, format="PNG")
            pv_la, pos_la, _ = worker.preprocess_image(str(la_path), 70)
            real_la = pv_la[0][(pos_la[0] >= 0).all(axis=-1)]
            np.testing.assert_allclose(real_la, 1.0, atol=1e-5)

            # 3. Palette PNG with transparency index 0 must composite transparent pixels to WHITE.
            pal_path = root / "palette.png"
            pal = Image.new("P", (96, 96), color=0)
            pal.putpalette([0, 0, 0, 200, 0, 0] + [0] * (768 - 6))
            pal.save(pal_path, format="PNG", transparency=0)
            pv_pal, pos_pal, _ = worker.preprocess_image(str(pal_path), 70)
            real_pal = pv_pal[0][(pos_pal[0] >= 0).all(axis=-1)]
            np.testing.assert_allclose(real_pal, 1.0, atol=1e-5)

            # 4. 16-bit grayscale image mid-gray (32768) must normalize to ~0.5 instead of clamping to 1.0.
            u16_path = root / "gray16.png"
            u16 = Image.fromarray(np.full((96, 96), 32768, dtype=np.uint16))
            u16.save(u16_path, format="PNG")
            pv_16, pos_16, _ = worker.preprocess_image(str(u16_path), 70)
            real_16 = pv_16[0][(pos_16[0] >= 0).all(axis=-1)]
            self.assertAlmostEqual(float(real_16.mean()), 0.5, delta=0.02)

            # 5. JPEG draft() is invoked and failing ImageOps.exif_transpose (orient=6) falls back gracefully.
            from PIL import JpegImagePlugin

            jpg_path = root / "photo.jpg"
            jpg_exif = Image.Exif()
            jpg_exif[274] = 6
            Image.new("RGB", (1600, 1200), color=(30, 120, 210)).save(jpg_path, format="JPEG", exif=jpg_exif)
            draft_calls: list[tuple] = []
            orig_draft = JpegImagePlugin.JpegImageFile.draft

            def _spy_draft(self_img, mode, size):
                draft_calls.append((mode, size))
                return orig_draft(self_img, mode, size)

            with (
                mock.patch.object(JpegImagePlugin.JpegImageFile, "draft", _spy_draft),
                mock.patch("PIL.ImageOps.exif_transpose", side_effect=RuntimeError("bad exif")) as mock_transpose,
            ):
                pv_jpg, pos_jpg, toks = worker.preprocess_image(str(jpg_path), 70)
            self.assertGreater(toks, 0)
            self.assertEqual(len(draft_calls), 1)
            self.assertEqual(mock_transpose.call_count, 1)
            self.assertEqual(pv_jpg.shape, (1, 70 * 9, 768))
            self.assertTrue(np.all(np.isfinite(pv_jpg)))

            # 6. Missing file raises FileNotFoundError.
            with self.assertRaises(FileNotFoundError):
                worker.preprocess_image(str(root / "does_not_exist.png"), 70)

    def test_read_wav_and_compute_log_mel_sliding_window_parity(self) -> None:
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

            # Verify tight numerical parity between float32 sliding_window_view/rfft and float64 reference.
            arr = samples[: worker.AUDIO_WINDOW_SAMPLES]
            window, filters = worker._audio_tables()
            half = worker.AUDIO_FRAME_LEN // 2
            padded = np.pad(arr, (half, worker.AUDIO_FRAME_LEN), mode="constant", constant_values=0.0)
            indices = np.arange(999, dtype=np.int64)[:, None] * worker.AUDIO_HOP_LEN + np.arange(
                worker.AUDIO_FRAME_LEN, dtype=np.int64
            )[None, :]
            ref_frames = padded[indices] * window[None, :]
            ref_spec = np.fft.rfft(ref_frames.astype(np.float64), n=worker.AUDIO_FFT_LEN, axis=-1)
            ref_log_mel = np.log(np.abs(ref_spec) @ filters.astype(np.float64) + worker.AUDIO_MEL_FLOOR).astype(
                np.float32
            )
            np.testing.assert_allclose(feats[0], ref_log_mel, atol=1e-5)

            # Short clip (0.5 s) produces padded frames with False mask and fewer tokens.
            short_feats, short_mask, short_tokens = worker.compute_log_mel(samples[:8011])
            self.assertEqual(int(short_mask.sum()), 50)
            self.assertEqual(short_tokens, 13)
            self.assertTrue(np.all(short_feats[0, 50:] == 0.0))

            # Edge errors: empty, too short, non-finite.
            with self.assertRaises(ValueError):
                worker.compute_log_mel(np.array([], dtype=np.float32))
            with self.assertRaises(ValueError):
                worker.compute_log_mel(np.zeros(160, dtype=np.float32))
            with self.assertRaises(ValueError):
                worker.compute_log_mel(np.full(1000, float("nan"), dtype=np.float32))

    def test_read_wav_formats_truncation_limits_and_antialias_resampling(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            # 1. 32-bit IEEE float WAV (format tag 3) with odd-length JUNK chunk.
            f32_path = root / "float32.wav"
            src = np.linspace(-0.5, 0.5, 1600, dtype="<f4")
            _write_custom_wav(
                f32_path,
                audio_format=3,
                channels=1,
                rate=16000,
                bits_per_sample=32,
                data=src.tobytes(),
                extra_chunks=[(b"JUNK", b"abc")],
            )
            got_f32 = worker.read_wav_mono_16k(str(f32_path))
            np.testing.assert_allclose(got_f32, src, atol=1e-6)

            # 2. WAVE_FORMAT_EXTENSIBLE (0xFFFE) with IEEE float subtype & stereo mixdown.
            ext_f32_path = root / "ext_float.wav"
            stereo = np.stack([np.full(800, 0.4, dtype="<f4"), np.full(800, 0.2, dtype="<f4")], axis=1)
            _write_custom_wav(
                ext_f32_path,
                audio_format=0xFFFE,
                channels=2,
                rate=16000,
                bits_per_sample=32,
                data=stereo.tobytes(),
                extensible_subformat=worker._KSDATAFORMAT_SUBTYPE_IEEE_FLOAT,
            )
            got_ext_f32 = worker.read_wav_mono_16k(str(ext_f32_path))
            self.assertEqual(got_ext_f32.size, 800)
            np.testing.assert_allclose(got_ext_f32, 0.3, atol=1e-6)

            # 3. WAVE_FORMAT_EXTENSIBLE (0xFFFE) with 24-bit PCM subtype.
            ext_24_path = root / "ext_pcm24.wav"
            # Value +4194304 == +0.5 in signed 24-bit (0x400000 -> LE bytes 00 00 40)
            pcm24_data = b"\x00\x00\x40" * 320
            _write_custom_wav(
                ext_24_path,
                audio_format=0xFFFE,
                channels=1,
                rate=16000,
                bits_per_sample=24,
                data=pcm24_data,
                extensible_subformat=worker._KSDATAFORMAT_SUBTYPE_PCM,
            )
            got_24 = worker.read_wav_mono_16k(str(ext_24_path))
            self.assertEqual(got_24.size, 320)
            np.testing.assert_allclose(got_24, 0.5, atol=1e-6)

            # 4. Truncated mid-frame stereo 16-bit WAV (11 bytes -> 2 complete 4-byte frames).
            trunc_path = root / "truncated.wav"
            raw_stereo = struct.pack("<hhhh", 16384, 16384, -16384, -16384) + b"\x01\x02\x03"
            _write_custom_wav(
                trunc_path,
                audio_format=1,
                channels=2,
                rate=16000,
                bits_per_sample=16,
                data=raw_stereo,
                declared_data_size=100,
            )
            got_trunc = worker.read_wav_mono_16k(str(trunc_path))
            self.assertEqual(got_trunc.size, 2)
            np.testing.assert_allclose(got_trunc, np.array([0.5, -0.5], dtype=np.float32), atol=1e-4)

            # 5. Truncated < 1 frame raises ValueError.
            tiny_path = root / "too_short.wav"
            _write_custom_wav(tiny_path, 1, 2, 16000, 16, b"\x00\x01\x02")
            with self.assertRaises(ValueError):
                worker.read_wav_mono_16k(str(tiny_path))

            # 6. Invalid max_seconds / corrupt high sample rate / non-finite float WAV rejected.
            with self.assertRaises(ValueError):
                worker.read_wav_mono_16k(str(f32_path), max_seconds=0.0)
            bad_rate_path = root / "bad_rate.wav"
            _write_custom_wav(bad_rate_path, 1, 1, 9_999_999, 16, b"\x00\x00" * 16)
            with self.assertRaises(ValueError):
                worker.read_wav_mono_16k(str(bad_rate_path))
            nan_wav_path = root / "nan_float.wav"
            _write_custom_wav(nan_wav_path, 3, 1, 16000, 32, np.array([0.1, float("nan")], dtype="<f4").tobytes())
            with self.assertRaises(ValueError):
                worker.read_wav_mono_16k(str(nan_wav_path))

            # 7. Anti-aliased resampling: 48 kHz (440 Hz + 12 kHz) -> 16 kHz must suppress 12 kHz alias at 4 kHz.
            aa_path = root / "aa_48k.wav"
            sr48 = 48000
            t48 = np.arange(sr48, dtype=np.float64) / sr48
            sig48 = (0.5 * np.sin(2.0 * math.pi * 440.0 * t48) + 0.5 * np.sin(2.0 * math.pi * 12000.0 * t48)).astype(
                "<f4"
            )
            _write_custom_wav(aa_path, 3, 1, sr48, 32, sig48.tobytes())
            resampled = worker.read_wav_mono_16k(str(aa_path))
            self.assertEqual(resampled.size, 16000)
            spec = np.abs(np.fft.rfft(resampled))
            freqs = np.fft.rfftfreq(resampled.size, 1.0 / 16000.0)
            p440 = float(spec[np.argmin(np.abs(freqs - 440.0))])
            p4000 = float(spec[np.argmin(np.abs(freqs - 4000.0))])
            rejection_db = 20.0 * math.log10(max(p4000, 1e-12) / p440)
            self.assertLess(rejection_db, -60.0)

    def test_resolve_model_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            nested = root / "intel-npu"
            nested.mkdir()
            (nested / "tokenizer.json").write_text("{}")
            (nested / "model_text_q32.onnx").write_bytes(b"onnx")
            self.assertEqual(worker.resolve_model_dir(str(root)), nested)
            self.assertEqual(worker.resolve_model_dir(str(nested)), nested)

    def test_serve_json_lines_non_dict_and_broken_pipe(self) -> None:
        embedder = _FakeEmbedder()
        raw_lines = [
            "not valid json",
            "null",
            "[1, 2, 3]",
            "42",
            '"just a string"',
            json.dumps({"id": 1, "op": "info"}),
            json.dumps({"id": 2, "op": "text", "inputs": ["hello", "world"]}),
            json.dumps({"id": 3, "op": "image", "inputs": ["ok.png", "missing.png"], "budget": 280}),
            json.dumps({"id": 4, "op": "audio", "inputs": ["clip.wav"]}),
            json.dumps({"id": 5, "op": "quit"}),
        ]
        stdin = io.StringIO("\n".join(raw_lines) + "\n")
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(worker.sys, "stdin", stdin),
            mock.patch.object(worker.sys, "stdout", stdout),
            mock.patch.object(worker.sys, "stderr", stderr),
        ):
            code = worker.serve(embedder)
        self.assertEqual(code, 0)
        lines = [json.loads(line) for line in stdout.getvalue().splitlines() if line.strip()]
        # 1 ready + 5 bad/non-dict errors + 5 valid ops = 11 replies.
        self.assertEqual(len(lines), 11)
        self.assertTrue(lines[0]["ready"])
        self.assertFalse(lines[1]["ok"])
        self.assertIn("bad json", lines[1]["error"])
        for idx in (2, 3, 4, 5):
            self.assertFalse(lines[idx]["ok"])
            self.assertIn("JSON object", lines[idx]["error"])

        self.assertEqual(lines[6]["id"], 1)
        self.assertEqual(lines[7]["count"], 2)
        decoded = np.frombuffer(base64.b64decode(lines[7]["vectors"]), dtype="<f4").reshape(2, worker.DIM)
        self.assertAlmostEqual(float(decoded[0, 0]), 1.0)
        self.assertAlmostEqual(float(decoded[1, 1]), 1.0)
        self.assertEqual(lines[8]["errors"], [None, "image not found"])
        self.assertEqual(embedder.seen_budgets, [280])
        self.assertEqual(lines[9]["count"], 1)
        self.assertTrue(lines[10]["ok"])

        # BrokenPipeError on stdout must exit cleanly with code 0 without double-reply crash.
        class _BrokenStdout:
            def write(self, _s: str) -> int:
                raise BrokenPipeError("pipe closed")

            def flush(self) -> None:
                pass

        with (
            mock.patch.object(worker.sys, "stdin", io.StringIO(json.dumps({"id": 1, "op": "info"}) + "\n")),
            mock.patch.object(worker.sys, "stdout", _BrokenStdout()),
        ):
            self.assertEqual(worker.serve(embedder), 0)

        # allow_nan=False rejects NaN in reply().
        with mock.patch.object(worker.sys, "stdout", io.StringIO()):
            with self.assertRaises(ValueError):
                worker.reply({"ok": True, "score": float("nan")})

    def test_probe_npu_checks_packages_and_numbered_devices(self) -> None:
        fake_ov = mock.MagicMock()
        fake_ov.__version__ = "2026.5.0"
        fake_core = mock.MagicMock()
        fake_core.available_devices = ["CPU", "GPU", "NPU.0"]
        fake_core.get_property.side_effect = lambda dev, prop: (
            f"Intel(R) AI Boost ({dev})" if prop == "FULL_DEVICE_NAME" else "4000"
        )
        fake_ov.Core.return_value = fake_core
        fake_tok = mock.MagicMock()

        with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok}):
            res = worker.probe_npu()
        self.assertTrue(res["available"])
        self.assertEqual(res["npu_name"], "Intel(R) AI Boost (NPU.0)")
        self.assertEqual(res["npu_arch"], "4000")
        self.assertEqual(res["openvino_version"], "2026.5.0")

        # Missing NPU.
        fake_core.available_devices = ["CPU", "GPU"]
        with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok}):
            res_missing = worker.probe_npu()
        self.assertFalse(res_missing["available"])
        self.assertIn("no Intel NPU", res_missing["error"])

        # Missing PIL must report available=False cleanly.
        with mock.patch.dict(worker.sys.modules, {"PIL": None, "PIL.Image": None}):
            res_no_pil = worker.probe_npu()
        self.assertFalse(res_no_pil["available"])
        self.assertIn("Pillow", res_no_pil["error"])

        # Missing numpy must report available=False cleanly.
        with (
            mock.patch.object(worker, "_NP_MODULE", None),
            mock.patch.dict(worker.sys.modules, {"numpy": None}),
        ):
            res_no_np = worker.probe_npu()
        self.assertFalse(res_no_np["available"])
        self.assertIn("numpy", res_no_np["error"])

        # main(["--probe"]) returns 0 when available, 1 when not; main([]) returns 2.
        prev_handlers = {
            sig: signal.getsignal(sig)
            for sig in (getattr(signal, "SIGTERM", None), getattr(signal, "SIGINT", None))
            if sig is not None
        }
        try:
            buf = io.StringIO()
            with (
                mock.patch.object(worker, "probe_npu", return_value={"available": True}),
                mock.patch.object(worker.sys, "stdout", buf),
            ):
                self.assertEqual(worker.main(["--probe"]), 0)
            self.assertTrue(json.loads(buf.getvalue())["available"])

            buf2 = io.StringIO()
            with (
                mock.patch.object(worker, "probe_npu", return_value={"available": False, "error": "none"}),
                mock.patch.object(worker.sys, "stdout", buf2),
            ):
                self.assertEqual(worker.main(["--probe"]), 1)

            buf3 = io.StringIO()
            with mock.patch.object(worker.sys, "stdout", buf3):
                self.assertEqual(worker.main([]), 2)
        finally:
            for sig, handler in prev_handlers.items():
                signal.signal(sig, handler)

    def test_isolate_protocol_stdout_blocks_fd1_cpp_noise(self) -> None:
        # Subprocess test verifying real OS fd 1 redirection to stderr while protocol replies stay clean.
        script = (
            "import os, sys; "
            f"sys.path.insert(0, {str(Path(__file__).resolve().parent)!r}); "
            "import digup_npu_worker as w; "
            "w.configure_stdio(); "
            "w.isolate_protocol_stdout(); "
            "os.write(1, b'OPENVINO C++ STDOUT NOISE\\n'); "
            "print('PYTHON STDOUT NOISE', flush=True); "
            "w.reply({'ok': True, 'clean': 1}); "
            "w._close_protocol_stdout();"
        )
        proc = subprocess.run(
            [sys.executable, "-c", script],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(proc.stdout, '{"ok":true,"clean":1}\n')
        self.assertIn("OPENVINO C++ STDOUT NOISE", proc.stderr)
        self.assertIn("PYTHON STDOUT NOISE", proc.stderr)

    def test_openvino_embedder_lru_eviction_cache_retry_text_isolation_and_weighted_audio(self) -> None:
        class _FakeTensor:
            def __init__(self, data: np.ndarray) -> None:
                self.data = data

        embedder_ref: list[worker.OpenVINONPUEmbedder] = []
        audio_window_call = {"count": 0}
        text_call = {"fail_on_token": None}

        class _FakeReq:
            def __init__(self, name: str) -> None:
                self.name = name
                self.last_inputs = None

            def infer(self, inputs):
                self.last_inputs = inputs

            def get_tensor(self, port):
                if port == "sentence_embedding":
                    if self.name == "model_audio_250.onnx":
                        idx = audio_window_call["count"]
                        audio_window_call["count"] += 1
                        v = np.zeros((1, worker.DIM), dtype=np.float32)
                        # Window 0 points along axis 0; Window 1 (short tail) points along axis 1.
                        v[0, 0 if idx == 0 else 1] = 1.0
                        return _FakeTensor(v)
                    if text_call["fail_on_token"] is not None and self.last_inputs is not None:
                        ids_arr = self.last_inputs["input_ids"]
                        if int(ids_arr[0, 1]) == text_call["fail_on_token"]:
                            v = np.full((1, worker.DIM), float("nan"), dtype=np.float32)
                            return _FakeTensor(v)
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
        max_non_pinned_during_compile = {"value": 0}
        corrupt_stage_failed_once = {"done": False}
        force_npu_fail_stage = {"name": None}

        class _FakeCore:
            available_devices = ["CPU", "NPU"]

            def compile_model(self, path, device, config):
                fname = Path(path).name
                if embedder_ref:
                    non_pinned = [k for k in embedder_ref[0]._stages if k not in worker.PINNED_STAGES]
                    max_non_pinned_during_compile["value"] = max(
                        max_non_pinned_during_compile["value"], len(non_pinned)
                    )
                if fname == "model_text_d256.onnx" and not corrupt_stage_failed_once["done"]:
                    cache_dir = Path(config["CACHE_DIR"])
                    if any(p.suffix == ".blob" for p in cache_dir.iterdir()):
                        corrupt_stage_failed_once["done"] = True
                        raise RuntimeError("corrupt blob header")
                if force_npu_fail_stage["name"] == fname and device == "NPU":
                    raise RuntimeError("NPU out of memory")
                compiled_calls.append((fname, device, dict(config)))
                if "CACHE_DIR" in config:
                    (Path(config["CACHE_DIR"]) / "graph.blob").write_bytes(b"valid-blob")
                return _FakeCompiled(path)

        fake_ov = mock.MagicMock()
        fake_ov.Core.return_value = _FakeCore()
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=True)
            cache_dir = root / "cache"

            # Plant a corrupt .blob in text_d256 cache before startup to verify single purge+retry.
            d256_cache = cache_dir / f"{worker.MODEL_REVISION[:12]}-NPU-text_d256"
            d256_cache.mkdir(parents=True)
            (d256_cache / "broken.blob").write_bytes(b"corrupt")

            img_path = root / "pic.png"
            Image.new("RGB", (300, 200), color=(10, 20, 30)).save(img_path, format="PNG")

            # 10.1 s WAV: Window 0 = 250 tokens, Window 1 = 3 tokens (~0.1 s tail).
            wav_path = root / "clip_10_1s.wav"
            sr = 16000
            n_samples = worker.AUDIO_WINDOW_SAMPLES + 1600  # 10.1 s
            pcm = (0.3 * np.sin(2.0 * math.pi * 440.0 * np.arange(n_samples) / sr) * 32767.0).astype("<i2")
            with wave.open(str(wav_path), "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(sr)
                w.writeframes(pcm.tobytes())

            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False, cache_dir=str(cache_dir))
                embedder_ref.append(emb)

                # Only text_q32 compiled at startup.
                self.assertEqual([c[0] for c in compiled_calls], ["model_text_q32.onnx"])
                self.assertEqual(compiled_calls[0][1], "NPU")
                self.assertIn("CACHE_DIR", compiled_calls[0][2])
                self.assertTrue(compiled_calls[0][2]["CACHE_DIR"].endswith(f"{worker.MODEL_REVISION[:12]}-NPU-text_q32"))

                # Short text reuses pinned q32.
                vecs_s, errs_s = emb.embed_texts(["short query"])
                self.assertEqual(errs_s, [None])
                self.assertAlmostEqual(float(np.linalg.norm(vecs_s[0])), 1.0, places=5)
                self.assertEqual(len(compiled_calls), 1)

                # Long text hits corrupt blob on text_d256 -> purges broken.blob & retries once on NPU!
                long_txt = " ".join(f"tok{i}" for i in range(40))
                vecs_l, errs_l = emb.embed_texts([long_txt])
                self.assertEqual(errs_l, [None])
                self.assertTrue(corrupt_stage_failed_once["done"])
                self.assertFalse((d256_cache / "broken.blob").exists())
                self.assertTrue((d256_cache / "graph.blob").exists())
                self.assertEqual(compiled_calls[-1][0], "model_text_d256.onnx")

                # Per-item error isolation in embed_texts: NaN on item 1 must not sink item 0 or 2.
                class _TagTokenizer(_FakeTokenizer):
                    def encode(self, text: str, add_special_tokens: bool = True) -> _FakeEncoding:
                        if "BAD_ITEM" in text:
                            return _FakeEncoding([999])
                        return super().encode(text, add_special_tokens=add_special_tokens)

                emb.tokenizer = _TagTokenizer()
                text_call["fail_on_token"] = 999
                vecs_iso, errs_iso = emb.embed_texts(["good one", "BAD_ITEM", "good two"])
                text_call["fail_on_token"] = None
                self.assertIsNotNone(vecs_iso[0])
                self.assertIsNone(errs_iso[0])
                self.assertIsNone(vecs_iso[1])
                self.assertIn("non-finite", errs_iso[1] or "")
                self.assertIsNotNone(vecs_iso[2])
                self.assertIsNone(errs_iso[2])

                # Image budget 280 clamps to 140 -> evicts text_d256 before loading pair, keeps text_q32 pinned.
                vecs_i, errs_i = emb.embed_images([str(img_path)], budget=280)
                self.assertEqual(errs_i, [None])
                self.assertAlmostEqual(float(np.linalg.norm(vecs_i[0])), 1.0, places=5)
                self.assertIn("text_q32", emb._stages)
                self.assertNotIn("text_d256", emb._stages)
                self.assertEqual(set(emb._stages.keys()), {"text_q32", "vision_140", "image_text_140"})

                # Switching to budget 70 evicts vision_140 + image_text_140 BEFORE compiling vision_70!
                force_npu_fail_stage["name"] = "vision_encoder_static_70.onnx"
                vecs_70, errs_70 = emb.embed_images([str(img_path)], budget=70)
                force_npu_fail_stage["name"] = None
                self.assertEqual(errs_70, [None])
                self.assertEqual(set(emb._stages.keys()), {"text_q32", "vision_70", "image_text_70"})
                # Verify CPU fallback ran without CACHE_DIR and was surfaced in info["stage_devices"].
                self.assertEqual(emb.info["stage_devices"]["vision_70"], "CPU")
                cpu_calls = [c for c in compiled_calls if c[0] == "vision_encoder_static_70.onnx"]
                self.assertEqual(cpu_calls[-1][1], "CPU")
                self.assertNotIn("CACHE_DIR", cpu_calls[-1][2])

                # Audio evicts vision_70 + image_text_70 and computes duration-weighted average across windows!
                audio_window_call["count"] = 0
                vecs_a, errs_a = emb.embed_audio([str(wav_path), str(root / "missing.wav")])
                self.assertIsNone(errs_a[0])
                self.assertIsNotNone(errs_a[1])
                self.assertIsNone(vecs_a[1])
                self.assertEqual(set(emb._stages.keys()), {"text_q32", "audio_10s", "audio_text_250"})
                # 10 s window (250 tokens, axis 0) vs 0.1 s tail (3 tokens, axis 1): axis 0 must dominate (>0.999).
                self.assertGreater(float(vecs_a[0][0]), 0.999)
                self.assertLess(float(vecs_a[0][1]), 0.02)
                self.assertAlmostEqual(float(np.linalg.norm(vecs_a[0])), 1.0, places=5)

                # text_q32 was NEVER recompiled despite all modality transitions; non-pinned stayed <= 2.
                q32_compiles = [c for c in compiled_calls if c[0] == "model_text_q32.onnx"]
                self.assertEqual(len(q32_compiles), 1)
                self.assertLessEqual(max_non_pinned_during_compile["value"], 2)

                emb.close()
                self.assertEqual(len(emb._stages), 0)

    def test_startup_validation_and_text_only_mode(self) -> None:
        fake_ov = mock.MagicMock()
        fake_core = mock.MagicMock()
        fake_core.available_devices = ["NPU"]
        fake_req = mock.MagicMock()
        v = np.zeros((1, worker.DIM), dtype=np.float32)
        v[0, 0] = 1.0
        fake_req.get_tensor.return_value = mock.MagicMock(data=v)
        fake_compiled = mock.MagicMock()
        fake_compiled.create_infer_request.return_value = fake_req
        fake_core.compile_model.return_value = fake_compiled
        fake_ov.Core.return_value = fake_core
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            model_dir = Path(tmp) / "intel-npu"
            # Only text files present -> full mode fails at startup, text-only succeeds!
            _populate_model_dir(model_dir, include_multimodal=False)
            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                with self.assertRaises(FileNotFoundError):
                    worker.OpenVINONPUEmbedder(str(model_dir), text_only=False)

                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=True)
                with self.assertRaises(RuntimeError):
                    emb.embed_images(["a.png"], budget=140)
                with self.assertRaises(RuntimeError):
                    emb.embed_audio(["a.wav"])
                emb.close()

    def test_signal_handler_triggers_clean_embedder_close(self) -> None:
        fake_emb = _FakeEmbedder()
        prev_handlers = {
            sig: signal.getsignal(sig)
            for sig in (getattr(signal, "SIGTERM", None), getattr(signal, "SIGINT", None))
            if sig is not None
        }

        def _raise_sigterm(_emb: Any) -> int:
            handler = signal.getsignal(signal.SIGTERM)
            if callable(handler):
                handler(signal.SIGTERM, None)
            return 0

        try:
            with (
                mock.patch.object(worker, "OpenVINONPUEmbedder", return_value=fake_emb),
                mock.patch.object(worker, "serve", side_effect=_raise_sigterm),
                mock.patch.object(worker.sys, "stdout", io.StringIO()),
                mock.patch.object(worker.sys, "stderr", io.StringIO()),
            ):
                with self.assertRaises(SystemExit) as ctx:
                    worker.main(["--model", "/fake/model"])
        finally:
            for sig, handler in prev_handlers.items():
                signal.signal(sig, handler)
        self.assertEqual(ctx.exception.code, 0)
        self.assertTrue(fake_emb.closed)

    def test_sanitize_text_handles_lone_surrogates_and_non_str(self) -> None:
        self.assertEqual(worker.sanitize_text(None), "")
        self.assertEqual(worker.sanitize_text(42), "42")
        self.assertEqual(worker.sanitize_text("hello 🚀 world"), "hello 🚀 world")
        self.assertEqual(worker.sanitize_text("bad \ud83d surrogate \udfff end"), "bad \ufffd surrogate \ufffd end")

        # Excessively long text capped cleanly when max_chars is specified.
        huge = ("word " * 10000) + (" " * 5000)
        capped = worker.sanitize_text(huge, max_chars=1024)
        self.assertEqual(len(capped), 1024)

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
            def embed_texts(self, texts: list[str]):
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

    def test_file_lock_mutual_exclusion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            lock_path = Path(tmp) / ".stage.lock"
            probe_cmd = (
                "import sys\n"
                "from pathlib import Path\n"
                f"sys.path.insert(0, {str(Path(__file__).resolve().parent)!r})\n"
                "import digup_npu_worker as w\n"
                f"p = Path({str(lock_path)!r})\n"
                "try:\n"
                "    with w._file_lock(p, timeout_seconds=0.25):\n"
                "        print('ACQUIRED')\n"
                "except TimeoutError:\n"
                "    print('LOCKED')\n"
            )
            with worker._file_lock(lock_path, timeout_seconds=5.0):
                res_held = subprocess.run([sys.executable, "-c", probe_cmd], capture_output=True, text=True, check=True)
                self.assertEqual(res_held.stdout.strip(), "LOCKED")
            res_free = subprocess.run([sys.executable, "-c", probe_cmd], capture_output=True, text=True, check=True)
            self.assertEqual(res_free.stdout.strip(), "ACQUIRED")

    def test_wav_additional_formats_resampling_and_duration_cap(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            # 8-bit unsigned PCM (128 == 0.0, 192 == +0.5).
            p8 = root / "pcm8.wav"
            _write_custom_wav(p8, 1, 1, 16000, 8, bytes([128, 192, 64] * 100))
            s8 = worker.read_wav_mono_16k(str(p8))
            np.testing.assert_allclose(s8[:3], np.array([0.0, 0.5, -0.5], dtype=np.float32), atol=1e-5)

            # 32-bit signed PCM.
            p32 = root / "pcm32.wav"
            i32 = np.array([0, 1 << 30, -(1 << 30)], dtype="<i4")
            _write_custom_wav(p32, 1, 1, 16000, 32, i32.tobytes())
            s32 = worker.read_wav_mono_16k(str(p32))
            np.testing.assert_allclose(s32, np.array([0.0, 0.5, -0.5], dtype=np.float32), atol=1e-5)

            # 64-bit IEEE float WAV.
            p64 = root / "float64.wav"
            f64 = np.array([0.25, -0.75, 0.5], dtype="<f8")
            _write_custom_wav(p64, 3, 1, 16000, 64, f64.tobytes())
            s64 = worker.read_wav_mono_16k(str(p64))
            np.testing.assert_allclose(s64, np.array([0.25, -0.75, 0.5], dtype=np.float32), atol=1e-6)

            # Non-integer downsampling (44.1 kHz -> 16 kHz) and upsampling (8 kHz -> 16 kHz).
            p44 = root / "tone44.wav"
            t44 = np.arange(44100, dtype=np.float64) / 44100.0
            sig44 = (0.5 * np.sin(2.0 * math.pi * 440.0 * t44) + 0.5 * np.sin(2.0 * math.pi * 12000.0 * t44)).astype(
                "<f4"
            )
            _write_custom_wav(p44, 3, 1, 44100, 32, sig44.tobytes())
            s44 = worker.read_wav_mono_16k(str(p44))
            self.assertEqual(s44.size, 16000)

            p8k = root / "tone8k.wav"
            t8 = np.arange(8000, dtype=np.float64) / 8000.0
            sig8 = (0.5 * np.sin(2.0 * math.pi * 440.0 * t8)).astype("<f4")
            _write_custom_wav(p8k, 3, 1, 8000, 32, sig8.tobytes())
            s8k = worker.read_wav_mono_16k(str(p8k))
            self.assertEqual(s8k.size, 16000)

            # Duration cap: 35 s file capped at default 30 s (480,000 samples).
            plong = root / "long35s.wav"
            _write_custom_wav(plong, 1, 1, 16000, 16, np.zeros(16000 * 35, dtype="<i2").tobytes())
            slong = worker.read_wav_mono_16k(str(plong))
            self.assertEqual(slong.size, 16000 * 30)

            # 0-byte RIFF chunk (e.g. empty JUNK/PAD emitted by FFmpeg/DAWs) before fmt/data must not abort parsing.
            pzero = root / "zero_junk.wav"
            pcm16 = np.array([0, 16384, -16384], dtype="<i2")
            _write_custom_wav(
                pzero,
                1,
                1,
                16000,
                16,
                pcm16.tobytes(),
                extra_chunks=[(b"JUNK", b""), (b"PAD ", b"")],
            )
            szero = worker.read_wav_mono_16k(str(pzero))
            np.testing.assert_allclose(szero, np.array([0.0, 0.5, -0.5], dtype=np.float32), atol=1e-4)

    def test_warmup_rejects_degenerate_output_and_text_d256_no_cpu_fallback(self) -> None:
        fake_ov = mock.MagicMock()
        fake_core = mock.MagicMock()
        fake_core.available_devices = ["CPU", "NPU"]
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        # 1. Warmup producing all-zero vector must fail startup instead of returning ready.
        zero_req = mock.MagicMock()
        zero_req.get_tensor.return_value = mock.MagicMock(data=np.zeros((1, worker.DIM), dtype=np.float32))
        zero_compiled = mock.MagicMock()
        zero_compiled.create_infer_request.return_value = zero_req
        fake_core.compile_model.return_value = zero_compiled
        fake_ov.Core.return_value = fake_core

        with tempfile.TemporaryDirectory() as tmp:
            model_dir = Path(tmp) / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=False)
            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                with self.assertRaises(RuntimeError) as ctx:
                    worker.OpenVINONPUEmbedder(str(model_dir), text_only=True)
                self.assertIn("warmup failed", str(ctx.exception))

            # 2. text_d256 must NOT fall back to CPU when NPU compilation fails.
            good_vec = np.zeros((1, worker.DIM), dtype=np.float32)
            good_vec[0, 0] = 1.0
            good_req = mock.MagicMock()
            good_req.get_tensor.return_value = mock.MagicMock(data=good_vec)
            good_compiled = mock.MagicMock()
            good_compiled.create_infer_request.return_value = good_req

            seen_devices: list[tuple[str, str]] = []

            def _compile(path, device, _config):
                fname = Path(path).name
                seen_devices.append((fname, device))
                if fname == "model_text_d256.onnx":
                    raise RuntimeError("npu d256 fail")
                return good_compiled

            fake_core.compile_model.side_effect = _compile
            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=True)
                with self.assertRaises(RuntimeError):
                    emb.embed_texts([" ".join(f"w{i}" for i in range(40))])
                self.assertNotIn(("model_text_d256.onnx", "CPU"), seen_devices)
                emb.close()

    def test_json_nan_infinity_rejected_and_req_id_sanitized(self) -> None:
        embedder = _FakeEmbedder()
        raw_lines = [
            '{"id": NaN, "op": "info"}',
            '{"id": Infinity, "op": "info"}',
            '{"id": -Infinity, "op": "info"}',
            '{"id": true, "op": "info"}',
            '{"id": [1, 2], "op": "info"}',
            '{"id": "ok_id", "op": "unknown_op"}',
            '{"id": 9, "op": "quit"}',
        ]
        stdin = io.StringIO("\n".join(raw_lines) + "\n")
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(worker.sys, "stdin", stdin),
            mock.patch.object(worker.sys, "stdout", stdout),
            mock.patch.object(worker.sys, "stderr", stderr),
        ):
            rc = worker.serve(embedder)
        self.assertEqual(rc, 0)
        raw_replies = [line for line in stdout.getvalue().splitlines() if line.strip()]
        # 1 ready + 7 requests = 8 replies, all strict JSON with no NaN/Infinity.
        self.assertEqual(len(raw_replies), 8)
        parsed = [json.loads(line, parse_constant=worker._reject_json_constant) for line in raw_replies]
        for idx in (1, 2, 3):
            self.assertFalse(parsed[idx]["ok"])
            self.assertIsNone(parsed[idx]["id"])
            self.assertIn("invalid JSON constant", parsed[idx]["error"])
        # Non-int/str ids (bool, list) sanitize to None.
        self.assertTrue(parsed[4]["ok"])
        self.assertIsNone(parsed[4]["id"])
        self.assertTrue(parsed[5]["ok"])
        self.assertIsNone(parsed[5]["id"])
        self.assertFalse(parsed[6]["ok"])
        self.assertEqual(parsed[6]["id"], "ok_id")
        self.assertTrue(parsed[7]["ok"])
        self.assertEqual(parsed[7]["id"], 9)

    def test_reply_recursively_sanitizes_surrogates_and_truncates_errors(self) -> None:
        buf = io.StringIO()
        with mock.patch.object(worker.sys, "stdout", buf):
            worker.reply(
                {
                    "id": "bad\ud800id",
                    "ok": False,
                    "error": "path /tmp/a\ud800b\udfff.png failed",
                    "nested": {"k\ud800": ["v\udc00", ("t\ud83d", 1)]},
                }
            )
        raw = buf.getvalue()
        self.assertNotIn("\\ud800", raw.lower())
        self.assertNotIn("\\udfff", raw.lower())
        self.assertNotIn("\\udc00", raw.lower())
        decoded = json.loads(raw)
        self.assertEqual(decoded["id"], "bad\ufffdid")
        self.assertEqual(decoded["error"], "path /tmp/a\ufffdb\ufffd.png failed")
        self.assertEqual(decoded["nested"]["k\ufffd"], ["v\ufffd", ["t\ufffd", 1]])

        # Very long error messages from embedder/serve are truncated to <= 500 chars and sanitized.
        class _HugeErrEmbedder(_FakeEmbedder):
            def embed_texts(self, texts: list[str]):
                raise RuntimeError("X" * 1000 + "\ud800")

        stdin = io.StringIO(json.dumps({"id": 1, "op": "text", "inputs": ["hi"]}) + "\n")
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(worker.sys, "stdin", stdin),
            mock.patch.object(worker.sys, "stdout", stdout),
            mock.patch.object(worker.sys, "stderr", stderr),
        ):
            worker.serve(_HugeErrEmbedder())
        err_reply = json.loads(stdout.getvalue().splitlines()[1])
        self.assertFalse(err_reply["ok"])
        self.assertLessEqual(len(err_reply["error"]), 500)
        self.assertNotIn("\\ud800", stdout.getvalue().lower())

        # Empty-message KeyError() in embed_images / embed_audio still emits exception type & logs.
        fake_ov = mock.MagicMock()
        fake_core = mock.MagicMock()
        fake_core.available_devices = ["NPU"]
        good_vec = np.zeros((1, worker.DIM), dtype=np.float32)
        good_vec[0, 0] = 1.0
        fake_req = mock.MagicMock()
        fake_req.get_tensor.return_value = mock.MagicMock(data=good_vec)
        fake_compiled = mock.MagicMock()
        fake_compiled.create_infer_request.return_value = fake_req
        fake_core.compile_model.return_value = fake_compiled
        fake_ov.Core.return_value = fake_core
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            model_dir = Path(tmp) / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=True)
            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False)
                err_buf = io.StringIO()
                with (
                    mock.patch.object(worker, "preprocess_image", side_effect=KeyError()),
                    mock.patch.object(worker, "read_wav_mono_16k", side_effect=KeyError("bad\ud800" + "Z" * 400)),
                    mock.patch.object(worker.sys, "stderr", err_buf),
                ):
                    img_vecs, img_errs = emb.embed_images(["a.png"], budget=70)
                    aud_vecs, aud_errs = emb.embed_audio(["a.wav"])
                self.assertEqual(img_vecs, [None])
                self.assertTrue((img_errs[0] or "").startswith("KeyError:"))
                self.assertEqual(aud_vecs, [None])
                self.assertTrue((aud_errs[0] or "").startswith("KeyError:"))
                self.assertLessEqual(len(aud_errs[0] or ""), 300)
                self.assertNotIn("\ud800", aud_errs[0] or "")
                self.assertIn("image item 0", err_buf.getvalue())
                self.assertIn("audio item 0", err_buf.getvalue())
                emb.close()

    def test_signal_handler_async_signal_safe_no_stderr_reentrancy(self) -> None:
        prev_handlers = {
            sig: signal.getsignal(sig)
            for sig in (getattr(signal, "SIGTERM", None), getattr(signal, "SIGINT", None))
            if sig is not None
        }
        writes: list[tuple[int, bytes]] = []

        class _ReentrantStderr:
            def write(self, _s: str) -> int:
                raise RuntimeError("reentrant call inside <_io.BufferedWriter>")

            def flush(self) -> None:
                raise RuntimeError("reentrant call inside <_io.BufferedWriter>")

        try:
            worker._install_signal_handlers()
            handler = signal.getsignal(signal.SIGTERM)
            self.assertTrue(callable(handler))
            with (
                mock.patch.object(worker.sys, "stderr", _ReentrantStderr()),
                mock.patch.object(worker.os, "write", side_effect=lambda fd, data: writes.append((fd, data)) or len(data)),
            ):
                with self.assertRaises(SystemExit) as ctx:
                    handler(signal.SIGTERM, None)
            self.assertEqual(ctx.exception.code, 0)
            self.assertEqual(len(writes), 1)
            self.assertEqual(writes[0][0], 2)
            self.assertIn(b"received signal", writes[0][1])
        finally:
            for sig, h in prev_handlers.items():
                signal.signal(sig, h)

    def test_image_la_mode_bilevel_1_float_inf_and_exif_resize_before_transpose(self) -> None:
        # 1. Pillow "La" premultiplied luminance+alpha must not crash and must composite alpha onto white.
        la_premul = Image.new("La", (96, 96), color=(0, 0))
        rgb_from_la = worker._to_rgb_resized(la_premul, 48, 48)
        self.assertEqual(rgb_from_la.mode, "RGB")
        self.assertEqual(rgb_from_la.size, (48, 48))
        np.testing.assert_allclose(np.asarray(rgb_from_la, dtype=np.float32), 255.0, atol=1.0)
        rgb_from_la.close()
        la_premul.close()

        # 2. 1-bit bilevel ("1") image converts cleanly via "L" resize.
        bilevel = Image.new("1", (192, 192), color=1)
        rgb_from_1 = worker._to_rgb_resized(bilevel, 48, 48)
        self.assertEqual(rgb_from_1.mode, "RGB")
        self.assertEqual(rgb_from_1.size, (48, 48))
        np.testing.assert_allclose(np.asarray(rgb_from_1, dtype=np.float32), 255.0, atol=1.0)
        rgb_from_1.close()
        bilevel.close()

        # 3. High-depth "F" with [0..255] + +inf / -inf / nan maps +inf -> 255 (white), not 1.0!
        f_arr = np.full((48, 48), 128.0, dtype=np.float32)
        f_arr[0, :] = 0.0
        f_arr[1, :] = 255.0
        f_arr[2, :] = float("inf")
        f_arr[3, :] = float("-inf")
        f_arr[4, :] = float("nan")
        f_img = Image.fromarray(f_arr, mode="F")
        norm_l = worker._normalize_high_depth_to_l(f_img)
        norm_u8 = np.asarray(norm_l)
        self.assertEqual(int(norm_u8[0, 0]), 0)
        self.assertEqual(int(norm_u8[1, 0]), 255)
        self.assertEqual(int(norm_u8[2, 0]), 255)  # +inf -> white (255), NOT 1!
        self.assertEqual(int(norm_u8[3, 0]), 0)    # -inf -> black (0)
        self.assertEqual(int(norm_u8[4, 0]), 0)    # nan -> 0
        self.assertAlmostEqual(int(norm_u8[10, 0]), 128, delta=1)
        norm_l.close()
        f_img.close()

        # Also "F" in [0.0, 0.5] + +inf maps +inf -> 255 while keeping 0.5 -> ~128.
        f_unit = np.full((16, 16), 0.5, dtype=np.float32)
        f_unit[0, 0] = float("inf")
        f_unit_img = Image.fromarray(f_unit, mode="F")
        norm_unit = np.asarray(worker._normalize_high_depth_to_l(f_unit_img))
        self.assertEqual(int(norm_unit[0, 0]), 255)
        self.assertAlmostEqual(int(norm_unit[8, 8]), 128, delta=1)
        f_unit_img.close()

        # 4. orient==1 skips exif_transpose; orient==6 resizes BEFORE exif_transpose & positions are cached.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            plain_png = root / "plain.png"
            Image.new("RGB", (960, 720), color=(20, 40, 60)).save(plain_png, format="PNG")
            with mock.patch("PIL.ImageOps.exif_transpose") as mock_et:
                pv1, pos1, tok1 = worker.preprocess_image(str(plain_png), 70)
                pv2, pos2, tok2 = worker.preprocess_image(str(plain_png), 70)
            self.assertEqual(mock_et.call_count, 0)
            self.assertEqual(tok1, tok2)
            self.assertIs(pos1, pos2)  # Cached coordinate grid!
            np.testing.assert_allclose(pv1, pv2)

            # Save asymmetric portrait image with EXIF orient=6 (90° CW): red top strip in raw coords -> right side after CW rotation.
            rot_path = root / "rot6.png"
            arr = np.zeros((720, 960, 3), dtype=np.uint8)
            arr[:360, :, :] = [255, 0, 0]
            arr[360:, :, :] = [0, 0, 255]
            ex = Image.Exif()
            ex[274] = 6
            Image.fromarray(arr, mode="RGB").save(rot_path, format="PNG", exif=ex)

            seen_sizes: list[tuple[int, int]] = []
            from PIL import ImageOps as _ImageOps

            orig_et = _ImageOps.exif_transpose

            def _spy_et(im, *args, **kwargs):
                seen_sizes.append(im.size)
                return orig_et(im, *args, **kwargs)

            with mock.patch("PIL.ImageOps.exif_transpose", side_effect=_spy_et):
                pv_r, pos_r, tok_r = worker.preprocess_image(str(rot_path), 70)
            self.assertEqual(len(seen_sizes), 1)
            # Must have resized BEFORE transposing (much smaller than 960x720)!
            self.assertLess(seen_sizes[0][0], 960)
            self.assertLess(seen_sizes[0][1], 720)
            self.assertGreater(tok_r, 0)
            # Verify out_patches reuse zeroes padded tail.
            buf = np.full((1, 70 * 9, 768), 99.0, dtype=np.float32)
            pv_buf, pos_buf, _ = worker.preprocess_image(str(rot_path), 70, out_patches=buf)
            self.assertIs(pv_buf, buf)
            pad_mask = (pos_buf[0] < 0).any(axis=-1)
            if np.any(pad_mask):
                self.assertTrue(np.all(pv_buf[0][pad_mask] == 0.0))

    def test_windows_file_lock_no_prewrite_and_selective_retry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            lock_path = Path(tmp) / ".win.lock"
            calls = {"count": 0, "unlocks": 0}

            class _FakeMsvcrt:
                LK_NBLCK = 2
                LK_UNLCK = 0

                @staticmethod
                def locking(_fd: int, mode: int, nbytes: int) -> None:
                    assert nbytes == 1
                    if mode == _FakeMsvcrt.LK_UNLCK:
                        calls["unlocks"] += 1
                        return
                    calls["count"] += 1
                    if calls["count"] == 1:
                        err = OSError(errno.EACCES, "locked")
                        err.winerror = 33
                        raise err
                    if calls["count"] == 2:
                        err = OSError(errno.EAGAIN, "sharing")
                        err.winerror = 32
                        raise err

            with (
                mock.patch.object(worker.os, "name", "nt"),
                mock.patch.dict(worker.sys.modules, {"msvcrt": _FakeMsvcrt}),
                mock.patch.object(worker.time, "sleep"),
            ):
                with worker._file_lock(lock_path, timeout_seconds=5.0):
                    # Lock file must NOT be pre-written (0 bytes, no creation write race).
                    self.assertEqual(lock_path.stat().st_size, 0)
            self.assertEqual(calls["count"], 3)
            self.assertEqual(calls["unlocks"], 1)

            # Non-contention OSError (e.g. EBADF) must fail immediately without spinning until timeout.
            class _BadFdMsvcrt:
                LK_NBLCK = 2
                LK_UNLCK = 0

                @staticmethod
                def locking(_fd: int, _mode: int, _nbytes: int) -> None:
                    raise OSError(errno.EBADF, "bad file descriptor")

            with (
                mock.patch.object(worker.os, "name", "nt"),
                mock.patch.dict(worker.sys.modules, {"msvcrt": _BadFdMsvcrt}),
                mock.patch.object(worker.time, "sleep") as mock_sleep,
            ):
                with self.assertRaises(OSError) as ctx:
                    with worker._file_lock(lock_path, timeout_seconds=180.0):
                        pass
                self.assertEqual(ctx.exception.errno, errno.EBADF)
                self.assertEqual(mock_sleep.call_count, 0)

    def test_stdio_framing_broken_pipe_variants_windows_setstdhandle_and_stdin_oserror(self) -> None:
        # 1. configure_stdio sets newline="\n" on stdin so bare \r does not split frames.
        reconf_calls: list[tuple[str, dict]] = []

        class _FakeStream:
            def __init__(self, name: str) -> None:
                self.name = name

            def reconfigure(self, **kwargs: Any) -> None:
                reconf_calls.append((self.name, kwargs))

        with (
            mock.patch.object(worker.sys, "stdin", _FakeStream("stdin")),
            mock.patch.object(worker.sys, "stdout", _FakeStream("stdout")),
            mock.patch.object(worker.sys, "stderr", _FakeStream("stderr")),
        ):
            worker.configure_stdio()
        self.assertEqual(reconf_calls[0], ("stdin", {"encoding": "utf-8", "errors": "replace", "newline": "\n"}))

        # 2. _is_broken_pipe handles BrokenPipeError, EPIPE, ESHUTDOWN, EINVAL (when allowed), and winerror 109/232.
        self.assertTrue(worker._is_broken_pipe(BrokenPipeError()))
        self.assertTrue(worker._is_broken_pipe(OSError(errno.EPIPE, "pipe")))
        self.assertTrue(worker._is_broken_pipe(OSError(errno.ESHUTDOWN, "shutdown")))
        self.assertTrue(worker._is_broken_pipe(OSError(errno.EINVAL, "ucrt flush")))
        self.assertFalse(worker._is_broken_pipe(OSError(errno.EINVAL, "other"), allow_einval=False))
        for win_code in (109, 232):
            e = OSError("win pipe")
            e.winerror = win_code
            self.assertTrue(worker._is_broken_pipe(e))
            self.assertTrue(worker._is_broken_pipe(e, allow_einval=False))
        self.assertFalse(worker._is_broken_pipe(OSError(errno.ENOENT, "no file")))

        # 3. isolate_protocol_stdout invokes SetStdHandle(-11, get_osfhandle(orig_fd)) on Windows,
        # even when sys.stderr has no fileno() and devnull_fd is opened & closed.
        for mod in (worker, mlx_worker):
            set_handle_calls: list[tuple] = []
            get_osf_fds: list[int] = []
            fake_windll = mock.MagicMock()
            fake_windll.kernel32.SetStdHandle.side_effect = (
                lambda h_id, h_val: set_handle_calls.append((h_id, h_val)) or 1
            )
            fake_msvcrt = mock.MagicMock()
            fake_msvcrt.get_osfhandle.side_effect = lambda fd: get_osf_fds.append(fd) or 4321
            fake_ctypes = mock.MagicMock()
            fake_ctypes.windll = fake_windll
            fake_ctypes.c_void_p.side_effect = lambda x: ("c_void_p", x)
            fake_out_stream = io.StringIO()
            fake_stdout = mock.MagicMock()
            fake_stdout.fileno.return_value = 10
            fake_stderr = mock.MagicMock()
            fake_stderr.fileno.side_effect = io.UnsupportedOperation("no stderr fd")
            with (
                mock.patch.object(mod, "_PROTOCOL_OUT", None),
                mock.patch.object(mod.os, "name", "nt"),
                mock.patch.object(mod.sys, "stdout", fake_stdout),
                mock.patch.object(mod.sys, "stderr", fake_stderr),
                mock.patch.object(mod.os, "dup", return_value=12),
                mock.patch.object(mod.os, "set_inheritable"),
                mock.patch.object(mod.os, "open", return_value=99),
                mock.patch.object(mod.os, "dup2"),
                mock.patch.object(mod.os, "close") as mock_close,
                mock.patch.object(mod.os, "fdopen", return_value=fake_out_stream),
                mock.patch.dict(mod.sys.modules, {"ctypes": fake_ctypes, "msvcrt": fake_msvcrt}),
            ):
                stream = mod.isolate_protocol_stdout()
                self.assertIs(stream, fake_out_stream)
                mod._PROTOCOL_OUT = None
            # Must fetch OS handle of orig_fd (10), NOT temporary devnull_fd (99) which is closed in finally!
            self.assertEqual(get_osf_fds, [10])
            self.assertEqual(set_handle_calls, [(-11, ("c_void_p", 4321))])
            mock_close.assert_called_once_with(99)

        # 3b. _process_rss_bytes sets explicit Win64 argtypes/restype on GetCurrentProcess & GetProcessMemoryInfo.
        import ctypes as _real_ctypes

        for mod in (worker, mlx_worker):
            fake_windll = mock.MagicMock()
            fake_windll.kernel32.GetCurrentProcess.return_value = 0x1_0000_FFFF

            def _fake_gpmi(_handle: Any, counters_ptr: Any, _cb: int) -> int:
                counters_ptr._obj.WorkingSetSize = 98_765_432
                return 1

            fake_windll.psapi.GetProcessMemoryInfo.side_effect = _fake_gpmi
            with (
                mock.patch.object(mod.sys, "platform", "win32"),
                mock.patch.object(mod.os, "name", "nt"),
                mock.patch.object(_real_ctypes, "windll", fake_windll, create=True),
            ):
                rss = mod._process_rss_bytes()
            self.assertEqual(rss, 98_765_432)
            self.assertEqual(fake_windll.kernel32.GetCurrentProcess.argtypes, [])
            self.assertIs(fake_windll.kernel32.GetCurrentProcess.restype, _real_ctypes.c_void_p)
            self.assertEqual(
                fake_windll.psapi.GetProcessMemoryInfo.argtypes,
                [_real_ctypes.c_void_p, _real_ctypes.c_void_p, _real_ctypes.c_uint32],
            )
            self.assertIs(fake_windll.psapi.GetProcessMemoryInfo.restype, _real_ctypes.c_int)

        # 4. serve() handles OSError during stdin iteration without crashing.
        class _BrokenStdin:
            def __iter__(self):
                return self

            def __next__(self) -> str:
                raise OSError(errno.EIO, "parent pipe aborted")

        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(worker.sys, "stdin", _BrokenStdin()),
            mock.patch.object(worker.sys, "stdout", stdout),
            mock.patch.object(worker.sys, "stderr", stderr),
        ):
            self.assertEqual(worker.serve(_FakeEmbedder()), 0)
        self.assertIn("stdin read failed", stderr.getvalue())

    def test_locked_cache_blob_retry_omits_cache_dir_and_cpu_dot_no_fallback(self) -> None:
        # 1. Locked corrupt blob + subdir in cache -> subdir purged, locked blob remains -> retry omits CACHE_DIR.
        compile_configs: list[dict] = []
        attempt = {"n": 0}

        class _LockedRetryCore:
            available_devices = ["NPU"]

            def compile_model(self, path, device, config):
                del path, device
                compile_configs.append(dict(config))
                if "CACHE_DIR" in config and attempt["n"] == 0:
                    attempt["n"] += 1
                    raise RuntimeError("corrupt locked blob")
                if "CACHE_DIR" in config:
                    raise RuntimeError("still failing with locked CACHE_DIR!")
                req = mock.MagicMock()
                v = np.zeros((1, worker.DIM), dtype=np.float32)
                v[0, 0] = 1.0
                req.get_tensor.return_value = mock.MagicMock(data=v)
                comp = mock.MagicMock()
                comp.create_infer_request.return_value = req
                return comp

        fake_ov = mock.MagicMock()
        fake_ov.Core.return_value = _LockedRetryCore()
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=False)
            cache_dir = root / "cache"
            q32_cache = cache_dir / f"{worker.MODEL_REVISION[:12]}-NPU-text_q32"
            q32_cache.mkdir(parents=True)
            locked_blob = q32_cache / "locked.blob"
            locked_blob.write_bytes(b"corrupt")
            stale_sub = q32_cache / "stale_subdir"
            stale_sub.mkdir()
            (stale_sub / "inner.bin").write_bytes(b"old")

            orig_unlink = Path.unlink

            def _fail_locked_unlink(self_path: Path, *args, **kwargs):
                if self_path == locked_blob:
                    raise PermissionError("file locked by antivirus")
                return orig_unlink(self_path, *args, **kwargs)

            with (
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}),
                mock.patch.object(Path, "unlink", _fail_locked_unlink),
            ):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=True, cache_dir=str(cache_dir))
                self.assertFalse(stale_sub.exists())
                self.assertTrue(locked_blob.exists())
                self.assertEqual(len(compile_configs), 2)
                self.assertIn("CACHE_DIR", compile_configs[0])
                self.assertNotIn("CACHE_DIR", compile_configs[1])
                self.assertEqual(emb.info["telemetry"]["residency"]["cache_purges_total"], 1)
                self.assertEqual(emb.info["telemetry"]["stages"]["text_q32"]["cache_status"], "purged_recompiled")
                emb.close()

        # 2. CPU.0 device does NOT trigger redundant CPU fallback when a multimodal stage fails.
        seen_devices: list[tuple[str, str]] = []

        class _CpuDotCore:
            available_devices = ["CPU.0"]

            def compile_model(self, path, device, _config):
                fname = Path(path).name
                seen_devices.append((fname, device))
                if fname == "vision_encoder_static_70.onnx":
                    raise RuntimeError("vision fail on CPU.0")
                req = mock.MagicMock()
                v = np.zeros((1, worker.DIM), dtype=np.float32)
                v[0, 0] = 1.0
                req.get_tensor.return_value = mock.MagicMock(data=v)
                comp = mock.MagicMock()
                comp.create_infer_request.return_value = req
                return comp

        fake_ov2 = mock.MagicMock()
        fake_ov2.Core.return_value = _CpuDotCore()
        with tempfile.TemporaryDirectory() as tmp:
            model_dir = Path(tmp) / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=True)
            with (
                mock.patch.dict(worker.os.environ, {"DIGUP_NPU_OPENVINO_DEVICE": "CPU"}),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov2, "tokenizers": fake_tok_mod}),
            ):
                emb2 = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False)
                self.assertEqual(emb2.device, "CPU.0")
                with self.assertRaises(RuntimeError):
                    emb2.embed_images(["a.png"], budget=70)
                self.assertEqual(
                    [dev for fn, dev in seen_devices if fn == "vision_encoder_static_70.onnx"],
                    ["CPU.0"],
                )
                emb2.close()

    def test_pack_vectors_error_norm_contract_and_serve_count_validation(self) -> None:
        v = np.zeros(worker.DIM, dtype=np.float32)
        v[0] = 1.0
        zero = np.zeros(worker.DIM, dtype=np.float32)

        with self.assertRaises(ValueError):
            worker.pack_vectors([], worker.DIM, errors=["unexpected"])
        with self.assertRaises(ValueError):
            worker.pack_vectors([v], worker.DIM, errors=[])
        with self.assertRaises(ValueError):
            worker.pack_vectors([None], worker.DIM, errors=[None])
        with self.assertRaises(ValueError):
            worker.pack_vectors([zero], worker.DIM, errors=[None])

        # Valid: zero/None vector paired with non-None error.
        packed = worker.pack_vectors([v, None, zero], worker.DIM, errors=[None, "missing", "bad"])
        decoded = np.frombuffer(base64.b64decode(packed), dtype="<f4").reshape(3, worker.DIM)
        self.assertAlmostEqual(float(decoded[0, 0]), 1.0)
        self.assertTrue(np.all(decoded[1] == 0.0))
        self.assertTrue(np.all(decoded[2] == 0.0))

        # serve() catches mismatched vector count from a buggy embedder.
        class _BadCountEmbedder(_FakeEmbedder):
            def embed_texts(self, _texts: list[str]):
                return [v], [None]  # returns 1 vector for 2 inputs

        stdin = io.StringIO(json.dumps({"id": 1, "op": "text", "inputs": ["a", "b"]}) + "\n")
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(worker.sys, "stdin", stdin),
            mock.patch.object(worker.sys, "stdout", stdout),
            mock.patch.object(worker.sys, "stderr", stderr),
        ):
            worker.serve(_BadCountEmbedder())
        resp = json.loads(stdout.getvalue().splitlines()[1])
        self.assertFalse(resp["ok"])
        self.assertIn("vector(s) for 2 input(s)", resp["error"])

    def test_huge_text_bounded_prefix_text_fits_parity_and_tokenizer_fast_paths(self) -> None:
        # 1. Leading whitespace stripped before prefix cap; huge strings bounded cleanly.
        self.assertEqual(worker.sanitize_text((" " * 100_000) + "hello", max_chars=256), "hello")
        capped = worker.sanitize_text("a" * 500_000, max_chars=256)
        self.assertEqual(len(capped), 256)

        # 2. text_fits collapses whitespace before checking length (matching embed_texts!).
        tok = _FakeTokenizer()
        spaced = "hello" + (" " * 40_000)
        self.assertTrue(worker.text_fits(tok, spaced, 32))

        # 3. Truncate BEFORE forbidden-ID scan avoids unnecessary re-tokenization for tail tokens.
        class _CountingStubbornTokenizer(_FakeTokenizer):
            def __init__(self) -> None:
                super().__init__()
                self.encode_calls = 0

            def encode(self, text: str, add_special_tokens: bool = True) -> _FakeEncoding:
                self.encode_calls += 1
                words = text.split()
                raw_ids = [
                    worker.DEFAULT_SPECIAL_IDS[w] if w in worker.DEFAULT_SPECIAL_IDS else 200 + i
                    for i, w in enumerate(words)
                ]
                return _FakeEncoding(raw_ids)

        ctok = _CountingStubbornTokenizer()
        tail_special = " ".join(f"w{i}" for i in range(40)) + " <|image|> <bos>"
        ids, mask = worker.encode_fixed_text(ctok, tail_special, 32)
        self.assertEqual(ctok.encode_calls, 1)  # Truncated to 32 before scanning -> no 2nd encode!
        self.assertEqual(ids.shape, (1, 32))
        self.assertEqual(int(mask.sum()), 32)

        # 4. Pre-allocated int64 buffers in _finalize_encoding.
        out_ids = np.full((1, 32), 777, dtype=np.int64)
        out_mask = np.full((1, 32), 777, dtype=np.int64)
        enc = worker._encode_user_text(tok, "hello world", max_tokens=32)
        got_ids, got_mask = worker._finalize_encoding(tok, enc, 32, out_ids=out_ids, out_mask=out_mask)
        self.assertIs(got_ids, out_ids)
        self.assertIs(got_mask, out_mask)
        self.assertEqual(int(got_ids[0, 0]), 2)
        self.assertEqual(int(got_ids[0, 3]), 1)
        self.assertTrue(np.all(got_ids[0, 4:] == 0))
        self.assertTrue(np.all(got_mask[0, 4:] == 0))

    def test_rf64_ds64_float64_mean_24bit_pcm_and_fft_resampler(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            # 1. RF64 with ds64 chunk + trailing LIST/INFO metadata must NOT decode metadata as audio.
            rf64_path = root / "clip.rf64.wav"
            pcm_vals = np.linspace(-0.5, 0.5, 1600, dtype=np.float32)
            pcm16 = (pcm_vals * 32768.0).astype("<i2").tobytes()
            fmt_body = struct.pack("<HHIIHH", 1, 1, 16000, 32000, 2, 16)
            list_body = b"INFOINAM\x08\x00\x00\x00TESTCLIP" * 20
            ds64_body = struct.pack("<QQQI", 0, len(pcm16), 1600, 0)
            body = (
                struct.pack("<4sI", b"ds64", len(ds64_body))
                + ds64_body
                + struct.pack("<4sI", b"fmt ", len(fmt_body))
                + fmt_body
                + struct.pack("<4sI", b"data", 0xFFFFFFFF)
                + pcm16
                + struct.pack("<4sI", b"LIST", len(list_body))
                + list_body
            )
            rf64_path.write_bytes(struct.pack("<4sI4s", b"RF64", 0xFFFFFFFF, b"WAVE") + body)
            got_rf64 = worker.read_wav_mono_16k(str(rf64_path))
            self.assertEqual(got_rf64.size, 1600)
            np.testing.assert_allclose(got_rf64, pcm_vals, atol=1e-4)

            # 2. RF64 with data chunk BEFORE fmt chunk uses ds64 data_size64 to seek cleanly to fmt.
            rf64_rev = root / "rev.rf64.wav"
            body_rev = (
                struct.pack("<4sI", b"ds64", len(ds64_body))
                + ds64_body
                + struct.pack("<4sI", b"data", 0xFFFFFFFF)
                + pcm16
                + struct.pack("<4sI", b"fmt ", len(fmt_body))
                + fmt_body
            )
            rf64_rev.write_bytes(struct.pack("<4sI4s", b"RF64", 0xFFFFFFFF, b"WAVE") + body_rev)
            got_rev = worker.read_wav_mono_16k(str(rf64_rev))
            self.assertEqual(got_rev.size, 1600)

            # 3. Stereo float32 WAV with huge finite samples (2e38) must NOT overflow float32 sum during mean.
            big_path = root / "big_stereo.wav"
            big_stereo = np.full((64, 2), 2.0e38, dtype="<f4")
            _write_custom_wav(big_path, 3, 2, 16000, 32, big_stereo.tobytes())
            got_big = worker.read_wav_mono_16k(str(big_path))
            self.assertTrue(np.all(np.isfinite(got_big)))
            np.testing.assert_allclose(got_big, 2.0e38, rtol=1e-5)

            # 4. 24-bit signed PCM edge values bit-exact check.
            p24 = root / "pcm24_edges.wav"
            edges = [-8388608, -1, 0, 1, 4194304, 8388607]
            raw24 = b"".join(int(v).to_bytes(3, "little", signed=True) for v in edges)
            _write_custom_wav(p24, 1, 1, 16000, 24, raw24)
            got_24 = worker.read_wav_mono_16k(str(p24))
            expected_24 = (np.array(edges, dtype=np.float32) / np.float32(8388608.0)).astype(np.float32)
            np.testing.assert_array_equal(got_24, expected_24)

            # 5. Strided BLAS integer downsampling (32k -> 16k) and FFT overlap-save (96k -> 16k, num_taps > 65).
            for sr, dur in ((32000, 1.0), (96000, 0.25), (192000, 0.1)):
                n = int(sr * dur)
                t = np.arange(n, dtype=np.float64) / sr
                sig = (0.5 * np.sin(2.0 * math.pi * 440.0 * t) + 0.5 * np.sin(2.0 * math.pi * 12000.0 * t)).astype(
                    np.float32
                )
                out = worker._resample_audio(sig, sr, 16000)
                self.assertEqual(out.size, int(round(n * (16000.0 / sr))))
                self.assertEqual(out.dtype, np.float32)
                self.assertTrue(np.all(np.isfinite(out)))
                if dur >= 0.25:
                    spec = np.abs(np.fft.rfft(out))
                    freqs = np.fft.rfftfreq(out.size, 1.0 / 16000.0)
                    p440 = float(spec[np.argmin(np.abs(freqs - 440.0))])
                    p4000 = float(spec[np.argmin(np.abs(freqs - 4000.0))])
                    self.assertLess(20.0 * math.log10(max(p4000, 1e-12) / p440), -55.0)

    def test_openvino_prealloc_zero_copy_async_pipeline_properties_and_telemetry(self) -> None:
        class _ShapedTensor:
            def __init__(self, shape: tuple[int, ...], dtype: Any) -> None:
                self.data = np.zeros(shape, dtype=dtype)

        events: list[str] = []
        compile_configs: list[tuple[str, str, dict]] = []
        set_tensor_calls: list[tuple[str, str, Any]] = []

        class _ShapedAsyncReq:
            def __init__(self, fname: str) -> None:
                self.fname = fname
                self.tensors: dict[Any, _ShapedTensor] = {}
                self.infer_no_arg_calls = 0
                self.async_calls = 0
                self.wait_calls = 0
                self._in_flight = False
                if fname == "model_text_q32.onnx":
                    self.tensors["input_ids"] = _ShapedTensor((1, worker.QUERY_LEN), np.int64)
                    self.tensors["attention_mask"] = _ShapedTensor((1, worker.QUERY_LEN), np.int64)
                    self.tensors["sentence_embedding"] = _ShapedTensor((1, worker.DIM), np.float32)
                elif fname == "model_text_d256.onnx":
                    self.tensors["input_ids"] = _ShapedTensor((1, worker.DOC_LEN), np.int64)
                    self.tensors["attention_mask"] = _ShapedTensor((1, worker.DOC_LEN), np.int64)
                    self.tensors["sentence_embedding"] = _ShapedTensor((1, worker.DIM), np.float32)
                elif fname == "vision_encoder_static_140.onnx":
                    self.tensors["pixel_values"] = _ShapedTensor((1, 140 * 9, 768), np.float32)
                    self.tensors["pixel_position_ids"] = _ShapedTensor((1, 140 * 9, 2), np.int64)
                    self.tensors[0] = _ShapedTensor((1, 140, 256), np.float32)
                elif fname == "model_image_140.onnx":
                    self.tensors["input_ids"] = _ShapedTensor((1, worker.IMAGE_LEN[140]), np.int64)
                    self.tensors["attention_mask"] = _ShapedTensor((1, worker.IMAGE_LEN[140]), np.int64)
                    self.tensors["image_features"] = _ShapedTensor((1, 140, 256), np.float32)
                    self.tensors["sentence_embedding"] = _ShapedTensor((1, worker.DIM), np.float32)
                elif fname == "vision_encoder_static_70.onnx":
                    self.tensors["pixel_values"] = _ShapedTensor((1, 70 * 9, 768), np.float32)
                    self.tensors["pixel_position_ids"] = _ShapedTensor((1, 70 * 9, 2), np.int64)
                    self.tensors[0] = _ShapedTensor((1, 70, 256), np.float32)
                elif fname == "model_image_70.onnx":
                    self.tensors["input_ids"] = _ShapedTensor((1, worker.IMAGE_LEN[70]), np.int64)
                    self.tensors["attention_mask"] = _ShapedTensor((1, worker.IMAGE_LEN[70]), np.int64)
                    self.tensors["image_features"] = _ShapedTensor((1, 70, 256), np.float32)
                    self.tensors["sentence_embedding"] = _ShapedTensor((1, worker.DIM), np.float32)
                elif fname == "audio_encoder_static_10s_int8.onnx":
                    self.tensors["input_features"] = _ShapedTensor((1, worker.AUDIO_FRAMES, worker.AUDIO_MELS), np.float32)
                    self.tensors["input_features_mask"] = _ShapedTensor((1, worker.AUDIO_FRAMES), bool)
                    self.tensors["audio_features"] = _ShapedTensor((1, 250, 256), np.float32)
                elif fname == "model_audio_250.onnx":
                    self.tensors["input_ids"] = _ShapedTensor((1, worker.AUDIO_LEN), np.int64)
                    self.tensors["attention_mask"] = _ShapedTensor((1, worker.AUDIO_LEN), np.int64)
                    self.tensors["audio_features"] = _ShapedTensor((1, 250, 256), np.float32)
                    self.tensors["sentence_embedding"] = _ShapedTensor((1, worker.DIM), np.float32)

            def _compute(self) -> None:
                if "sentence_embedding" in self.tensors:
                    emb_t = self.tensors["sentence_embedding"].data
                    emb_t.fill(0.0)
                    if "image_features" in self.tensors:
                        emb_t[0, 0] = float(np.mean(self.tensors["image_features"].data)) + 1.0
                    elif "audio_features" in self.tensors:
                        emb_t[0, 1] = float(np.mean(self.tensors["audio_features"].data)) + 1.0
                    else:
                        emb_t[0, int(self.tensors["input_ids"].data[0, 1]) % worker.DIM] = 1.0
                elif 0 in self.tensors:
                    self.tensors[0].data.fill(float(np.mean(self.tensors["pixel_values"].data)) + 0.5)
                elif "audio_features" in self.tensors:
                    self.tensors["audio_features"].data.fill(0.75)

            def get_tensor(self, port: Any) -> _ShapedTensor:
                return self.tensors[port]

            def set_tensor(self, port: Any, tensor: _ShapedTensor) -> None:
                set_tensor_calls.append((self.fname, str(port), tensor))
                self.tensors[port] = tensor

            def infer(self, inputs: Any = None) -> None:
                assert inputs is None, "expected 0-arg pre-allocated infer()"
                self.infer_no_arg_calls += 1
                self._compute()

            def start_async(self) -> None:
                self.async_calls += 1
                self._in_flight = True
                events.append(f"start_async:{self.fname}")
                self._compute()

            def wait(self) -> None:
                assert self._in_flight
                self._in_flight = False
                self.wait_calls += 1
                events.append(f"wait:{self.fname}")

        reqs_by_fname: dict[str, _ShapedAsyncReq] = {}

        class _ShapedCompiled:
            def __init__(self, fname: str) -> None:
                self.fname = fname

            def create_infer_request(self) -> _ShapedAsyncReq:
                req = _ShapedAsyncReq(self.fname)
                reqs_by_fname[self.fname] = req
                return req

            def output(self, key: Any) -> Any:
                return key

        force_vis70_cpu = {"enabled": False}

        class _ShapedCore:
            available_devices = ["CPU", "NPU.0"]

            def get_property(self, device: str, prop: str) -> Any:
                if device == "NPU.0":
                    props = {
                        "FULL_DEVICE_NAME": "Intel(R) AI Boost",
                        "DEVICE_ARCHITECTURE": "4000",
                        "NPU_DRIVER_VERSION": "32.0.100.3104",
                        "NPU_MAX_TILES": 6,
                        "NPU_DEVICE_TOTAL_MEM_SIZE": 8 * 1024**3,
                        "NPU_DEVICE_ALLOC_MEM_SIZE": 256 * 1024**2,
                        "OPTIMIZATION_CAPABILITIES": ["INT8", "FP16"],
                        "SUPPORTED_PROPERTIES": {
                            "PERFORMANCE_HINT": "RW",
                            "WORKLOAD_TYPE": "RW",
                            "NPU_TURBO": "RW",
                            "CACHE_DIR": "RW",
                            "CACHE_MODE": "RW",
                            "NPU_DRIVER_VERSION": "RO",
                            "NPU_MAX_TILES": "RO",
                            "NPU_DEVICE_TOTAL_MEM_SIZE": "RO",
                            "NPU_DEVICE_ALLOC_MEM_SIZE": "RO",
                            "OPTIMIZATION_CAPABILITIES": "RO",
                        },
                    }
                    return props[prop]
                if device == "CPU":
                    props = {
                        "SUPPORTED_PROPERTIES": {
                            "PERFORMANCE_HINT": "RW",
                            "NUM_STREAMS": "RW",
                            "PERFORMANCE_HINT_NUM_REQUESTS": "RW",
                        }
                    }
                    return props[prop]
                raise KeyError(prop)

            def compile_model(self, path: str, device: str, config: dict) -> _ShapedCompiled:
                fname = Path(path).name
                if force_vis70_cpu["enabled"] and fname == "vision_encoder_static_70.onnx" and device == "NPU.0":
                    raise RuntimeError("NPU OOM")
                compile_configs.append((fname, device, dict(config)))
                if "CACHE_DIR" in config:
                    (Path(config["CACHE_DIR"]) / "model.blob").write_bytes(b"B" * 128)
                return _ShapedCompiled(fname)

        class _BatchTokenizer(_FakeTokenizer):
            def __init__(self) -> None:
                super().__init__()
                self.encode_batch_calls = 0

            def encode_batch(self, texts: list[str], add_special_tokens: bool = True) -> list[_FakeEncoding]:
                self.encode_batch_calls += 1
                return [self.encode(t, add_special_tokens=add_special_tokens) for t in texts]

        fake_ov = mock.MagicMock()
        fake_ov.__version__ = "2026.5.0"
        fake_ov.Core.return_value = _ShapedCore()
        batch_tok = _BatchTokenizer()
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = batch_tok

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=True)
            cache_dir = root / "cache"

            img1 = root / "i1.png"
            img2 = root / "i2.png"
            Image.new("RGB", (192, 192), color=(40, 80, 120)).save(img1, format="PNG")
            Image.new("RGB", (192, 192), color=(120, 80, 40)).save(img2, format="PNG")

            wav_22s = root / "clip_22s.wav"
            sr = 16000
            n_samples = sr * 22
            pcm = (0.25 * np.sin(2.0 * math.pi * 440.0 * np.arange(n_samples) / sr) * 32767.0).astype("<i2")
            with wave.open(str(wav_22s), "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(sr)
                w.writeframes(pcm.tobytes())

            with (
                mock.patch.dict(worker.os.environ, {"DIGUP_NPU_TURBO": "1"}),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}),
            ):
                # 1. Verify richer --probe telemetry.
                probe = worker.probe_npu()
                self.assertTrue(probe["available"])
                self.assertEqual(probe["device"], "NPU.0")
                self.assertEqual(probe["npu_driver_version"], "32.0.100.3104")
                self.assertEqual(probe["npu_max_tiles"], 6)
                self.assertEqual(probe["npu_total_mem_bytes"], 8 * 1024**3)
                self.assertEqual(probe["npu_alloc_mem_bytes"], 256 * 1024**2)
                self.assertEqual(probe["optimization_capabilities"], ["INT8", "FP16"])
                self.assertGreaterEqual(probe["probe_ms"], 0.0)

                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False, cache_dir=str(cache_dir))

                # 2. Verify compile properties for text_q32 (DEFAULT + OPTIMIZE_SPEED + NPU_TURBO).
                q32_cfg = compile_configs[0][2]
                self.assertEqual(q32_cfg["PERFORMANCE_HINT"], "LATENCY")
                self.assertEqual(q32_cfg["WORKLOAD_TYPE"], "DEFAULT")
                self.assertEqual(q32_cfg["CACHE_MODE"], "OPTIMIZE_SPEED")
                self.assertEqual(q32_cfg["NPU_TURBO"], "YES")

                # 3. Multi-item embed_texts uses encode_batch + async pipelining + pre-allocated views.
                t_vecs, t_errs = emb.embed_texts(["alpha one", "beta two", "gamma three"])
                self.assertEqual(t_errs, [None, None, None])
                self.assertEqual(batch_tok.encode_batch_calls, 1)
                q32_req = reqs_by_fname["model_text_q32.onnx"]
                self.assertGreaterEqual(q32_req.async_calls, 2)
                self.assertEqual(q32_req.async_calls, q32_req.wait_calls)

                # Long doc uses valid OpenVINO EFFICIENT workload type (never invalid BACKGROUND).
                emb.embed_texts([" ".join(f"w{i}" for i in range(40))])
                d256_cfg = [c for fn, _d, c in compile_configs if fn == "model_text_d256.onnx"][0]
                self.assertEqual(d256_cfg["WORKLOAD_TYPE"], "EFFICIENT")

                # 4. Multi-item embed_images: zero-copy set_tensor + async overlap + cached prompt.
                i_vecs, i_errs = emb.embed_images([str(img1), str(img2)], budget=140)
                self.assertEqual(i_errs, [None, None])
                self.assertTrue(all(v is not None for v in i_vecs))
                self.assertIn(("vision_140", "image_text_140"), emb._zero_copy_bindings)
                self.assertTrue(any(fn == "model_image_140.onnx" and port == "image_features" for fn, port, _ in set_tensor_calls))
                self.assertGreaterEqual(reqs_by_fname["vision_encoder_static_140.onnx"].async_calls, 1)
                self.assertGreater(len(emb._media_prompt_cache), 0)

                # Cross-device fallback (vision_70 on CPU, image_text_70 on NPU.0) skips zero-copy and uses copyto!
                force_vis70_cpu["enabled"] = True
                i70_vecs, i70_errs = emb.embed_images([str(img1)], budget=70)
                force_vis70_cpu["enabled"] = False
                self.assertEqual(i70_errs, [None])
                self.assertNotIn(("vision_70", "image_text_70"), emb._zero_copy_bindings)
                cpu_cfg = [c for fn, dev, c in compile_configs if fn == "vision_encoder_static_70.onnx" and dev == "CPU"][0]
                self.assertEqual(cpu_cfg["PERFORMANCE_HINT"], "LATENCY")
                self.assertEqual(cpu_cfg["NUM_STREAMS"], "1")
                self.assertEqual(cpu_cfg["PERFORMANCE_HINT_NUM_REQUESTS"], 1)

                # 5. Multi-window audio: zero-copy + async window overlap!
                a_vecs, a_errs = emb.embed_audio([str(wav_22s)])
                self.assertEqual(a_errs, [None])
                self.assertIsNotNone(a_vecs[0])
                self.assertIn(("audio_10s", "audio_text_250"), emb._zero_copy_bindings)
                self.assertGreaterEqual(reqs_by_fname["audio_encoder_static_10s_int8.onnx"].async_calls, 2)

                # 6. Verify rich dynamic telemetry in info AND compact timing_ms in serve() replies.
                info = emb.info
                tel = info["telemetry"]
                self.assertIn("text_q32", tel["stages"])
                self.assertEqual(tel["stages"]["text_q32"]["cache_bytes"], 128)
                self.assertGreaterEqual(tel["stages"]["text_q32"]["infer_count"], 3)
                self.assertEqual(tel["stages"]["vision_70"]["cache_status"], "cpu_fallback")
                self.assertGreaterEqual(tel["residency"]["eviction_count"], 2)
                self.assertEqual(tel["residency"]["pinned_stages"], ["text_q32"])
                dh = tel["device_health"]
                self.assertEqual(dh["device"], "NPU.0")
                self.assertEqual(dh["driver_version"], "32.0.100.3104")
                self.assertEqual(dh["npu_alloc_mem_bytes"], 256 * 1024**2)
                self.assertEqual(dh["cpu_fallback_stages"], ["vision_70"])
                self.assertGreaterEqual(dh["requests_total"], 5)
                self.assertIsInstance(dh["rss_bytes"], int)

                # Verify serve() emits compact timing_ms on replies.
                stdin = io.StringIO(
                    json.dumps({"id": 1, "op": "text", "inputs": ["hello"]})
                    + "\n"
                    + json.dumps({"id": 2, "op": "info"})
                    + "\n"
                    + json.dumps({"id": 3, "op": "quit"})
                    + "\n"
                )
                stdout = io.StringIO()
                with (
                    mock.patch.object(worker.sys, "stdin", stdin),
                    mock.patch.object(worker.sys, "stdout", stdout),
                ):
                    self.assertEqual(worker.serve(emb), 0)
                replies = [json.loads(line) for line in stdout.getvalue().splitlines() if line.strip()]
                self.assertIn("timing_ms", replies[1])
                self.assertEqual(set(replies[1]["timing_ms"].keys()), {"total_ms", "preprocess_ms", "compile_ms", "infer_ms"})
                self.assertIn("telemetry", replies[2]["info"])
                emb.close()

    def test_zero_copy_partial_eviction_restores_original_tensor_before_cpu_fallback(self) -> None:
        """Regression test: embed_images (zero-copy) -> text_d256 partial eviction -> vision_140 CPU fallback."""
        class _Tensor:
            def __init__(self, shape: tuple[int, ...], dtype: Any) -> None:
                self.data = np.zeros(shape, dtype=dtype)

        reqs: dict[str, Any] = {}
        orig_img_feat_tensor: dict[str, _Tensor] = {}

        class _Req:
            def __init__(self, fname: str) -> None:
                self.fname = fname
                self.tensors: dict[Any, _Tensor] = {}
                if fname == "model_text_q32.onnx":
                    self.tensors["input_ids"] = _Tensor((1, worker.QUERY_LEN), np.int64)
                    self.tensors["attention_mask"] = _Tensor((1, worker.QUERY_LEN), np.int64)
                    self.tensors["sentence_embedding"] = _Tensor((1, worker.DIM), np.float32)
                elif fname == "model_text_d256.onnx":
                    self.tensors["input_ids"] = _Tensor((1, worker.DOC_LEN), np.int64)
                    self.tensors["attention_mask"] = _Tensor((1, worker.DOC_LEN), np.int64)
                    self.tensors["sentence_embedding"] = _Tensor((1, worker.DIM), np.float32)
                elif fname == "vision_encoder_static_140.onnx":
                    self.tensors["pixel_values"] = _Tensor((1, 140 * 9, 768), np.float32)
                    self.tensors["pixel_position_ids"] = _Tensor((1, 140 * 9, 2), np.int64)
                    self.tensors[0] = _Tensor((1, 140, 256), np.float32)
                elif fname == "model_image_140.onnx":
                    self.tensors["input_ids"] = _Tensor((1, worker.IMAGE_LEN[140]), np.int64)
                    self.tensors["attention_mask"] = _Tensor((1, worker.IMAGE_LEN[140]), np.int64)
                    feat_t = _Tensor((1, 140, 256), np.float32)
                    self.tensors["image_features"] = feat_t
                    orig_img_feat_tensor["tensor"] = feat_t
                    self.tensors["sentence_embedding"] = _Tensor((1, worker.DIM), np.float32)

            def get_tensor(self, port: Any) -> _Tensor:
                return self.tensors[port]

            def set_tensor(self, port: Any, tensor: _Tensor) -> None:
                self.tensors[port] = tensor

            def infer(self, inputs: Any = None) -> None:
                assert inputs is None
                if self.fname == "vision_encoder_static_140.onnx":
                    # Encode image brightness (0.0 for black, 1.0 for white) into active patches mean.
                    pos = self.tensors["pixel_position_ids"].data[0]
                    valid = (pos >= 0).all(axis=-1)
                    brightness = float(np.mean(self.tensors["pixel_values"].data[0][valid]))
                    self.tensors[0].data.fill(brightness)
                elif self.fname == "model_image_140.onnx":
                    # Read strictly from the currently bound `image_features` tensor!
                    val = float(np.mean(self.tensors["image_features"].data))
                    out = self.tensors["sentence_embedding"].data
                    out.fill(0.0)
                    out[0, 0] = 1.0 - val
                    out[0, 1] = val
                else:
                    out = self.tensors["sentence_embedding"].data
                    out.fill(0.0)
                    out[0, 2] = 1.0

        class _Compiled:
            def __init__(self, fname: str) -> None:
                self.fname = fname

            def create_infer_request(self) -> _Req:
                r = _Req(self.fname)
                reqs[self.fname] = r
                return r

            def output(self, key: Any) -> Any:
                return key

        force_vis140_cpu = {"enabled": False}

        class _Core:
            available_devices = ["CPU", "NPU"]

            def compile_model(self, path: str, device: str, _config: dict) -> _Compiled:
                fname = Path(path).name
                if force_vis140_cpu["enabled"] and fname == "vision_encoder_static_140.onnx" and device == "NPU":
                    raise RuntimeError("NPU out of memory on reload")
                return _Compiled(fname)

        fake_ov = mock.MagicMock()
        fake_ov.Core.return_value = _Core()
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=True)
            black_png = root / "black.png"
            white_png = root / "white.png"
            Image.new("RGB", (96, 96), color=(0, 0, 0)).save(black_png, format="PNG")
            Image.new("RGB", (96, 96), color=(255, 255, 255)).save(white_png, format="PNG")

            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False)

                # Step 1: embed_images on NPU binds vision_140 -> image_text_140 zero-copy.
                v1, e1 = emb.embed_images([str(black_png), str(white_png)], budget=140)
                self.assertEqual(e1, [None, None])
                self.assertAlmostEqual(float(v1[0][0]), 1.0, places=5)
                self.assertAlmostEqual(float(v1[1][1]), 1.0, places=5)
                self.assertIn(("vision_140", "image_text_140"), emb._zero_copy_bindings)
                img_txt_req = reqs["model_image_140.onnx"]
                evicted_vis_tensor = reqs["vision_encoder_static_140.onnx"].get_tensor(0)
                self.assertIs(img_txt_req.get_tensor("image_features"), evicted_vis_tensor)

                # Step 2: Long doc triggers text_d256 -> partial eviction evicts ONLY vision_140 while
                # image_text_140 stays resident; image_text_140 must immediately restore its original tensor!
                _, e_doc = emb.embed_texts([" ".join(f"w{i}" for i in range(40))])
                self.assertEqual(e_doc, [None])
                self.assertNotIn("vision_140", emb._stages)
                self.assertIn("image_text_140", emb._stages)
                self.assertNotIn(("vision_140", "image_text_140"), emb._zero_copy_bindings)
                self.assertIs(img_txt_req.get_tensor("image_features"), orig_img_feat_tensor["tensor"])
                self.assertIsNot(img_txt_req.get_tensor("image_features"), evicted_vis_tensor)

                # Step 3: Reload vision_140 with CPU fallback while image_text_140 stays on NPU (zero_copy=False).
                # np.copyto into txt_views["image_features"] MUST feed the live tensor read by txt_req.infer()!
                force_vis140_cpu["enabled"] = True
                v2, e2 = emb.embed_images([str(black_png), str(white_png)], budget=140)
                self.assertEqual(e2, [None, None])
                self.assertEqual(emb._stage_devices["vision_140"], "CPU")
                self.assertEqual(emb._stage_devices["image_text_140"], "NPU")
                self.assertNotIn(("vision_140", "image_text_140"), emb._zero_copy_bindings)
                # Black -> [1, 0], White -> [0, 1] (NOT stale identical [0, 1] from evicted tensor!).
                self.assertAlmostEqual(float(v2[0][0]), 1.0, places=5)
                self.assertAlmostEqual(float(v2[0][1]), 0.0, places=5)
                self.assertAlmostEqual(float(v2[1][0]), 0.0, places=5)
                self.assertAlmostEqual(float(v2[1][1]), 1.0, places=5)
                emb.close()

    def test_device_selection_precedence_intel_gpu_vendor_filter_and_discrete_preference(self) -> None:
        from enum import Enum

        class _OvDevType(Enum):
            INTEGRATED = 0
            DISCRETE = 1

        # Predicates handle case/whitespace and numbered variants.
        self.assertTrue(worker._is_npu_device("NPU"))
        self.assertTrue(worker._is_npu_device("npu.0"))
        self.assertFalse(worker._is_npu_device("GPU.0"))
        self.assertTrue(worker._is_gpu_device("GPU"))
        self.assertTrue(worker._is_gpu_device("gpu.1"))
        self.assertFalse(worker._is_gpu_device("NPU"))
        self.assertTrue(worker._is_cpu_device("CPU.0"))

        # Precedence: --device > DIGUP_OPENVINO_DEVICE > DIGUP_NPU_OPENVINO_DEVICE > "NPU".
        with mock.patch.dict(
            worker.os.environ,
            {"DIGUP_OPENVINO_DEVICE": "GPU", "DIGUP_NPU_OPENVINO_DEVICE": "CPU"},
            clear=False,
        ):
            self.assertEqual(worker._resolve_requested_device("GPU.1"), "GPU.1")
            self.assertEqual(worker._resolve_requested_device(None), "GPU")
            self.assertEqual(worker._resolve_requested_device("  "), "GPU")
        with mock.patch.dict(
            worker.os.environ,
            {"DIGUP_OPENVINO_DEVICE": "", "DIGUP_NPU_OPENVINO_DEVICE": "GPU.0"},
            clear=False,
        ):
            self.assertEqual(worker._resolve_requested_device(None), "GPU.0")
        with mock.patch.dict(
            worker.os.environ,
            {"DIGUP_OPENVINO_DEVICE": "", "DIGUP_NPU_OPENVINO_DEVICE": ""},
            clear=False,
        ):
            self.assertEqual(worker._resolve_requested_device(None), "NPU")

        # parse_args accepts --device.
        parsed = worker.parse_args(["--probe", "--device", "AUTO"])
        self.assertTrue(parsed.probe)
        self.assertEqual(parsed.device, "AUTO")

        # Intel GPU resolution: rejects non-Intel/software ICDs, prefers DISCRETE over INTEGRATED, then max VRAM.
        class _MultiGPUCore:
            def __init__(self, props_map: dict[str, dict[str, Any]]) -> None:
                self._props = props_map

            def get_property(self, dev: str, prop: str) -> Any:
                return self._props[dev][prop]

        core = _MultiGPUCore(
            {
                "GPU.0": {
                    "FULL_DEVICE_NAME": "NVIDIA GeForce RTX 4090",
                    "DEVICE_ARCHITECTURE": "0x10de",
                    "DEVICE_TYPE": _OvDevType.DISCRETE,
                    "GPU_DEVICE_TOTAL_MEM_SIZE": 24 * 1024**3,
                    "SUPPORTED_PROPERTIES": {"DEVICE_TYPE": "RO", "GPU_DEVICE_TOTAL_MEM_SIZE": "RO"},
                },
                "GPU.1": {
                    "FULL_DEVICE_NAME": "Intel(R) Iris(R) Xe Graphics (iGPU)",
                    "DEVICE_ARCHITECTURE": "12.70.4",
                    "DEVICE_TYPE": _OvDevType.INTEGRATED,
                    "GPU_DEVICE_TOTAL_MEM_SIZE": 8 * 1024**3,
                    "SUPPORTED_PROPERTIES": {"DEVICE_TYPE": "RO", "GPU_DEVICE_TOTAL_MEM_SIZE": "RO"},
                },
                "GPU.2": {
                    "FULL_DEVICE_NAME": "Intel(R) Arc(TM) A380 Graphics (dGPU)",
                    "DEVICE_ARCHITECTURE": "12.55.8",
                    "DEVICE_TYPE": _OvDevType.DISCRETE,
                    "GPU_DEVICE_TOTAL_MEM_SIZE": 6 * 1024**3,
                    "SUPPORTED_PROPERTIES": {"DEVICE_TYPE": "RO", "GPU_DEVICE_TOTAL_MEM_SIZE": "RO"},
                },
                "GPU.3": {
                    "FULL_DEVICE_NAME": "GPU Device 3",
                    "DEVICE_ARCHITECTURE": "GPU: vendor=0x8086 arch=v20.4.0",
                    "DEVICE_TYPE": "DISCRETE",
                    "GPU_DEVICE_TOTAL_MEM_SIZE": 12 * 1024**3,
                    "SUPPORTED_PROPERTIES": {"DEVICE_TYPE": "RO", "GPU_DEVICE_TOTAL_MEM_SIZE": "RO"},
                },
                "GPU.4": {
                    "FULL_DEVICE_NAME": "AMD Radeon RX 7900 XTX",
                    "DEVICE_ARCHITECTURE": "0x1002",
                    "DEVICE_TYPE": "DISCRETE",
                    "GPU_DEVICE_TOTAL_MEM_SIZE": 24 * 1024**3,
                    "SUPPORTED_PROPERTIES": {"DEVICE_TYPE": "RO", "GPU_DEVICE_TOTAL_MEM_SIZE": "RO"},
                },
                "GPU.5": {
                    "FULL_DEVICE_NAME": "Microsoft Basic Render Driver",
                    "DEVICE_ARCHITECTURE": "0x1414",
                    "SUPPORTED_PROPERTIES": {},
                },
                "GPU.6": {
                    "FULL_DEVICE_NAME": "llvmpipe (LLVM 18.0)",
                    "DEVICE_ARCHITECTURE": "sw",
                    "SUPPORTED_PROPERTIES": {},
                },
            }
        )
        all_devs = ["CPU", "GPU.0", "GPU.1", "GPU.2", "GPU.3", "GPU.4", "GPU.5", "GPU.6"]
        # GPU.3 (Intel via 0x8086, DISCRETE, 12 GiB) beats GPU.2 (dGPU 6 GiB), GPU.1 (iGPU 8 GiB), and skips NVIDIA/AMD/SW.
        self.assertEqual(worker._resolve_intel_gpu_device(core, all_devs, "GPU"), "GPU.3")
        # Explicit numbered GPU honors GPU.1 (Intel iGPU) and rejects GPU.0 (NVIDIA) / GPU.4 (AMD) / GPU.5 (Basic).
        self.assertEqual(worker._resolve_intel_gpu_device(core, all_devs, "GPU.1"), "GPU.1")
        self.assertIsNone(worker._resolve_intel_gpu_device(core, all_devs, "GPU.0"))
        self.assertIsNone(worker._resolve_intel_gpu_device(core, all_devs, "GPU.4"))
        self.assertIsNone(worker._resolve_intel_gpu_device(core, all_devs, "GPU.5"))
        self.assertIsNone(worker._resolve_intel_gpu_device(core, all_devs, "GPU.6"))
        # Only non-Intel GPUs -> None.
        self.assertIsNone(worker._resolve_intel_gpu_device(core, ["CPU", "GPU.0", "GPU.4", "GPU.5"], "GPU"))

    def test_dual_probe_npu_gpu_auto_and_cli_exit_codes(self) -> None:
        class _DualCore:
            def __init__(self, devices: list[str], props: dict[str, dict[str, Any]]) -> None:
                self.available_devices = devices
                self._props = props

            def get_property(self, dev: str, prop: str) -> Any:
                return self._props[dev][prop]

        props_all = {
            "NPU.0": {
                "FULL_DEVICE_NAME": "Intel(R) AI Boost",
                "DEVICE_ARCHITECTURE": "4000",
                "NPU_DRIVER_VERSION": "32.0.100.3200",
                "NPU_MAX_TILES": 6,
                "NPU_DEVICE_TOTAL_MEM_SIZE": 8 * 1024**3,
                "NPU_DEVICE_ALLOC_MEM_SIZE": 128 * 1024**2,
                "OPTIMIZATION_CAPABILITIES": ["INT8", "FP16"],
                "SUPPORTED_PROPERTIES": {
                    "NPU_DRIVER_VERSION": "RO",
                    "NPU_MAX_TILES": "RO",
                    "NPU_DEVICE_TOTAL_MEM_SIZE": "RO",
                    "NPU_DEVICE_ALLOC_MEM_SIZE": "RO",
                    "OPTIMIZATION_CAPABILITIES": "RO",
                },
            },
            "GPU.0": {
                "FULL_DEVICE_NAME": "Intel(R) Arc(TM) Graphics (iGPU)",
                "DEVICE_ARCHITECTURE": "12.70.4",
                "DEVICE_TYPE": "INTEGRATED",
                "GPU_DEVICE_TOTAL_MEM_SIZE": 8 * 1024**3,
                "OPTIMIZATION_CAPABILITIES": ["FP32", "FP16", "INT8"],
                "SUPPORTED_PROPERTIES": {
                    "DEVICE_TYPE": "RO",
                    "GPU_DEVICE_TOTAL_MEM_SIZE": "RO",
                    "OPTIMIZATION_CAPABILITIES": "RO",
                },
            },
            "GPU.1": {
                "FULL_DEVICE_NAME": "Intel(R) Arc(TM) B580 Graphics (dGPU)",
                "DEVICE_ARCHITECTURE": "20.4.0",
                "DEVICE_TYPE": "DISCRETE",
                "GPU_DEVICE_TOTAL_MEM_SIZE": 12 * 1024**3,
                "OPTIMIZATION_CAPABILITIES": ["FP32", "FP16", "INT8"],
                "SUPPORTED_PROPERTIES": {
                    "DEVICE_TYPE": "RO",
                    "GPU_DEVICE_TOTAL_MEM_SIZE": "RO",
                    "OPTIMIZATION_CAPABILITIES": "RO",
                },
            },
            "GPU.2": {
                "FULL_DEVICE_NAME": "NVIDIA GeForce RTX 4070",
                "DEVICE_ARCHITECTURE": "0x10de",
                "DEVICE_TYPE": "DISCRETE",
                "GPU_DEVICE_TOTAL_MEM_SIZE": 12 * 1024**3,
                "SUPPORTED_PROPERTIES": {},
            },
        }

        fake_ov = mock.MagicMock()
        fake_ov.__version__ = "2026.5.0"
        fake_tok = mock.MagicMock()

        prev_handlers = {
            sig: signal.getsignal(sig)
            for sig in (getattr(signal, "SIGTERM", None), getattr(signal, "SIGINT", None))
            if sig is not None
        }
        try:
            with (
                mock.patch.dict(worker.os.environ, {"DIGUP_OPENVINO_DEVICE": "", "DIGUP_NPU_OPENVINO_DEVICE": ""}),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok}),
            ):
                # 1. Both NPU and Intel GPUs present -> default probe reports both, selects dGPU GPU.1 for GPU fields.
                fake_ov.Core.return_value = _DualCore(["CPU", "GPU.0", "GPU.1", "GPU.2", "NPU.0"], props_all)
                res = worker.probe_npu()
                self.assertTrue(res["available"])
                self.assertTrue(res["npu_available"])
                self.assertTrue(res["gpu_available"])
                self.assertEqual(res["device"], "NPU.0")
                self.assertEqual(res["gpu_device"], "GPU.1")
                self.assertEqual(res["gpu_name"], "Intel(R) Arc(TM) B580 Graphics (dGPU)")
                self.assertEqual(res["gpu_arch"], "20.4.0")
                self.assertEqual(res["gpu_type"], "DISCRETE")
                self.assertEqual(res["gpu_total_mem_bytes"], 12 * 1024**3)
                self.assertIsNone(res["gpu_error"])
                self.assertIsNone(res["error"])

                # 2. Intel GPU only (no NPU): default NPU probe available=False (rc=1), GPU/AUTO probe available=True (rc=0).
                fake_ov.Core.return_value = _DualCore(["CPU", "GPU.0", "GPU.2"], props_all)
                buf_npu = io.StringIO()
                with mock.patch.object(worker.sys, "stdout", buf_npu):
                    self.assertEqual(worker.main(["--probe"]), 1)
                j_npu = json.loads(buf_npu.getvalue())
                self.assertFalse(j_npu["available"])
                self.assertFalse(j_npu["npu_available"])
                self.assertTrue(j_npu["gpu_available"])
                self.assertEqual(j_npu["gpu_device"], "GPU.0")
                self.assertEqual(j_npu["gpu_type"], "INTEGRATED")

                buf_auto = io.StringIO()
                with mock.patch.object(worker.sys, "stdout", buf_auto):
                    self.assertEqual(worker.main(["--probe", "--device", "AUTO"]), 0)
                j_auto = json.loads(buf_auto.getvalue())
                self.assertTrue(j_auto["available"])
                self.assertFalse(j_auto["npu_available"])
                self.assertTrue(j_auto["gpu_available"])
                self.assertEqual(j_auto["device"], "GPU.0")

                buf_gpu = io.StringIO()
                with mock.patch.object(worker.sys, "stdout", buf_gpu):
                    self.assertEqual(worker.main(["--probe", "--device", "GPU"]), 0)
                j_gpu = json.loads(buf_gpu.getvalue())
                self.assertTrue(j_gpu["available"])
                self.assertEqual(j_gpu["device"], "GPU.0")

                # 3. Only NVIDIA GPU (non-Intel) -> GPU & AUTO probes report available=False with actionable gpu_error.
                fake_ov.Core.return_value = _DualCore(["CPU", "GPU.2"], props_all)
                res_nv = worker.probe_npu(device="AUTO")
                self.assertFalse(res_nv["available"])
                self.assertFalse(res_nv["npu_available"])
                self.assertFalse(res_nv["gpu_available"])
                self.assertIsNone(res_nv["gpu_device"])
                self.assertIn("non-Intel GPU skipped", res_nv["gpu_error"] or "")

                # 4. NPU only -> --device GPU probe returns available=False (rc=1) while npu_available=True.
                fake_ov.Core.return_value = _DualCore(["CPU", "NPU.0"], props_all)
                buf_no_gpu = io.StringIO()
                with mock.patch.object(worker.sys, "stdout", buf_no_gpu):
                    self.assertEqual(worker.main(["--probe", "--device", "GPU"]), 1)
                j_no_gpu = json.loads(buf_no_gpu.getvalue())
                self.assertFalse(j_no_gpu["available"])
                self.assertTrue(j_no_gpu["npu_available"])
                self.assertFalse(j_no_gpu["gpu_available"])
                self.assertIn("no Intel GPU", j_no_gpu["error"] or "")
        finally:
            for sig, h in prev_handlers.items():
                signal.signal(sig, h)

    def test_probe_bounds_stalled_gpu_and_queries_gpu_properties_once(self) -> None:
        import threading
        import time

        release = threading.Event()
        query_counts: dict[tuple[str, str], int] = {}

        class _SinglePassCore:
            available_devices = ["CPU", "GPU", "NPU"]

            def get_property(self, dev: str, prop: str) -> Any:
                query_counts[(dev, prop)] = query_counts.get((dev, prop), 0) + 1
                if dev == "NPU":
                    return {
                        "FULL_DEVICE_NAME": "Intel(R) AI Boost",
                        "DEVICE_ARCHITECTURE": "4000",
                        "SUPPORTED_PROPERTIES": {},
                    }[prop]
                if dev == "GPU":
                    return {
                        "FULL_DEVICE_NAME": "Intel(R) Arc(TM) 140V GPU",
                        "DEVICE_ARCHITECTURE": "20.4.0",
                        "DEVICE_TYPE": "INTEGRATED",
                        "GPU_DEVICE_TOTAL_MEM_SIZE": 16 * 1024**3,
                        "OPTIMIZATION_CAPABILITIES": ["FP32", "FP16"],
                        "SUPPORTED_PROPERTIES": {
                            "DEVICE_TYPE": "RO",
                            "GPU_DEVICE_TOTAL_MEM_SIZE": "RO",
                            "OPTIMIZATION_CAPABILITIES": "RO",
                        },
                    }[prop]
                raise KeyError(prop)

        class _StalledGPUCore:
            available_devices = ["CPU", "GPU", "NPU"]

            def get_property(self, dev: str, prop: str) -> Any:
                if dev == "NPU":
                    return {
                        "FULL_DEVICE_NAME": "Intel(R) AI Boost",
                        "DEVICE_ARCHITECTURE": "4000",
                        "SUPPORTED_PROPERTIES": {},
                    }[prop]
                if dev == "GPU":
                    release.wait(timeout=5.0)
                    return "Intel(R) Arc(TM) 140V GPU"
                raise KeyError(prop)

        fake_ov = mock.MagicMock()
        fake_ov.__version__ = "2026.5.0"
        fake_tok = mock.MagicMock()
        try:
            with (
                mock.patch.dict(worker.os.environ, {"DIGUP_OPENVINO_DEVICE": "", "DIGUP_GPU_PROBE_TIMEOUT": "0.15"}),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok}),
            ):
                fake_ov.Core.return_value = _SinglePassCore()
                res_fast = worker.probe_npu(device="AUTO")
                self.assertTrue(res_fast["available"])
                self.assertTrue(res_fast["npu_available"])
                self.assertTrue(res_fast["gpu_available"])
                # Each GPU property must be queried once (no duplicate lookup after _inspect_intel_gpu_device).
                self.assertEqual(query_counts[("GPU", "FULL_DEVICE_NAME")], 1)
                self.assertEqual(query_counts[("GPU", "SUPPORTED_PROPERTIES")], 1)

                fake_ov.Core.return_value = _StalledGPUCore()
                t0 = time.perf_counter()
                res_stalled = worker.probe_npu(device="AUTO")
                elapsed = time.perf_counter() - t0
                self.assertLess(elapsed, 2.0)
                self.assertTrue(res_stalled["available"])
                self.assertTrue(res_stalled["npu_available"])
                self.assertEqual(res_stalled["device"], "NPU")
                self.assertFalse(res_stalled["gpu_available"])
                self.assertIn("timed out", res_stalled["gpu_error"] or "")
        finally:
            release.set()

    def test_openvino_gpu_compile_config_fp32_hint_ro_mutability_and_device_health(self) -> None:
        from enum import Enum

        class _Mut(Enum):
            RO = 0
            RW = 1

        compile_log: list[tuple[str, str, dict[str, Any]]] = []

        class _GpuCore:
            def __init__(self, devices: list[str], props: dict[str, dict[str, Any]]) -> None:
                self.available_devices = devices
                self._props = props

            def get_property(self, dev: str, prop: str) -> Any:
                return self._props[dev][prop]

            def compile_model(self, path: str, device: str, config: dict[str, Any]) -> Any:
                compile_log.append((Path(path).name, device, dict(config)))
                req = mock.MagicMock()
                v = np.zeros((1, worker.DIM), dtype=np.float32)
                v[0, 0] = 1.0
                req.get_tensor.return_value = mock.MagicMock(data=v)
                comp = mock.MagicMock()
                comp.create_infer_request.return_value = req
                return comp

        gpu_props = {
            "GPU.0": {
                "FULL_DEVICE_NAME": "Intel(R) Iris(R) Xe Graphics (iGPU)",
                "DEVICE_ARCHITECTURE": "12.70.4",
                "DEVICE_TYPE": "INTEGRATED",
                "GPU_DEVICE_TOTAL_MEM_SIZE": 8 * 1024**3,
                "SUPPORTED_PROPERTIES": {
                    "PERFORMANCE_HINT": "RW",
                    "INFERENCE_PRECISION_HINT": "RW",
                    "WORKLOAD_TYPE": "RW",
                    "NPU_TURBO": "RW",
                    "CACHE_DIR": "RW",
                    "CACHE_MODE": "RW",
                    "DEVICE_TYPE": "RO",
                    "GPU_DEVICE_TOTAL_MEM_SIZE": "RO",
                },
            },
            "GPU.1": {
                "FULL_DEVICE_NAME": "Intel(R) Arc(TM) A770 Graphics (dGPU)",
                "DEVICE_ARCHITECTURE": "12.55.8",
                "DEVICE_TYPE": "DISCRETE",
                "GPU_DEVICE_TOTAL_MEM_SIZE": 16 * 1024**3,
                "SUPPORTED_PROPERTIES": {
                    "PERFORMANCE_HINT": _Mut.RW,
                    "INFERENCE_PRECISION_HINT": _Mut.RW,
                    "WORKLOAD_TYPE": _Mut.RW,
                    "NPU_TURBO": _Mut.RW,
                    "CACHE_DIR": _Mut.RW,
                    "CACHE_MODE": _Mut.RW,
                    "DEVICE_TYPE": _Mut.RO,
                    "GPU_DEVICE_TOTAL_MEM_SIZE": _Mut.RO,
                },
            },
            "GPU.2": {
                "FULL_DEVICE_NAME": "NVIDIA GeForce RTX 4090",
                "DEVICE_ARCHITECTURE": "0x10de",
                "DEVICE_TYPE": "DISCRETE",
                "GPU_DEVICE_TOTAL_MEM_SIZE": 24 * 1024**3,
                "SUPPORTED_PROPERTIES": {},
            },
        }

        fake_ov = mock.MagicMock()
        fake_ov.__version__ = "2026.5.0"
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=False)
            cache_dir = root / "cache"

            # 1. Default GPU precision is f32; WORKLOAD_TYPE & NPU_TURBO are strictly gated to NPU only!
            fake_ov.Core.return_value = _GpuCore(["CPU", "GPU.0", "GPU.1", "GPU.2"], gpu_props)
            with (
                mock.patch.dict(
                    worker.os.environ,
                    {"DIGUP_NPU_TURBO": "1", "DIGUP_OV_GPU_PRECISION": "", "DIGUP_OPENVINO_CACHE_MODE": "OPTIMIZE_SIZE"},
                ),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}),
            ):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=True, cache_dir=str(cache_dir), device="GPU")
                self.assertEqual(emb.device, "GPU.1")
                cfg = compile_log[-1][2]
                self.assertEqual(cfg["PERFORMANCE_HINT"], "LATENCY")
                self.assertEqual(cfg["INFERENCE_PRECISION_HINT"], "f32")
                self.assertEqual(cfg["CACHE_MODE"], "OPTIMIZE_SIZE")
                self.assertNotIn("WORKLOAD_TYPE", cfg)
                self.assertNotIn("NPU_TURBO", cfg)

                # Verify GPU metadata in device_health.
                dh = emb.info["telemetry"]["device_health"]
                self.assertEqual(dh["device"], "GPU.1")
                self.assertEqual(dh["device_name"], "Intel(R) Arc(TM) A770 Graphics (dGPU)")
                self.assertEqual(dh["device_type"], "DISCRETE")
                self.assertEqual(dh["gpu_total_mem_bytes"], 16 * 1024**3)
                emb.close()

            # 2. DIGUP_OV_GPU_PRECISION overrides INFERENCE_PRECISION_HINT; AUTO selects Intel GPU when NPU absent.
            with (
                mock.patch.dict(worker.os.environ, {"DIGUP_OV_GPU_PRECISION": "bf16", "DIGUP_OPENVINO_CACHE_MODE": ""}),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}),
            ):
                emb_auto = worker.OpenVINONPUEmbedder(str(model_dir), text_only=True, device="AUTO")
                self.assertEqual(emb_auto.device, "GPU.1")
                self.assertEqual(compile_log[-1][2]["INFERENCE_PRECISION_HINT"], "bf16")
                emb_auto.close()

            # 3. Bug #10: RO properties in SUPPORTED_PROPERTIES are NEVER written into compile config.
            ro_props = {
                "NPU.0": {
                    "FULL_DEVICE_NAME": "Intel(R) AI Boost",
                    "DEVICE_ARCHITECTURE": "4000",
                    "SUPPORTED_PROPERTIES": {
                        "PERFORMANCE_HINT": "RO",
                        "WORKLOAD_TYPE": _Mut.RO,
                        "NPU_TURBO": "RO",
                        "CACHE_DIR": "RO",
                        "CACHE_MODE": "RO",
                    },
                },
                "GPU.0": {
                    "FULL_DEVICE_NAME": "Intel(R) Arc(TM) Graphics",
                    "DEVICE_ARCHITECTURE": "12.70.4",
                    "SUPPORTED_PROPERTIES": {
                        "PERFORMANCE_HINT": "RO",
                        "INFERENCE_PRECISION_HINT": _Mut.RO,
                        "CACHE_DIR": "RO",
                        "CACHE_MODE": "RO",
                    },
                },
            }
            fake_ov.Core.return_value = _GpuCore(["CPU", "NPU.0", "GPU.0"], ro_props)
            with (
                mock.patch.dict(worker.os.environ, {"DIGUP_NPU_TURBO": "1"}),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}),
            ):
                emb_ro_npu = worker.OpenVINONPUEmbedder(
                    str(model_dir), text_only=True, cache_dir=str(cache_dir), device="NPU"
                )
                self.assertEqual(compile_log[-1][2], {})
                emb_ro_npu.close()

                emb_ro_gpu = worker.OpenVINONPUEmbedder(
                    str(model_dir), text_only=True, cache_dir=str(cache_dir), device="GPU"
                )
                self.assertEqual(compile_log[-1][2], {})
                emb_ro_gpu.close()

    def test_npu_workload_type_valid_enum_and_compile_option_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            model_dir = Path(tmp) / "models"
            cache_dir = Path(tmp) / "cache"
            model_dir.mkdir()
            for fname in worker.REQUIRED_TEXT_FILES + worker.REQUIRED_MULTIMODAL_FILES:
                (model_dir / fname).write_bytes(b"x")

            class _RejectFirstHintCore:
                def __init__(self) -> None:
                    self.available_devices = ["CPU", "NPU"]
                    self.compile_calls: list[tuple[str, dict[str, Any]]] = []

                def get_property(self, device: str, prop: str) -> Any:
                    if prop == "FULL_DEVICE_NAME":
                        return "Intel(R) AI Boost"
                    if prop == "DEVICE_ARCHITECTURE":
                        return "4000"
                    if prop == "SUPPORTED_PROPERTIES":
                        return {
                            "PERFORMANCE_HINT": "RW",
                            "WORKLOAD_TYPE": "RW",
                            "NPU_TURBO": "RW",
                            "CACHE_DIR": "RW",
                            "CACHE_MODE": "RW",
                        }
                    raise KeyError(prop)

                def compile_model(self, path: str, device: str, config: dict[str, Any] | None = None) -> Any:
                    cfg = dict(config or {})
                    self.compile_calls.append((Path(path).name, cfg))
                    # Simulate real OpenVINO rejecting an unsupported WORKLOAD_TYPE or hint option.
                    if "WORKLOAD_TYPE" in cfg and cfg["WORKLOAD_TYPE"] not in ("DEFAULT", "EFFICIENT"):
                        raise RuntimeError("Failed to parse 'WORKLOAD_TYPE' option : Unsupported workload type")
                    if Path(path).name == "model_text_d256.onnx" and "WORKLOAD_TYPE" in cfg:
                        raise RuntimeError(
                            "Failed to parse 'WORKLOAD_TYPE' option : Exception from runtime/properties.hpp:847: "
                            "Unsupported workload type: efficient"
                        )
                    out_vec = np.ones((1, worker.DIM), dtype=np.float32)

                    class _Req:
                        def infer(self, _inputs: Any = None) -> dict[Any, Any]:
                            return {0: out_vec}

                        def start_async(self, _inputs: Any = None) -> None:
                            pass

                        def wait(self) -> None:
                            pass

                        def get_output_tensor(self, _idx: int = 0) -> Any:
                            return mock.MagicMock(data=out_vec)

                        def get_tensor(self, _key: Any) -> Any:
                            return mock.MagicMock(data=out_vec)

                    class _Compiled:
                        def output(self, idx: int = 0) -> int:
                            return idx

                        def create_infer_request(self) -> _Req:
                            return _Req()

                    return _Compiled()

            core = _RejectFirstHintCore()
            fake_ov = mock.MagicMock()
            fake_ov.__version__ = "2026.5.0"
            fake_ov.Core.return_value = core
            fake_tok_mod = mock.MagicMock()
            fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

            with (
                mock.patch.dict(worker.os.environ, {"DIGUP_NPU_WORKLOAD": "invalid_mode"}),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}),
            ):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False, cache_dir=str(cache_dir))
                # First compile (text_q32) uses DEFAULT.
                self.assertEqual(core.compile_calls[0][1]["WORKLOAD_TYPE"], "DEFAULT")
                # Loading text_d256 attempts EFFICIENT, hits RuntimeError, and retries cleanly with CACHE_DIR kept.
                vecs, errs = emb.embed_texts([" ".join(f"tok{i}" for i in range(40))])
                self.assertEqual(errs, [None])
                self.assertIsNotNone(vecs[0])
                d256_calls = [cfg for fn, cfg in core.compile_calls if fn == "model_text_d256.onnx"]
                self.assertEqual(len(d256_calls), 2)
                self.assertEqual(d256_calls[0]["WORKLOAD_TYPE"], "EFFICIENT")
                self.assertNotIn("WORKLOAD_TYPE", d256_calls[1])
                self.assertIn("CACHE_DIR", d256_calls[1])
                emb.close()

            # Explicit DIGUP_NPU_WORKLOAD=DEFAULT overrides non-interactive EFFICIENT.
            with (
                mock.patch.dict(worker.os.environ, {"DIGUP_NPU_WORKLOAD": "default"}),
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}),
            ):
                emb2 = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False, cache_dir=str(cache_dir))
                cfg_d256 = emb2._build_compile_config("text_d256", "NPU", None)
                self.assertEqual(cfg_d256["WORKLOAD_TYPE"], "DEFAULT")
                emb2.close()

    def test_sliding_window_prefix_preserving_text_pooling_and_async_overlap(self) -> None:
        self.assertEqual(worker.TEXT_MAX_TOKENS, 2048)
        self.assertEqual(worker.TEXT_MAX_WINDOWS, 8)

        # Deterministic word-to-ID tokenizer so every token has a unique, identifiable ID regardless of position.
        class _VocabTokenizer(_FakeTokenizer):
            def __init__(self) -> None:
                super().__init__()
                self._vocab: dict[str, int] = {}

            def _id_for(self, word: str) -> int:
                tid = self._vocab.get(word)
                if tid is None:
                    tid = 1000 + len(self._vocab)
                    self._vocab[word] = tid
                return tid

            def encode(self, text: str, add_special_tokens: bool = True) -> _FakeEncoding:
                ids = [self._id_for(w) for w in text.split()]
                if add_special_tokens:
                    ids = [2] + ids + [1]
                return _FakeEncoding(ids)

            def encode_batch(self, texts: list[str], add_special_tokens: bool = True) -> list[_FakeEncoding]:
                return [self.encode(t, add_special_tokens=add_special_tokens) for t in texts]

        class _Tensor:
            def __init__(self, shape: tuple[int, ...], dtype: Any) -> None:
                self.data = np.zeros(shape, dtype=dtype)

        tok = _VocabTokenizer()
        recorded_windows: list[tuple[str, list[int], int]] = []
        fail_token_id: dict[str, int | None] = {"value": None}

        class _WindowReq:
            def __init__(self, fname: str) -> None:
                self.fname = fname
                seq_len = worker.QUERY_LEN if fname == "model_text_q32.onnx" else worker.DOC_LEN
                self.tensors: dict[Any, _Tensor] = {
                    "input_ids": _Tensor((1, seq_len), np.int64),
                    "attention_mask": _Tensor((1, seq_len), np.int64),
                    "sentence_embedding": _Tensor((1, worker.DIM), np.float32),
                }
                self.infer_calls = 0
                self.async_calls = 0
                self.wait_calls = 0
                self._in_flight = False

            def get_tensor(self, port: Any) -> _Tensor:
                return self.tensors[port]

            def _compute(self) -> None:
                ids = self.tensors["input_ids"].data[0]
                mask = self.tensors["attention_mask"].data[0]
                attended = [int(ids[i]) for i in range(len(ids)) if int(mask[i]) == 1]
                recorded_windows.append((self.fname, attended, len(attended)))
                out = self.tensors["sentence_embedding"].data
                out.fill(0.0)
                bad_tid = fail_token_id["value"]
                if bad_tid is not None and bad_tid in attended:
                    out.fill(float("nan"))
                    return
                # Encode presence of specific body regions into orthogonal axes so pooling is verifiable.
                # Every window also reflects its last content token ID in a dedicated axis bucket.
                out[0, 0] = 1.0 if tok._vocab.get("EARLY_MARKER") in attended else 0.0
                out[0, 1] = 1.0 if tok._vocab.get("MID_MARKER") in attended else 0.0
                out[0, 2] = 1.0 if tok._vocab.get("TAIL_MARKER") in attended else 0.0
                if not np.any(out):
                    out[0, 3] = 1.0

            def infer(self, inputs: Any = None) -> None:
                assert inputs is None
                self.infer_calls += 1
                self._compute()

            def start_async(self) -> None:
                self.async_calls += 1
                self._in_flight = True
                self._compute()

            def wait(self) -> None:
                assert self._in_flight
                self._in_flight = False
                self.wait_calls += 1

        reqs: dict[str, _WindowReq] = {}

        class _WindowCore:
            available_devices = ["CPU", "NPU"]

            def compile_model(self, path: str, _device: str, _config: dict) -> Any:
                fname = Path(path).name

                class _Comp:
                    def create_infer_request(self) -> _WindowReq:
                        r = _WindowReq(fname)
                        reqs[fname] = r
                        return r

                    def output(self, key: Any) -> Any:
                        return key

                return _Comp()

        fake_ov = mock.MagicMock()
        fake_ov.Core.return_value = _WindowCore()
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = tok

        with tempfile.TemporaryDirectory() as tmp:
            model_dir = Path(tmp) / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=False)
            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=True)
                recorded_windows.clear()

                # 1. Fast path: <= 254 content tokens takes exactly 1 infer call on text_d256.
                fit_text = "title: FitDoc | text: " + " ".join(f"f{i}" for i in range(200))
                vecs_fit, errs_fit = emb.embed_texts([fit_text])
                self.assertEqual(errs_fit, [None])
                self.assertEqual(len(recorded_windows), 1)
                self.assertEqual(recorded_windows[0][0], "model_text_d256.onnx")
                self.assertAlmostEqual(float(np.linalg.norm(vecs_fit[0])), 1.0, places=5)

                # 2. Overflow path (600 body tokens with "title: ... | text: " prefix):
                # slides overlapping windows, preserves prefix on every window, captures tail token, and pools weighted mean!
                recorded_windows.clear()
                d256_req = reqs["model_text_d256.onnx"]
                d256_req.infer_calls = 0
                d256_req.async_calls = 0
                d256_req.wait_calls = 0

                body_words = [f"b{i}" for i in range(600)]
                body_words[5] = "EARLY_MARKER"
                body_words[300] = "MID_MARKER"
                body_words[590] = "TAIL_MARKER"
                long_doc = "title: Design Doc > Auth | text: " + " ".join(body_words)
                expected_prefix_ids = tok.encode("title: Design Doc > Auth | text: ", add_special_tokens=False).ids

                vecs_long, errs_long = emb.embed_texts([long_doc])
                self.assertEqual(errs_long, [None])
                self.assertIsNotNone(vecs_long[0])
                self.assertAlmostEqual(float(np.linalg.norm(vecs_long[0])), 1.0, places=5)

                # 600 body tokens with 7 prefix tokens -> win_body=247, stride=215 -> 3 windows: [0:247], [215:462], [430:600].
                self.assertEqual(len(recorded_windows), 3)
                self.assertEqual(d256_req.async_calls, 2)
                self.assertEqual(d256_req.wait_calls, 2)
                self.assertEqual(d256_req.infer_calls, 1)

                # Every window starts with <bos> + prefix_ids and ends with <eos>, with 32-token body overlap!
                window_bodies: list[list[int]] = []
                for fname, attended, _n in recorded_windows:
                    self.assertEqual(fname, "model_text_d256.onnx")
                    self.assertEqual(attended[0], 2)
                    self.assertEqual(attended[-1], 1)
                    self.assertEqual(attended[1 : 1 + len(expected_prefix_ids)], expected_prefix_ids)
                    window_bodies.append(attended[1 + len(expected_prefix_ids) : -1])
                self.assertEqual(window_bodies[0][-worker.TEXT_WINDOW_OVERLAP :], window_bodies[1][: worker.TEXT_WINDOW_OVERLAP])
                self.assertEqual(window_bodies[1][-worker.TEXT_WINDOW_OVERLAP :], window_bodies[2][: worker.TEXT_WINDOW_OVERLAP])

                # Exact mathematical verification of token-weighted mean + L2-norm across the 3 orthogonal window embeddings:
                # weights = [247, 247, 170] along axes [0, 1, 2].
                w0, w1, w2 = float(len(window_bodies[0])), float(len(window_bodies[1])), float(len(window_bodies[2]))
                expected_raw = np.array([w0, w1, w2], dtype=np.float64)
                expected_norm = expected_raw / np.linalg.norm(expected_raw)
                np.testing.assert_allclose(vecs_long[0][:3], expected_norm.astype(np.float32), atol=1e-5)
                # Tail token (index 590, previously truncated!) is strongly represented on axis 2!
                self.assertGreater(float(vecs_long[0][2]), 0.4)

                # 3. Oversized title (> 48 tokens) caps prefix <= 48 tokens while keeping " | text: " separator.
                recorded_windows.clear()
                huge_title = "title: " + " ".join(f"t{i}" for i in range(70)) + " | text: " + " ".join(f"x{i}" for i in range(400))
                p_ids, b_ids = worker._split_text_prefix_and_body(
                    tok,
                    huge_title,
                    worker._encode_user_text(tok, huge_title, max_tokens=worker.TEXT_MAX_TOKENS),
                    emb._forbidden_special_ids,
                )
                sep_ids = tok.encode(" | text: ", add_special_tokens=False).ids
                self.assertLessEqual(len(p_ids), worker.TEXT_PREFIX_MAX_TOKENS)
                self.assertEqual(p_ids[-len(sep_ids) :], sep_ids)
                self.assertEqual(len(b_ids), 400)

                # 4. Very long document (> 2048 tokens) is strictly capped at TEXT_MAX_WINDOWS = 8 passes.
                recorded_windows.clear()
                huge_doc = "title: Huge | text: " + " ".join(f"h{i}" for i in range(3000))
                vecs_huge, errs_huge = emb.embed_texts([huge_doc])
                self.assertEqual(errs_huge, [None])
                self.assertEqual(len(recorded_windows), worker.TEXT_MAX_WINDOWS)

                # 5. Mixed batch [short_query, failing_overflow, short_query2] isolates the overflow failure cleanly.
                recorded_windows.clear()
                bad_overflow = "title: Bad | text: " + " ".join(f"m{i}" for i in range(400)) + " POISON_TOK"
                tok.encode("POISON_TOK", add_special_tokens=False)
                fail_token_id["value"] = tok._vocab["POISON_TOK"]
                vecs_mix, errs_mix = emb.embed_texts(["short q1", bad_overflow, "short q2"])
                fail_token_id["value"] = None
                self.assertIsNotNone(vecs_mix[0])
                self.assertIsNone(errs_mix[0])
                self.assertIsNone(vecs_mix[1])
                self.assertIn("non-finite", errs_mix[1] or "")
                self.assertIsNotNone(vecs_mix[2])
                self.assertIsNone(errs_mix[2])
                emb.close()

    def test_bug2_tiff_exif_orientation_no_double_rotation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tiff_path = Path(tmp) / "oriented.tiff"
            # Raw 960x720 landscape (red top half, blue bottom half) with EXIF Orientation=6 (90° CW):
            # Correct displayed image is 720x960 PORTRAIT with blue on the LEFT and red on the RIGHT.
            arr = np.zeros((720, 960, 3), dtype=np.uint8)
            arr[:360, :, :] = [255, 0, 0]
            arr[360:, :, :] = [0, 0, 255]
            ex = Image.Exif()
            ex[274] = 6
            Image.fromarray(arr, mode="RGB").save(tiff_path, format="TIFF", exif=ex)

            from PIL import ImageOps as _ImageOps

            with mock.patch("PIL.ImageOps.exif_transpose", wraps=_ImageOps.exif_transpose) as spy_et:
                pv, pos, valid_tokens = worker.preprocess_image(str(tiff_path), 140)
            # Pillow's TiffImageFile.load_end() may invoke exif_transpose(in_place=True) once; preprocess_image must NOT transpose a second time!
            self.assertLessEqual(spy_et.call_count, 1)
            for call in spy_et.call_args_list:
                self.assertTrue(call.kwargs.get("in_place", False))
            self.assertGreater(valid_tokens, 0)

            real_mask = (pos[0] >= 0).all(axis=-1)
            real_pos = pos[0][real_mask]
            pw = int(real_pos[:, 0].max() + 1)
            ph = int(real_pos[:, 1].max() + 1)
            # Must be portrait (pw < ph), NOT double-rotated landscape (pw > ph)!
            self.assertLess(pw, ph)

            # Verify pixel orientation matches ImageOps.exif_transpose: left column is blue, right column is red.
            patch_grid = pv[0, : pw * ph].reshape(ph, pw, worker.VISION_PATCH, worker.VISION_PATCH, 3)
            left_col_rgb = patch_grid[:, 0].mean(axis=(0, 1, 2))
            right_col_rgb = patch_grid[:, -1].mean(axis=(0, 1, 2))
            self.assertGreater(float(left_col_rgb[2]), 0.9)   # Blue on left
            self.assertLess(float(left_col_rgb[0]), 0.1)
            self.assertGreater(float(right_col_rgb[0]), 0.9)  # Red on right
            self.assertLess(float(right_col_rgb[2]), 0.1)

    def test_bug3_dict_infer_and_restore_failure_invalidate_cached_input_views(self) -> None:
        class _DetachingTensor:
            def __init__(self, data: np.ndarray) -> None:
                self.data = data

        fail_restore = {"enabled": False}
        force_vis_cpu = {"enabled": False}
        omit_audio_feat_view = {"enabled": False}
        seen_img_prompt_counts: list[int] = []
        seen_aud_prompt_counts: list[int] = []

        class _OpenVINOLikeReq:
            """Mimics OpenVINO Python API: dict-form infer({...}) replaces live tensors, detaching old numpy views."""

            def __init__(self, fname: str) -> None:
                self.fname = fname
                self.tensors: dict[Any, _DetachingTensor] = {}
                if fname == "model_text_q32.onnx":
                    self.tensors["input_ids"] = _DetachingTensor(np.zeros((1, worker.QUERY_LEN), dtype=np.int64))
                    self.tensors["attention_mask"] = _DetachingTensor(np.zeros((1, worker.QUERY_LEN), dtype=np.int64))
                    self.tensors["sentence_embedding"] = _DetachingTensor(np.zeros((1, worker.DIM), dtype=np.float32))
                elif fname == "model_text_d256.onnx":
                    self.tensors["input_ids"] = _DetachingTensor(np.zeros((1, worker.DOC_LEN), dtype=np.int64))
                    self.tensors["attention_mask"] = _DetachingTensor(np.zeros((1, worker.DOC_LEN), dtype=np.int64))
                    self.tensors["sentence_embedding"] = _DetachingTensor(np.zeros((1, worker.DIM), dtype=np.float32))
                elif fname == "vision_encoder_static_140.onnx":
                    self.tensors["pixel_values"] = _DetachingTensor(np.zeros((1, 140 * 9, 768), dtype=np.float32))
                    self.tensors["pixel_position_ids"] = _DetachingTensor(np.zeros((1, 140 * 9, 2), dtype=np.int64))
                    self.tensors[0] = _DetachingTensor(np.ones((1, 140, 256), dtype=np.float32))
                elif fname == "model_image_140.onnx":
                    self.tensors["input_ids"] = _DetachingTensor(np.zeros((1, worker.IMAGE_LEN[140]), dtype=np.int64))
                    self.tensors["attention_mask"] = _DetachingTensor(np.zeros((1, worker.IMAGE_LEN[140]), dtype=np.int64))
                    self.tensors["image_features"] = _DetachingTensor(np.zeros((1, 140, 256), dtype=np.float32))
                    self.tensors["sentence_embedding"] = _DetachingTensor(np.zeros((1, worker.DIM), dtype=np.float32))
                elif fname == "audio_encoder_static_10s_int8.onnx":
                    self.tensors["input_features"] = _DetachingTensor(
                        np.zeros((1, worker.AUDIO_FRAMES, worker.AUDIO_MELS), dtype=np.float32)
                    )
                    self.tensors["input_features_mask"] = _DetachingTensor(np.zeros((1, worker.AUDIO_FRAMES), dtype=bool))
                    self.tensors["audio_features"] = _DetachingTensor(np.ones((1, 250, 256), dtype=np.float32))
                elif fname == "model_audio_250.onnx":
                    self.tensors["input_ids"] = _DetachingTensor(np.zeros((1, worker.AUDIO_LEN), dtype=np.int64))
                    self.tensors["attention_mask"] = _DetachingTensor(np.zeros((1, worker.AUDIO_LEN), dtype=np.int64))
                    self.tensors["audio_features"] = _DetachingTensor(np.zeros((1, 250, 256), dtype=np.float32))
                    self.tensors["sentence_embedding"] = _DetachingTensor(np.zeros((1, worker.DIM), dtype=np.float32))

            def get_tensor(self, port: Any) -> _DetachingTensor:
                if self.fname == "model_audio_250.onnx" and port == "audio_features" and omit_audio_feat_view["enabled"]:
                    raise RuntimeError("audio_features view not pre-allocated")
                return self.tensors[port]

            def set_tensor(self, port: Any, tensor: _DetachingTensor) -> None:
                if fail_restore["enabled"] and self.fname == "model_image_140.onnx" and port == "image_features":
                    raise RuntimeError("simulated restore set_tensor failure")
                self.tensors[port] = tensor

            def infer(self, inputs: dict[str, np.ndarray] | None = None) -> None:
                if inputs is not None:
                    # Detach every key in `inputs` with a brand-new tensor (exact OpenVINO behavior!).
                    for k, v in inputs.items():
                        self.tensors[k] = _DetachingTensor(np.array(v, copy=True))
                if "sentence_embedding" in self.tensors:
                    attended = int(np.sum(self.tensors["attention_mask"].data))
                    out = self.tensors["sentence_embedding"].data
                    out.fill(0.0)
                    if self.fname == "model_image_140.onnx":
                        seen_img_prompt_counts.append(attended)
                        out[0, attended % worker.DIM] = 1.0
                    elif self.fname == "model_audio_250.onnx":
                        seen_aud_prompt_counts.append(attended)
                        out[0, attended % worker.DIM] = 1.0
                    else:
                        out[0, 0] = 1.0

        class _Core:
            available_devices = ["CPU", "NPU"]

            def compile_model(self, path: str, device: str, _config: dict) -> Any:
                fname = Path(path).name
                if force_vis_cpu["enabled"] and fname == "vision_encoder_static_140.onnx" and device == "NPU":
                    raise RuntimeError("transient NPU OOM")

                class _Comp:
                    def create_infer_request(self) -> _OpenVINOLikeReq:
                        return _OpenVINOLikeReq(fname)

                    def output(self, key: Any) -> Any:
                        return key

                return _Comp()

        fake_ov = mock.MagicMock()
        fake_ov.Core.return_value = _Core()
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=True)

            # Two images with DIFFERENT aspect ratios -> DIFFERENT valid_tokens (prompt lengths)!
            img_wide = root / "wide.png"
            img_sq = root / "square.png"
            Image.new("RGB", (1000, 100), color=(50, 100, 150)).save(img_wide, format="PNG")
            Image.new("RGB", (600, 600), color=(150, 100, 50)).save(img_sq, format="PNG")
            _, _, tok_wide = worker.preprocess_image(str(img_wide), 140)
            _, _, tok_sq = worker.preprocess_image(str(img_sq), 140)
            self.assertNotEqual(tok_wide, tok_sq)

            # Two WAV clips with DIFFERENT durations -> DIFFERENT valid_tokens!
            wav_short = root / "short.wav"
            wav_long = root / "long.wav"
            _write_custom_wav(wav_short, 1, 1, 16000, 16, np.zeros(16000, dtype="<i2").tobytes())
            _write_custom_wav(wav_long, 1, 1, 16000, 16, np.zeros(16000 * 4, dtype="<i2").tobytes())

            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False)

                # Step 1: Image on NPU+NPU binds zero-copy.
                v1, e1 = emb.embed_images([str(img_wide)], budget=140)
                self.assertEqual(e1, [None])
                self.assertEqual(seen_img_prompt_counts[-1], tok_wide + 4)

                # Step 2: Partial eviction of vision_140 with failing _restore_zero_copy_tensor invalidates image_text_140 views!
                fail_restore["enabled"] = True
                _, e_doc = emb.embed_texts([" ".join(f"w{i}" for i in range(40))])
                fail_restore["enabled"] = False
                self.assertEqual(e_doc, [None])
                self.assertNotIn("image_text_140", emb._stage_input_views)

                # Step 3: Reload vision_140 on CPU -> dict-form txt_req.infer({...}) runs.
                force_vis_cpu["enabled"] = True
                v2, e2 = emb.embed_images([str(img_wide)], budget=140)
                self.assertEqual(e2, [None])
                self.assertEqual(seen_img_prompt_counts[-1], tok_wide + 4)
                self.assertNotIn("image_text_140", emb._stage_input_views)

                # Step 4: Evict CPU vision_140 and reload vision_140 back on NPU (same device as image_text_140).
                # Embedding img_sq MUST deliver tok_sq + 4 attended tokens (NEVER stale tok_wide + 4)!
                force_vis_cpu["enabled"] = False
                emb.embed_texts([" ".join(f"w{i}" for i in range(40))])
                v3, e3 = emb.embed_images([str(img_sq)], budget=140)
                self.assertEqual(e3, [None])
                self.assertEqual(seen_img_prompt_counts[-1], tok_sq + 4)
                self.assertAlmostEqual(float(v3[0][(tok_sq + 4) % worker.DIM]), 1.0, places=5)

                # Step 5: Audio fusion stage without pre-allocated audio_features view runs dict-form infer({...}),
                # which MUST invalidate audio_text_250 views so subsequent clips use live prompt lengths!
                omit_audio_feat_view["enabled"] = True
                va1, ea1 = emb.embed_audio([str(wav_short)])
                self.assertEqual(ea1, [None])
                self.assertNotIn("audio_text_250", emb._stage_input_views)
                omit_audio_feat_view["enabled"] = False
                va2, ea2 = emb.embed_audio([str(wav_long)])
                self.assertEqual(ea2, [None])
                self.assertNotEqual(seen_aud_prompt_counts[-2], seen_aud_prompt_counts[-1])
                self.assertAlmostEqual(float(va2[0][seen_aud_prompt_counts[-1] % worker.DIM]), 1.0, places=5)
                emb.close()

    def test_bug4_numpy2_float32_overflow_finiteness_in_mel_resample_and_high_depth(self) -> None:
        import warnings

        with warnings.catch_warnings():
            warnings.simplefilter("error")

            # 1. compute_log_mel on large finite float32 samples (2e38) produces finite log-mel with 0 NaNs/warnings.
            huge_samples = np.full(1600, 2.0e38, dtype=np.float32)
            feats, mask, toks = worker.compute_log_mel(huge_samples)
            self.assertEqual(toks, 3)
            self.assertTrue(np.all(np.isfinite(feats)))
            self.assertEqual(int(mask.sum()), 9)

            # 2. _resample_audio and read_wav_mono_16k on large float32 WAVs across 48k / 44.1k / 96k.
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                for sr in (48000, 44100, 96000):
                    # Alternating +-3.2e38 (high-frequency content suppressed by low-pass) stays finite with 0 NaNs.
                    alt = np.where(np.arange(sr // 10) % 2 == 0, 3.2e38, -3.2e38).astype("<f4")
                    alt_wav = root / f"alt_{sr}.wav"
                    _write_custom_wav(alt_wav, 3, 1, sr, 32, alt.tobytes())
                    got_alt = worker.read_wav_mono_16k(str(alt_wav))
                    self.assertTrue(np.all(np.isfinite(got_alt)))

                    # Step [-3.2e38, +3.2e38] whose Kaiser-sinc overshoot exceeds FLT_MAX raises ValueError cleanly.
                    step = np.concatenate(
                        [np.full(sr // 20, -3.2e38, dtype="<f4"), np.full(sr // 20, 3.2e38, dtype="<f4")]
                    )
                    step_wav = root / f"step_{sr}.wav"
                    _write_custom_wav(step_wav, 3, 1, sr, 32, step.tobytes())
                    with self.assertRaises(ValueError):
                        worker.read_wav_mono_16k(str(step_wav))

            # 3. _normalize_high_depth_to_l on mode="F" spanning [-2e38, 2e38] maps min/mid/max -> 0/128/255 cleanly.
            wide_f = np.zeros((16, 16), dtype=np.float32)
            wide_f[0, :] = -2.0e38
            wide_f[1, :] = 2.0e38
            wide_img = Image.fromarray(wide_f, mode="F")
            norm_u8 = np.asarray(worker._normalize_high_depth_to_l(wide_img))
            self.assertEqual(int(norm_u8[0, 0]), 0)
            self.assertEqual(int(norm_u8[8, 8]), 128)
            self.assertEqual(int(norm_u8[1, 0]), 255)
            wide_img.close()

    def test_bug9_cold_compile_base_exception_purges_cache_and_audio_exits_without_fusion(self) -> None:
        # Part 1: Cold compile interrupted by SystemExit(0) purges partial .blob; warm hit preserves valid .blob.
        behavior = {"mode": "cold_sigterm"}

        class _SigCore:
            available_devices = ["CPU", "NPU"]

            def compile_model(self, path: str, _device: str, config: dict) -> Any:
                fname = Path(path).name
                if fname == "model_text_d256.onnx":
                    cdir = Path(config["CACHE_DIR"])
                    if behavior["mode"] == "cold_sigterm":
                        (cdir / "partial.blob").write_bytes(b"torn")
                        raise SystemExit(0)
                    if behavior["mode"] == "warm_sigterm":
                        raise SystemExit(0)
                    if behavior["mode"] == "retry_kbint":
                        if (cdir / "corrupt.blob").exists():
                            raise RuntimeError("corrupt cache")
                        (cdir / "partial_retry.blob").write_bytes(b"torn-retry")
                        raise KeyboardInterrupt()
                req = mock.MagicMock()
                v = np.zeros((1, worker.DIM), dtype=np.float32)
                v[0, 0] = 1.0
                req.get_tensor.return_value = mock.MagicMock(data=v)
                comp = mock.MagicMock()
                comp.create_infer_request.return_value = req
                return comp

        fake_ov = mock.MagicMock()
        fake_ov.Core.return_value = _SigCore()
        fake_tok_mod = mock.MagicMock()
        fake_tok_mod.Tokenizer.from_file.return_value = _FakeTokenizer()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=True)
            cache_dir = root / "cache"
            d256_cache = cache_dir / f"{worker.MODEL_REVISION[:12]}-NPU-text_d256"

            with mock.patch.dict(worker.sys.modules, {"openvino": fake_ov, "tokenizers": fake_tok_mod}):
                emb = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False, cache_dir=str(cache_dir))

                # 1a. Cold compile + SystemExit(0) -> partial.blob MUST be purged!
                behavior["mode"] = "cold_sigterm"
                with self.assertRaises(SystemExit):
                    emb.embed_texts([" ".join(f"w{i}" for i in range(40))])
                self.assertFalse((d256_cache / "partial.blob").exists())

                # 1b. Warm cache hit + SystemExit(0) -> pre-existing valid.blob MUST be preserved!
                d256_cache.mkdir(parents=True, exist_ok=True)
                (d256_cache / "valid.blob").write_bytes(b"good-blob")
                behavior["mode"] = "warm_sigterm"
                with self.assertRaises(SystemExit):
                    emb.embed_texts([" ".join(f"w{i}" for i in range(40))])
                self.assertTrue((d256_cache / "valid.blob").exists())

                # 1c. Corrupt cache retry + KeyboardInterrupt -> partial_retry.blob MUST be purged!
                (d256_cache / "valid.blob").unlink()
                (d256_cache / "corrupt.blob").write_bytes(b"bad")
                behavior["mode"] = "retry_kbint"
                with self.assertRaises(KeyboardInterrupt):
                    emb.embed_texts([" ".join(f"w{i}" for i in range(40))])
                self.assertFalse((d256_cache / "corrupt.blob").exists())
                self.assertFalse((d256_cache / "partial_retry.blob").exists())
                emb.close()

        # Part 2: embed_audio SystemExit during overlapped compute_log_mel(chunks[1]) calls aud_req.wait()
        # and exits immediately WITHOUT executing txt_req.infer()!
        aud_state = {"waited": 0, "txt_infer": 0}

        class _T:
            def __init__(self, shape: tuple[int, ...], dtype: Any) -> None:
                self.data = np.zeros(shape, dtype=dtype)

        class _AudioSigReq:
            def __init__(self, fname: str) -> None:
                self.fname = fname
                self.tensors: dict[Any, _T] = {}
                if fname == "model_text_q32.onnx":
                    self.tensors["input_ids"] = _T((1, worker.QUERY_LEN), np.int64)
                    self.tensors["attention_mask"] = _T((1, worker.QUERY_LEN), np.int64)
                    self.tensors["sentence_embedding"] = _T((1, worker.DIM), np.float32)
                    self.tensors["sentence_embedding"].data[0, 0] = 1.0
                elif fname == "audio_encoder_static_10s_int8.onnx":
                    self.tensors["input_features"] = _T((1, worker.AUDIO_FRAMES, worker.AUDIO_MELS), np.float32)
                    self.tensors["input_features_mask"] = _T((1, worker.AUDIO_FRAMES), bool)
                    self.tensors["audio_features"] = _T((1, 250, 256), np.float32)
                elif fname == "model_audio_250.onnx":
                    self.tensors["input_ids"] = _T((1, worker.AUDIO_LEN), np.int64)
                    self.tensors["attention_mask"] = _T((1, worker.AUDIO_LEN), np.int64)
                    self.tensors["audio_features"] = _T((1, 250, 256), np.float32)
                    self.tensors["sentence_embedding"] = _T((1, worker.DIM), np.float32)
                    self.tensors["sentence_embedding"].data[0, 0] = 1.0

            def get_tensor(self, port: Any) -> _T:
                return self.tensors[port]

            def set_tensor(self, port: Any, tensor: _T) -> None:
                self.tensors[port] = tensor

            def infer(self, _inputs: Any = None) -> None:
                if self.fname == "model_audio_250.onnx":
                    aud_state["txt_infer"] += 1

            def start_async(self) -> None:
                pass

            def wait(self) -> None:
                aud_state["waited"] += 1

        class _AudioSigCore:
            available_devices = ["CPU", "NPU"]

            def compile_model(self, path: str, _device: str, _config: dict) -> Any:
                fname = Path(path).name

                class _Comp:
                    def create_infer_request(self) -> _AudioSigReq:
                        return _AudioSigReq(fname)

                    def output(self, key: Any) -> Any:
                        return key

                return _Comp()

        fake_ov_a = mock.MagicMock()
        fake_ov_a.Core.return_value = _AudioSigCore()

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            model_dir = root / "intel-npu"
            _populate_model_dir(model_dir, include_multimodal=True)
            wav_15s = root / "clip_15s.wav"
            _write_custom_wav(wav_15s, 1, 1, 16000, 16, np.zeros(16000 * 15, dtype="<i2").tobytes())

            orig_mel = worker.compute_log_mel
            mel_calls = {"n": 0}

            def _mel_sigterm_on_second(chunk: np.ndarray):
                mel_calls["n"] += 1
                if mel_calls["n"] == 2:
                    raise SystemExit(0)
                return orig_mel(chunk)

            with (
                mock.patch.dict(worker.sys.modules, {"openvino": fake_ov_a, "tokenizers": fake_tok_mod}),
                mock.patch.object(worker, "compute_log_mel", side_effect=_mel_sigterm_on_second),
            ):
                emb_a = worker.OpenVINONPUEmbedder(str(model_dir), text_only=False)
                with self.assertRaises(SystemExit) as ctx:
                    emb_a.embed_audio([str(wav_15s)])
                self.assertEqual(ctx.exception.code, 0)
                self.assertEqual(aud_state["waited"], 1)
                self.assertEqual(aud_state["txt_infer"], 0)
                emb_a.close()


class DigUpMLXWorkerTests(unittest.TestCase):
    def test_sanitize_text_and_validate_rows(self) -> None:
        self.assertEqual(mlx_worker.sanitize_text(None), "")
        self.assertEqual(mlx_worker.sanitize_text(99), "99")
        self.assertEqual(mlx_worker.sanitize_text("a\ud800b"), "a\ufffdb")

        # Float32 overflow/underflow handled safely in float64.
        huge = np.full((1, mlx_worker.DIM), 1e25, dtype=np.float32)
        normed = mlx_worker.validate_and_normalize_rows(huge)
        self.assertAlmostEqual(float(np.linalg.norm(normed[0].astype(np.float64))), 1.0, places=5)

        tiny = np.full((1, mlx_worker.DIM), 1e-25, dtype=np.float32)
        normed_tiny = mlx_worker.validate_and_normalize_rows(tiny)
        self.assertAlmostEqual(float(np.linalg.norm(normed_tiny[0].astype(np.float64))), 1.0, places=5)

        with self.assertRaises(ValueError):
            mlx_worker.validate_and_normalize_rows(np.zeros((1, mlx_worker.DIM), dtype=np.float32))
        with self.assertRaises(ValueError):
            mlx_worker.validate_and_normalize_rows(np.full((1, mlx_worker.DIM), float("nan"), dtype=np.float32))
        with self.assertRaises(ValueError):
            mlx_worker.validate_and_normalize_rows(np.ones((1, 10), dtype=np.float32))

    def test_pack_vectors_validation(self) -> None:
        self.assertEqual(mlx_worker.pack_vectors(np.zeros((0, mlx_worker.DIM), dtype=np.float32), []), "")
        valid = np.zeros((2, mlx_worker.DIM), dtype=np.float32)
        valid[0, 0] = 1.0
        # Row 1 is zero ONLY allowed when errors[1] is non-None.
        packed = mlx_worker.pack_vectors(valid, [None, "decode failed"])
        self.assertGreater(len(packed), 0)
        with self.assertRaises(ValueError):
            mlx_worker.pack_vectors(valid, [None, None])
        bad = valid.copy()
        bad[0, 0] = float("inf")
        with self.assertRaises(ValueError):
            mlx_worker.pack_vectors(bad, [None, "err"])

    def test_empty_inputs_budget_zero_and_text_per_item_retry(self) -> None:
        emb = object.__new__(mlx_worker.Embedder)
        cleared = {"count": 0}

        class _FakeMX:
            float32 = np.float32

            @staticmethod
            def array(x):
                return x

            @staticmethod
            def clear_cache():
                cleared["count"] += 1

        emb.mx = _FakeMX()
        emb.text_only = False
        emb.processor = mock.MagicMock()

        def _tok(batch, **_kwargs):
            return {"batch": batch}

        def _model(batch):
            rows = []
            for item in batch:
                if item == "FAIL":
                    raise RuntimeError("bad text")
                v = np.zeros(mlx_worker.DIM, dtype=np.float32)
                v[0] = 2.0
                rows.append(v)
            return mock.MagicMock(text_embeds=np.stack(rows, axis=0))

        emb.tokenizer = _tok
        emb.model = _model

        # Empty inputs must not crash np.concatenate.
        vecs_empty, errs_empty = emb.text([])
        self.assertEqual(vecs_empty.shape, (0, mlx_worker.DIM))
        self.assertEqual(errs_empty, [])

        vecs_m_empty, errs_m_empty = emb.media("image", [], budget=280)
        self.assertEqual(vecs_m_empty.shape, (0, mlx_worker.DIM))
        self.assertEqual(errs_m_empty, [])

        # budget=0 must raise ValueError instead of silently becoming 280.
        with self.assertRaises(ValueError):
            emb.media("image", ["a.png"], budget=0)

        # Batch failure clears MLX cache and retries per item, isolating only "FAIL".
        vecs, errs = emb.text(["ok1", "FAIL", "ok2\ud800"])
        self.assertEqual(cleared["count"], 1)
        self.assertEqual(vecs.shape, (3, mlx_worker.DIM))
        self.assertIsNone(errs[0])
        self.assertIn("RuntimeError: bad text", errs[1] or "")
        self.assertIsNone(errs[2])
        self.assertAlmostEqual(float(np.linalg.norm(vecs[0])), 1.0, places=5)
        self.assertAlmostEqual(float(np.linalg.norm(vecs[2])), 1.0, places=5)

    def test_serve_non_dict_bare_string_empty_inputs_and_logging(self) -> None:
        class _FakeMLXEmbedder:
            info = {"model": "google/embeddinggemma-2", "dim": mlx_worker.DIM}

            def text(self, inputs):
                if not inputs:
                    return np.zeros((0, mlx_worker.DIM), dtype=np.float32), []
                out = np.zeros((len(inputs), mlx_worker.DIM), dtype=np.float32)
                out[:, 0] = 1.0
                return out, [None] * len(inputs)

            def media(self, kind, inputs, budget=None):
                del kind, inputs, budget
                raise RuntimeError("media boom")

        lines_in = [
            "[]",
            "123",
            json.dumps({"id": 1, "op": "text", "inputs": []}),
            json.dumps({"id": 2, "op": "text", "inputs": "bare string"}),
            json.dumps({"id": 3, "op": "image", "inputs": ["a.jpg"]}),
            json.dumps({"id": 4, "op": "quit"}),
        ]
        stdin = io.StringIO("\n".join(lines_in) + "\n")
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(mlx_worker.sys, "stdin", stdin),
            mock.patch.object(mlx_worker.sys, "stdout", stdout),
            mock.patch.object(mlx_worker.sys, "stderr", stderr),
        ):
            rc = mlx_worker.serve(_FakeMLXEmbedder())
        self.assertEqual(rc, 0)
        replies = [json.loads(line) for line in stdout.getvalue().splitlines() if line.strip()]
        self.assertTrue(replies[0]["ready"])
        self.assertFalse(replies[1]["ok"])
        self.assertFalse(replies[2]["ok"])
        self.assertTrue(replies[3]["ok"])
        self.assertEqual(replies[3]["count"], 0)
        self.assertEqual(replies[3]["vectors"], "")
        self.assertTrue(replies[4]["ok"])
        self.assertEqual(replies[4]["count"], 1)  # bare string coerced to ["bare string"]
        self.assertFalse(replies[5]["ok"])
        self.assertIn("media boom", stderr.getvalue())
        self.assertTrue(replies[6]["ok"])

    def test_broken_pipe_and_allow_nan_false(self) -> None:
        class _FakeMLXEmbedder:
            info = {"model": "google/embeddinggemma-2", "dim": mlx_worker.DIM}

        class _BrokenStdout:
            def write(self, _s: str) -> int:
                raise BrokenPipeError("closed")

            def flush(self) -> None:
                pass

        with (
            mock.patch.object(mlx_worker.sys, "stdin", io.StringIO(json.dumps({"id": 1, "op": "info"}) + "\n")),
            mock.patch.object(mlx_worker.sys, "stdout", _BrokenStdout()),
        ):
            self.assertEqual(mlx_worker.serve(_FakeMLXEmbedder()), 0)

        with mock.patch.object(mlx_worker.sys, "stdout", io.StringIO()):
            with self.assertRaises(ValueError):
                mlx_worker.reply({"ok": True, "val": float("nan")})

    def test_mlx_nan_surrogates_stdin_oserror_signal_and_protocol_isolation(self) -> None:
        class _FakeMLXEmbedder:
            info = {"model": "google/embeddinggemma-2", "dim": mlx_worker.DIM}

            def text(self, inputs):
                out = np.zeros((len(inputs), mlx_worker.DIM), dtype=np.float32)
                if len(inputs):
                    out[:, 0] = 1.0
                return out, [None] * len(inputs)

        # 1. NaN/Infinity JSON rejected, lone surrogates sanitized, timing_ms emitted.
        lines_in = [
            '{"id": NaN, "op": "info"}',
            '{"id": Infinity, "op": "info"}',
            '{"id": "bad\\ud800id", "op": "unknown"}',
            json.dumps({"id": 5, "op": "text", "inputs": ["hi"]}),
            json.dumps({"id": 6, "op": "quit"}),
        ]
        stdin = io.StringIO("\n".join(lines_in) + "\n")
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(mlx_worker.sys, "stdin", stdin),
            mock.patch.object(mlx_worker.sys, "stdout", stdout),
            mock.patch.object(mlx_worker.sys, "stderr", stderr),
        ):
            self.assertEqual(mlx_worker.serve(_FakeMLXEmbedder()), 0)
        raw_out = stdout.getvalue()
        self.assertNotIn("\\ud800", raw_out.lower())
        replies = [json.loads(line, parse_constant=mlx_worker._reject_json_constant) for line in raw_out.splitlines() if line.strip()]
        self.assertFalse(replies[1]["ok"])
        self.assertIsNone(replies[1]["id"])
        self.assertFalse(replies[2]["ok"])
        self.assertIsNone(replies[2]["id"])
        self.assertFalse(replies[3]["ok"])
        self.assertEqual(replies[3]["id"], "bad\ufffdid")
        self.assertTrue(replies[4]["ok"])
        self.assertIn("timing_ms", replies[4])
        self.assertTrue(replies[5]["ok"])

        # 2. BrokenPipe / OSError on stdin exits cleanly with 0.
        class _ErrStdin:
            def __iter__(self):
                return self

            def __next__(self) -> str:
                raise OSError(errno.EIO, "stdin aborted")

        with (
            mock.patch.object(mlx_worker.sys, "stdin", _ErrStdin()),
            mock.patch.object(mlx_worker.sys, "stdout", io.StringIO()),
            mock.patch.object(mlx_worker.sys, "stderr", io.StringIO()),
        ):
            self.assertEqual(mlx_worker.serve(_FakeMLXEmbedder()), 0)

        # 3. _is_broken_pipe covers winerror 109/232 and EINVAL; configure_stdio uses newline="\n".
        self.assertTrue(mlx_worker._is_broken_pipe(OSError(errno.EINVAL, "ucrt")))
        self.assertFalse(mlx_worker._is_broken_pipe(OSError(errno.EINVAL, "other"), allow_einval=False))
        win_err = OSError("broken")
        win_err.winerror = 232
        self.assertTrue(mlx_worker._is_broken_pipe(win_err))

        # 4. isolate_protocol_stdout blocks fd 1 C/Python noise in a real subprocess.
        script = (
            "import os, sys; "
            f"sys.path.insert(0, {_WORKER_PARENT!r}); "
            "import digup_worker as w; "
            "w.configure_stdio(); "
            "w.isolate_protocol_stdout(); "
            "os.write(1, b'MLX NATIVE STDOUT NOISE\\n'); "
            "print('PYTHON STDOUT NOISE', flush=True); "
            "w.reply({'ok': True, 'mlx': 1}); "
            "w._close_protocol_stdout();"
        )
        proc = subprocess.run([sys.executable, "-c", script], capture_output=True, text=True, check=True)
        self.assertEqual(proc.stdout, '{"ok":true,"mlx":1}\n')
        self.assertIn("MLX NATIVE STDOUT NOISE", proc.stderr)
        self.assertIn("PYTHON STDOUT NOISE", proc.stderr)

        # 5. Async-signal-safe shutdown handler writes to fd 2 without touching sys.stderr.
        prev_handlers = {
            sig: signal.getsignal(sig)
            for sig in (getattr(signal, "SIGTERM", None), getattr(signal, "SIGINT", None))
            if sig is not None
        }
        writes: list[tuple[int, bytes]] = []
        try:
            mlx_worker._install_signal_handlers()
            handler = signal.getsignal(signal.SIGTERM)
            with mock.patch.object(mlx_worker.os, "write", side_effect=lambda fd, b: writes.append((fd, b)) or len(b)):
                with self.assertRaises(SystemExit) as ctx:
                    handler(signal.SIGTERM, None)
            self.assertEqual(ctx.exception.code, 0)
            self.assertEqual(writes[0][0], 2)
        finally:
            for sig, h in prev_handlers.items():
                signal.signal(sig, h)

    def test_mlx_pack_vectors_float_budget_path_validation_and_single_item_no_double_retry(self) -> None:
        # 1. pack_vectors rejects empty 3D array (2, 0, 768) and empty (0, 768) with mismatched errors.
        with self.assertRaises(ValueError):
            mlx_worker.pack_vectors(np.zeros((2, 0, mlx_worker.DIM), dtype=np.float32), [])
        with self.assertRaises(ValueError):
            mlx_worker.pack_vectors(np.zeros((0, mlx_worker.DIM), dtype=np.float32), ["extra"])

        emb = object.__new__(mlx_worker.Embedder)
        cleared = {"count": 0}
        model_calls = {"count": 0}

        class _FakeMX:
            float32 = np.float32

            @staticmethod
            def array(x):
                return x

            @staticmethod
            def clear_cache():
                cleared["count"] += 1

        emb.mx = _FakeMX()
        emb.text_only = False
        emb.processor = mock.MagicMock()

        def _tok(batch, **_kwargs):
            return {"batch": batch}

        def _fail_model(batch):
            del batch
            model_calls["count"] += 1
            raise RuntimeError("deterministic fail")

        emb.tokenizer = _tok
        emb.model = _fail_model

        # 2. Float budget 280.0 must be rejected!
        with self.assertRaises(ValueError):
            emb.media("image", ["a.png"], budget=280.0)  # type: ignore[arg-type]

        # 3. Single-item failure in text() must NOT flush cache or retry twice.
        vecs_1, errs_1 = emb.text(["FAIL_ONE"])
        self.assertEqual(model_calls["count"], 1)
        self.assertEqual(cleared["count"], 0)
        self.assertEqual(vecs_1.shape, (1, mlx_worker.DIM))
        self.assertIn("RuntimeError: deterministic fail", errs_1[0] or "")

        # 4. Path validation rejects None, http(s):// URLs, and missing local files WITHOUT calling processor!
        for bad_path in (None, "", "http://example.com/a.jpg", "https://example.com/a.jpg", "/nonexistent/img.png"):
            emb.processor.apply_chat_template.reset_mock()
            cleared["count"] = 0
            vecs_m, errs_m = emb.media("image", [bad_path], budget=280)
            self.assertEqual(emb.processor.apply_chat_template.call_count, 0)
            self.assertEqual(cleared["count"], 0)
            self.assertIsNotNone(errs_m[0])
            self.assertEqual(vecs_m.shape, (1, mlx_worker.DIM))

    def test_mlx_text_length_sorting_max_chars_telemetry_and_close(self) -> None:
        # 1. MAX_TEXT_CHARS == 65_536 and sanitize_text bounds prefix before regexes.
        self.assertEqual(mlx_worker.MAX_TEXT_CHARS, 65_536)
        self.assertEqual(mlx_worker.sanitize_text((" " * 200_000) + "abc", max_chars=256), "abc")
        self.assertEqual(len(mlx_worker.sanitize_text("x" * 200_000, max_chars=mlx_worker.MAX_TEXT_CHARS)), 65_536)

        emb = object.__new__(mlx_worker.Embedder)
        cleared = {"count": 0}
        seen_batches: list[list[str]] = []

        class _FakeMX:
            float32 = np.float32

            @staticmethod
            def array(x):
                return x

            @staticmethod
            def clear_cache():
                cleared["count"] += 1

            @staticmethod
            def get_active_memory() -> int:
                return 123_456

            @staticmethod
            def get_peak_memory() -> int:
                return 234_567

            @staticmethod
            def get_cache_memory() -> int:
                return 34_567

        emb.mx = _FakeMX()
        emb.text_only = True
        emb.processor = None
        emb._started_monotonic = 1.0
        emb._base_info = {"model": "google/embeddinggemma-2", "dim": mlx_worker.DIM, "text_only": True}

        def _tok(batch, **_kwargs):
            seen_batches.append(list(batch))
            return {"batch": batch}

        def _model(batch):
            rows = []
            for item in batch:
                v = np.zeros(mlx_worker.DIM, dtype=np.float32)
                # Encode original item index from prefix "idx:N:" into vector position N!
                idx_num = int(item.split(":", 2)[1])
                v[idx_num % mlx_worker.DIM] = 1.0
                rows.append(v)
            return mock.MagicMock(text_embeds=np.stack(rows, axis=0))

        emb.tokenizer = _tok
        emb.model = _model

        # 2. Multi-batch (>16) inputs alternating short and long texts are length-sorted into batches and unsorted back.
        inputs = [f"idx:{i}:" + ("L" * 400 if i % 2 == 0 else "s") for i in range(32)]
        vecs, errs = emb.text(inputs)
        self.assertEqual(errs, [None] * 32)
        self.assertEqual(len(seen_batches), 2)
        # Batch 0 should contain all 16 short strings; batch 1 all 16 long strings!
        self.assertTrue(all(len(s) < 20 for s in seen_batches[0]))
        self.assertTrue(all(len(s) > 400 for s in seen_batches[1]))
        # Outputs must be restored to EXACT original order!
        for i in range(32):
            self.assertAlmostEqual(float(vecs[i, i]), 1.0, places=5)

        # 3. Dynamic info exposes MLX memory & counters telemetry.
        info = emb.info
        tel = info["telemetry"]
        self.assertEqual(tel["memory"]["active_bytes"], 123_456)
        self.assertEqual(tel["memory"]["peak_bytes"], 234_567)
        self.assertEqual(tel["memory"]["cache_bytes"], 34_567)
        self.assertIsInstance(tel["memory"]["rss_bytes"], int)
        self.assertEqual(tel["counters"]["requests_total"], 1)
        self.assertEqual(tel["counters"]["items_total"], 32)
        self.assertEqual(tel["counters"]["item_errors_total"], 0)

        # 4. Embedder.close() flushes cache, clears references, and is idempotent.
        emb.close()
        self.assertEqual(cleared["count"], 1)
        self.assertIsNone(emb.model)
        self.assertIsNone(emb.tokenizer)
        emb.close()
        self.assertEqual(cleared["count"], 2)

    def test_npu_worker_records_text_doc_stage_on_tokenization_error(self) -> None:
        emb = object.__new__(worker.OpenVINONPUEmbedder)
        emb._requests_total = 0
        emb._items_total = 0
        emb._item_errors_total = 0
        emb._req_compile_ms = 0.0
        emb._last_timing_ms = None
        emb._stage_stats = {}
        emb._stage_devices = {}
        emb.device = "NPU"
        emb._encode_texts_batch = lambda _texts: ([None], ["ValueError: bad text"])
        vecs, errs = emb.embed_texts(["broken"])
        self.assertEqual(vecs, [None])
        self.assertEqual(errs, ["ValueError: bad text"])
        self.assertIn("text_doc", emb._stage_stats)
        self.assertEqual(emb._stage_stats["text_doc"]["error_count"], 1)
        self.assertNotIn("text_q32", emb._stage_stats)

    def test_mlx_worker_neutralizes_and_strips_forbidden_special_ids(self) -> None:
        emb = object.__new__(mlx_worker.Embedder)
        emb._forbidden_special_ids = frozenset(mlx_worker.DEFAULT_SPECIAL_IDS.values())

        calls: list[list[str]] = []

        class _FakeAutoTok:
            pad_token_id = 0
            bos_token_id = 2
            eos_token_id = 1
            unk_token_id = 3
            padding_side = "right"

            def convert_tokens_to_ids(self, token: str) -> int:
                return mlx_worker.DEFAULT_SPECIAL_IDS.get(token, 3)

            def __call__(self, texts: list[str], padding=True, truncation=True, max_length=2048, return_tensors="np"):
                del padding, truncation, max_length, return_tensors
                calls.append(list(texts))
                rows = []
                for text in texts:
                    row = [2]  # legitimate BOS
                    for word in text.split():
                        if word == "<|image|>":
                            row.append(258880)  # injected non-special media token
                        elif word == "<bos>":
                            row.append(2)  # injected interior BOS
                        elif word == "STICKY_MEDIA":
                            row.append(258880)  # remains forbidden even after literal neutralization
                        else:
                            row.append(500)
                    row.append(1)  # legitimate EOS
                    rows.append(row)
                width = max(len(r) for r in rows)
                ids = np.array([r + [0] * (width - len(r)) for r in rows], dtype=np.int64)
                mask = np.array([[1] * len(r) + [0] * (width - len(r)) for r in rows], dtype=np.int64)
                return {"input_ids": ids, "attention_mask": mask}

        emb.tokenizer = _FakeAutoTok()

        # 1. Clean text tokenizes in a single pass and keeps legitimate BOS/EOS/PAD untouched.
        clean = emb._tokenize_text_batch(["hello world", "hi"])
        self.assertEqual(len(calls), 1)
        self.assertEqual(clean["input_ids"][0].tolist(), [2, 500, 500, 1])
        self.assertEqual(clean["input_ids"][1].tolist(), [2, 500, 1, 0])

        # 2. Literal `<|image|>` and interior `<bos>` trigger neutralization retry.
        calls.clear()
        neutralized = emb._tokenize_text_batch(["look <|image|> and <bos> here"])
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[1], ["look < |image|> and < bos> here"])
        self.assertNotIn(258880, neutralized["input_ids"][0].tolist())
        # Exactly one leading BOS (2) and one trailing EOS (1).
        self.assertEqual(neutralized["input_ids"][0].tolist().count(2), 1)
        self.assertEqual(neutralized["input_ids"][0, 0], 2)
        self.assertEqual(neutralized["input_ids"][0, -1], 1)

        # 3. Forbidden token emitted even without matching literal is stripped and right-padded.
        calls.clear()
        stripped = emb._tokenize_text_batch(["before STICKY_MEDIA after"])
        self.assertEqual(stripped["input_ids"][0].tolist(), [2, 500, 500, 1, 0])
        self.assertEqual(stripped["attention_mask"][0].tolist(), [1, 1, 1, 1, 0])


if __name__ == "__main__":
    unittest.main()
