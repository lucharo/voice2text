"""Unit tests for the Qwen3-ASR Core ML runner (utils/asr_grid/qwen_coreml.py, #64)."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

import numpy as np

REPO = Path(__file__).resolve().parents[1]
MOD_PATH = REPO / "utils/asr_grid/qwen_coreml.py"


def _load_mod():
    spec = importlib.util.spec_from_file_location("qwen_coreml", MOD_PATH)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


qc = _load_mod()


class QwenCoreMLTests(unittest.TestCase):
    def test_whisper_mel_128_shape_and_short_audio_padding(self) -> None:
        # Audio shorter than 0.5 s (8,000 samples) is zero-padded to MIN_SAMPLES -> 50 frames.
        short = np.zeros(4000, dtype=np.float32)
        mel, frames = qc.whisper_mel_128(short)
        self.assertEqual(frames, 50)
        self.assertEqual(mel.shape, (128, 50))
        self.assertEqual(mel.dtype, np.float32)

        # 1.25 s sine tone -> floor(20000 / 160) = 125 frames, dynamic range capped at 8.0 / 4 = 2.0.
        t = np.arange(20000, dtype=np.float32) / 16000.0
        tone = 0.25 * np.sin(2.0 * np.pi * 440.0 * t).astype(np.float32)
        mel2, frames2 = qc.whisper_mel_128(tone)
        self.assertEqual(frames2, 125)
        self.assertEqual(mel2.shape, (128, 125))
        self.assertAlmostEqual(float(mel2.max() - mel2.min()), 2.0, places=4)
        self.assertTrue(np.isfinite(mel2).all())

    def test_token_count_matches_conv_subsampling(self) -> None:
        self.assertEqual(qc.token_count(0), 0)
        self.assertEqual(qc.token_count(1), 1)
        self.assertEqual(qc.token_count(8), 1)
        self.assertEqual(qc.token_count(9), 2)
        self.assertEqual(qc.token_count(100), 13)
        self.assertEqual(qc.token_count(101), 14)
        self.assertEqual(qc.token_count(800), 104)

    def test_bpe_detokeniser_strips_language_prefix_and_decodes_utf8(self) -> None:
        # Build a tiny GPT-2 byte-level vocab including "Ġ" (space) and multi-byte UTF-8 "é" (0xC3 0xA9).
        b2u = {b: ch for ch, b in qc._gpt2_unicode_to_byte().items()}
        e_acute = b2u[0xC3] + b2u[0xA9]
        space = b2u[0x20]
        vocab = {
            "language": 10,
            space + "English": 11,
            "<asr_text>": qc.QWEN_ASR_TEXT_ID,
            "Caf" + e_acute: 20,
            space + "time": 21,
            "<|im_end|>": 151645,
        }
        detok = qc.BPEDetokeniser(vocab)
        # Strips `language English<asr_text>` prefix and special `<|im_end|>`.
        self.assertEqual(detok.decode([10, 11, qc.QWEN_ASR_TEXT_ID, 20, 21, 151645]), "Café time")
        # Also works when language was forced in prefill (no <asr_text> in output).
        self.assertEqual(detok.decode([20, 21]), "Café time")
        # List-indexed vocab.json format (as mattt/qwen3-asr-1.7b-coreml ships).
        list_detok = qc.BPEDetokeniser(["Caf" + e_acute, space + "time"])
        self.assertEqual(list_detok.decode([0, 1]), "Café time")

    def test_rope_tables_unit_norm(self) -> None:
        cos, sin = qc._rope_tables(512, 128, 1_000_000.0)
        self.assertEqual(cos.shape, (512, 128))
        self.assertEqual(sin.shape, (512, 128))
        self.assertEqual(cos.dtype, np.float16)
        norms = cos.astype(np.float32) ** 2 + sin.astype(np.float32) ** 2
        self.assertLess(float(np.max(np.abs(norms - 1.0))), 2e-3)


if __name__ == "__main__":
    unittest.main()
