"""Unit tests for the Qwen3-ASR Core ML runner (utils/asr_grid/qwen_coreml.py, #64)."""

from __future__ import annotations

import contextlib
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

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


class _FakeMultiArray:
    """Minimal Core ML MLMultiArray stand-in backed by a NumPy array."""

    def __init__(self, arr: np.ndarray):
        self.arr = arr

    def shape(self):
        return list(self.arr.shape)

    def strides(self):
        return [s // self.arr.itemsize for s in self.arr.strides]


class _FakeFeatureValue:
    def __init__(self, ma: _FakeMultiArray):
        self._ma = ma

    def multiArrayValue(self):
        return self._ma


class _FakeResult:
    def __init__(self, mapping: dict[str, np.ndarray]):
        self._mapping = {k: _FakeFeatureValue(_FakeMultiArray(v)) for k, v in mapping.items()}

    def featureValueForName_(self, name: str):
        return self._mapping[name]


class _FakeObjC:
    @staticmethod
    @contextlib.contextmanager
    def autorelease_pool():
        yield


def _fake_alloc(shape: tuple[int, ...], dtype: np.dtype):
    arr = np.zeros(shape, dtype=dtype)
    return _FakeMultiArray(arr), arr


def _fake_read(ma: _FakeMultiArray, dtype: np.dtype) -> np.ndarray:
    return ma.arr.astype(dtype, copy=True)


def _fake_provider(mapping: dict[str, object]):
    return dict(mapping)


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
        self.assertEqual(detok.decode([10, 11, qc.QWEN_ASR_TEXT_ID, 20, 21, 151645]), "Café time")
        self.assertEqual(detok.decode([20, 21]), "Café time")
        list_detok = qc.BPEDetokeniser(["Caf" + e_acute, space + "time"])
        self.assertEqual(list_detok.decode([0, 1]), "Café time")

    def test_rope_tables_unit_norm(self) -> None:
        cos, sin = qc._rope_tables(512, 128, 1_000_000.0)
        self.assertEqual(cos.shape, (512, 128))
        self.assertEqual(sin.shape, (512, 128))
        self.assertEqual(cos.dtype, np.float16)
        norms = cos.astype(np.float32) ** 2 + sin.astype(np.float32) ** 2
        self.assertLess(float(np.max(np.abs(norms - 1.0))), 2e-3)

    def test_mattt_stateful_decoder_partial_blocks_eos_and_clip_isolation(self) -> None:
        # Small block=4, context=32 so a 0.5 s clip (7 audio tokens + 2 prefix + 2 suffix = 11 prompt
        # tokens) crosses 3 blocks [4, 4, 3] before transitioning to 1-token autoregressive decode.
        b2u = {b: ch for ch, b in qc._gpt2_unicode_to_byte().items()}
        sp = b2u[0x20]
        vocab = ["<pad>", "hi", sp + "there", "<eos>", "<audio_pad>", "<asr>", "p0", "p1", "s0"]
        cfg = {
            "block_length": 4,
            "context_length": 32,
            "hidden_size": 8,
            "special_tokens": {"audio_pad": 4, "end_of_text": 0, "asr_text": 5},
            "end_tokens": [0, 3],
            "skipped_token_ids": [0, 3, 4, 5, 6, 7, 8],
            "prompt": {
                "prefix": [6, 7],
                "suffix": [8],
                "languages": {"en": {"prefill": [5]}},
            },
        }

        class FakeEncoder:
            def predictionFromFeatures_error_(self, prov, _err):
                out = np.ones((1, qc.WINDOW_TOKENS, 8), dtype=np.float32)
                return _FakeResult({"audio_embeddings": out}), None

        class FakeDecoder:
            def __init__(self):
                self.states_created = 0
                self.calls: list[tuple[int, list[int], list[int]]] = []
                self._script = {0: [1, 2, 3], 1: [2, 3]}

            def newState(self):
                sid = self.states_created
                self.states_created += 1
                return {"id": sid, "step": 0, "seen_positions": []}

            def predictionFromFeatures_usingState_error_(self, prov, state, _err):
                ids = prov["input_ids"].arr[0].tolist()
                pos = prov["position_ids"].arr.tolist()
                self.calls.append((state["id"], ids, pos))
                # Verify causal mask blocks future positions relative to position_ids[0].
                mask = prov["causal_mask"].arr[0, 0]
                assert mask[0, pos[0]] == 0.0
                if pos[0] + 1 < 32:
                    assert mask[0, pos[0] + 1] < -1e3
                out_ids = np.zeros((1, 4), dtype=np.int32)
                # After the 3rd prefill block (pos starts at 8, cnt=3 -> index 2), emit script[0],
                # then each 1-token decode step reads index 0.
                if pos[0] < 8:
                    out_ids[:] = 0
                elif pos[0] == 8:
                    out_ids[0, 2] = self._script[state["id"]][0]
                    state["step"] = 1
                else:
                    idx = state["step"]
                    out_ids[0, 0] = self._script[state["id"]][idx]
                    state["step"] += 1
                return _FakeResult({"token_ids": out_ids}), None

        fake_enc = FakeEncoder()
        fake_dec = FakeDecoder()

        def fake_load(path: Path, _units: str, function_name=None):
            return fake_enc if path.name == "AudioEncoder.mlmodelc" else fake_dec

        with tempfile.TemporaryDirectory() as td:
            mdir = Path(td)
            (mdir / "qwen3_asr_config.json").write_text(json.dumps(cfg))
            (mdir / "vocab.json").write_text(json.dumps(vocab))
            with (
                mock.patch.object(qc, "_import_coreml", return_value=(None, None, _FakeObjC)),
                mock.patch.object(qc, "_load_mlmodel", side_effect=fake_load),
                mock.patch.object(qc, "_alloc_multiarray", side_effect=_fake_alloc),
                mock.patch.object(qc, "_read_multiarray", side_effect=_fake_read),
                mock.patch.object(qc, "_make_provider", side_effect=_fake_provider),
            ):
                eng = qc.MatttQwenCoreML(mdir)
                wav = np.zeros(8000, dtype=np.float32)  # 50 frames -> 7 audio tokens -> 11 prompt tokens
                txt1 = eng.decode(wav, lang="en")
                txt2 = eng.decode(wav, lang="en")

        self.assertEqual(txt1, "hi there")
        self.assertEqual(txt2, "there")
        # Fresh MLState created per clip (strict state isolation).
        self.assertEqual(fake_dec.states_created, 2)
        # Clip 0: prefill blocks at pos 0, 4, 8 (partial cnt=3), then decode steps at pos 11, 12.
        clip0_starts = [pos[0] for sid, _ids, pos in fake_dec.calls if sid == 0]
        self.assertEqual(clip0_starts, [0, 4, 8, 11, 12])
        # Clip 1 starts cleanly back at pos 0.
        clip1_starts = [pos[0] for sid, _ids, pos in fake_dec.calls if sid == 1]
        self.assertEqual(clip1_starts, [0, 4, 8, 11])

    def test_xpchu_stateful_decoder_partial_prefill_decode_handoff_and_isolation(self) -> None:
        # Small prefill=4, max_seq=40, parts=2, hidden=8, head_dim=4, vocab=16.
        # Prompt = 9 prefix + 7 audio (0.5 s clip) + 9 suffix = 25 tokens -> prefill_total=24
        # (Wait: use a 9-frame? No, whisper_mel_128 pads to 50 frames -> 7 audio tokens -> 25 prompt tokens;
        # make prefill=10 so prefill_total=24 runs blocks [10, 10, 4] crossing a partial block boundary,
        # then position 24 runs via decode T=1!).
        b2u = {b: ch for ch, b in qc._gpt2_unicode_to_byte().items()}
        sp = b2u[0x20]
        vocab_size = 16
        # Use tiny vocab + patched prompt constants so embeddings.bin stays tiny (16 x 8 fp16).
        vocab = {"hello": 1, sp + "ane": 2, "<eos>": 3}
        cfg = {
            "hidden_size": 8,
            "vocab_size": vocab_size,
            "head_dim": 4,
            "rope_theta": 10000.0,
            "max_seq": 40,
            "prefill": 4,
            "parts": 2,
        }

        class FakeEncoder:
            def predictionFromFeatures_error_(self, _prov, _err):
                out = np.ones((1, qc.WINDOW_TOKENS, 8), dtype=np.float16)
                return _FakeResult({"audio_embeddings": out}), None

        class FakePart:
            def __init__(self, part_idx: int, fn: str, script_by_clip: dict[int, list[int]]):
                self.part_idx = part_idx
                self.fn = fn
                self.script_by_clip = script_by_clip
                self.state_count = 0
                self.prefill_counts: list[tuple[int, int]] = []
                self.decode_positions: list[tuple[int, int]] = []

            def newState(self):
                sid = self.state_count
                self.state_count += 1
                return {"clip": sid, "gen_idx": 0, "written": set()}

            def predictionFromFeatures_usingState_error_(self, prov, state, _err):
                wmask = prov["write_mask"].arr[0, 0]  # [max_seq, T]
                written = [int(p) for p in np.where(wmask.sum(axis=1) > 0.5)[0]]
                if self.fn == "prefill":
                    self.prefill_counts.append((state["clip"], len(written)))
                    state["written"].update(written)
                    return _FakeResult({"hidden_state": prov["input_embeds"].arr.copy()}), None
                assert len(written) == 1
                pos = written[0]
                self.decode_positions.append((state["clip"], pos))
                state["written"].add(pos)
                if self.part_idx == 1:
                    return _FakeResult({"hidden_state": prov["input_embeds"].arr.copy()}), None
                logits = np.full((1, 1, vocab_size), -10.0, dtype=np.float16)
                tok = self.script_by_clip[state["clip"]][state["gen_idx"]]
                state["gen_idx"] += 1
                logits[0, 0, tok] = 10.0
                return _FakeResult({"logits": logits}), None

        script = {0: [1, 2, 3], 1: [2, 3]}
        fake_enc = FakeEncoder()
        parts = {
            (1, "prefill"): FakePart(1, "prefill", script),
            (2, "prefill"): FakePart(2, "prefill", script),
            (1, "decode"): FakePart(1, "decode", script),
            (2, "decode"): FakePart(2, "decode", script),
        }

        def fake_load(path: Path, _units: str, function_name=None):
            if path.name == "encoder.mlmodelc":
                return fake_enc
            idx = int(path.name.replace("decoder_part", "").replace(".mlmodelc", ""))
            return parts[(idx, function_name)]

        with tempfile.TemporaryDirectory() as td:
            mdir = Path(td)
            (mdir / "config.json").write_text(json.dumps(cfg))
            (mdir / "vocab.json").write_text(json.dumps(vocab))
            np.zeros((vocab_size, 8), dtype=np.float16).tofile(mdir / "embeddings.bin")
            with (
                mock.patch.object(qc, "QWEN_PREFIX_IDS", (0, 4)),
                mock.patch.object(qc, "QWEN_SUFFIX_IDS", (5,)),
                mock.patch.object(qc, "QWEN_LANG_PREFILL", {"en": (6,)}),
                mock.patch.object(qc, "QWEN_END_TOKENS", frozenset((3,))),
                mock.patch.object(qc, "QWEN_SKIPPED_IDS", frozenset((0, 3, 4, 5, 6))),
                mock.patch.object(qc, "_import_coreml", return_value=(None, None, _FakeObjC)),
                mock.patch.object(qc, "_load_mlmodel", side_effect=fake_load),
                mock.patch.object(qc, "_alloc_multiarray", side_effect=_fake_alloc),
                mock.patch.object(qc, "_read_multiarray", side_effect=_fake_read),
                mock.patch.object(qc, "_make_provider", side_effect=_fake_provider),
            ):
                eng = qc.XpchuQwenCoreMLANE(mdir)
                # 0.5 s -> 7 audio + 2 prefix + 2 suffix = 11 prompt tokens -> prefill_total=10 ->
                # prefill blocks [4, 4, 2] (partial block!) then pos 10 via decode T=1!
                wav = np.zeros(8000, dtype=np.float32)
                txt1 = eng.decode(wav, lang="en")
                txt2 = eng.decode(wav, lang="en")

        self.assertEqual(txt1, "hello ane")
        self.assertEqual(txt2, "ane")
        self.assertEqual(parts[(1, "decode")].state_count, 2)
        self.assertEqual(parts[(2, "decode")].state_count, 2)
        self.assertEqual(
            [cnt for c, cnt in parts[(1, "prefill")].prefill_counts if c == 0],
            [4, 4, 2],
        )
        # Final prompt token at pos 10 + 2 generated tokens before EOS at pos 11, 12.
        self.assertEqual(
            [pos for c, pos in parts[(2, "decode")].decode_positions if c == 0],
            [10, 11, 12],
        )
        # Second clip gets fresh state starting back at pos 10.
        self.assertEqual(
            [pos for c, pos in parts[(2, "decode")].decode_positions if c == 1],
            [10, 11],
        )

    def test_long_clip_imports_piece_decoder_without_installed_v2t_on_sys_path(self) -> None:
        # Simulate a separate grid venv that only has utils/asr_grid on sys.path (not the repo root).
        code = f"""
import sys, numpy as np
sys.path = [p for p in sys.path if {str(REPO)!r} not in p]
sys.path.insert(0, {str(REPO / 'utils/asr_grid')!r})
import qwen_coreml as qc

# Exercise both long-clip paths (>35 s for Mattt, >24 s for Xpchu) with stubbed _decode_segment.
mattt = object.__new__(qc.MatttQwenCoreML)
mattt._decode_segment = lambda piece, lang="en": f"m({{len(piece)}})"
xpchu = object.__new__(qc.XpchuQwenCoreMLANE)
xpchu._decode_segment = lambda piece, lang="en": f"x({{len(piece)}})"

out_m = mattt.decode(np.zeros(40 * qc.SAMPLE_RATE, dtype=np.float32), lang="en")
out_x = xpchu.decode(np.zeros(30 * qc.SAMPLE_RATE, dtype=np.float32), lang="en")
assert out_m.count("m(") >= 2, out_m
assert out_x.count("x(") >= 2, out_x
print("OK", out_m, "|", out_x)
"""
        proc = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, cwd="/tmp")
        self.assertEqual(proc.returncode, 0, f"stdout={proc.stdout}\nstderr={proc.stderr}")
        self.assertIn("OK", proc.stdout)


if __name__ == "__main__":
    unittest.main()
