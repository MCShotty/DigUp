"""Unit tests for the DigUp Intel NPU worker (OpenVINO) and MLX reference worker."""

from __future__ import annotations

import base64
import hashlib
import io
import json
import math
import os
import signal
import struct
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path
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

            # 5. JPEG draft() is invoked and failing ImageOps.exif_transpose falls back gracefully.
            from PIL import JpegImagePlugin

            jpg_path = root / "photo.jpg"
            Image.new("RGB", (1600, 1200), color=(30, 120, 210)).save(jpg_path, format="JPEG")
            draft_calls: list[tuple] = []
            orig_draft = JpegImagePlugin.JpegImageFile.draft

            def _spy_draft(self_img, mode, size):
                draft_calls.append((mode, size))
                return orig_draft(self_img, mode, size)

            with (
                mock.patch.object(JpegImagePlugin.JpegImageFile, "draft", _spy_draft),
                mock.patch("PIL.ImageOps.exif_transpose", side_effect=RuntimeError("bad exif")),
            ):
                pv_jpg, pos_jpg, toks = worker.preprocess_image(str(jpg_path), 70)
            self.assertGreater(toks, 0)
            self.assertEqual(len(draft_calls), 1)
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

            # Verify exact numerical parity between zero-copy sliding_window_view and legacy fancy indexing.
            arr = samples[: worker.AUDIO_WINDOW_SAMPLES]
            window, filters = worker._audio_tables()
            half = worker.AUDIO_FRAME_LEN // 2
            padded = np.pad(arr, (half, worker.AUDIO_FRAME_LEN), mode="constant", constant_values=0.0)
            indices = np.arange(999, dtype=np.int64)[:, None] * worker.AUDIO_HOP_LEN + np.arange(
                worker.AUDIO_FRAME_LEN, dtype=np.int64
            )[None, :]
            ref_frames = padded[indices] * window[None, :]
            ref_spec = np.fft.rfft(ref_frames.astype(np.float64), n=worker.AUDIO_FFT_LEN, axis=-1)
            ref_log_mel = np.log(np.abs(ref_spec) @ filters + worker.AUDIO_MEL_FLOOR).astype(np.float32)
            np.testing.assert_array_equal(feats[0], ref_log_mel)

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


if __name__ == "__main__":
    unittest.main()
