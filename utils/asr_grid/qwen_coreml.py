"""Core ML runners for Qwen3-ASR-1.7B conversions in `utils/asr_grid/grid.py` (#64).

Runs compiled `.mlmodelc` packages directly through Apple's Core ML framework via PyObjC
(`pyobjc-framework-CoreML`) with preallocated `MLMultiArray` buffers — no PyTorch, no
transformers, and no `coremltools` (`libcoremlpython.so` in coremltools 9.0 triggers a
Python 3.13 SIGSEGV in `_PyObject_Free` when Core ML E5's `MLE5ExecutionStream` releases
wrapped NumPy inputs on a GCD queue without holding the GIL).

Supports two compiled Core ML conversion layouts:
  - `mattt` (`mattt/qwen3-asr-1.7b-coreml`): 8 s `AudioEncoder.mlmodelc` + block-16 stateful
    `TextDecoder.mlmodelc` (`context_length=1024`; decoder runs on GPU/CPU).
  - `xpchu` (`xpchu/Qwen3-ASR-1.7B-CoreML-ANE`): 8 s `encoder.mlmodelc` + 4-part stateful
    `decoder_part1..4.mlmodelc` (`prefill` T=128 + `decode` T=1, `max_seq=512`, `embeddings.bin`
    fp16; both encoder and decoder run on the Apple Neural Engine via `CPU_AND_NE`).
"""

from __future__ import annotations

import json
import math
import sys
import time
from functools import lru_cache
from pathlib import Path
from typing import Iterable

import numpy as np

REPO = Path(__file__).resolve().parents[2]

SAMPLE_RATE = 16_000
MEL_BINS = 128
FFT_SIZE = 400
HOP_LENGTH = 160
CHUNK_FRAMES = 100
TOKENS_PER_CHUNK = 13
WINDOW_CHUNKS = 8
WINDOW_FRAMES = WINDOW_CHUNKS * CHUNK_FRAMES
WINDOW_TOKENS = WINDOW_CHUNKS * TOKENS_PER_CHUNK
MIN_SAMPLES = 8000

# Default Qwen3-ASR chat prompt token IDs (shared across Qwen3-ASR-1.7B checkpoints).
QWEN_PREFIX_IDS = (151644, 8948, 198, 151645, 198, 151644, 872, 198, 151669)
QWEN_SUFFIX_IDS = (151670, 151645, 198, 151644, 77091, 198)
QWEN_LANG_PREFILL = {
    "en": (11528, 6364, 151704),
    "es": (11528, 15154, 151704),
    "fr": (11528, 8585, 151704),
    "de": (11528, 5938, 151704),
    "zh": (11528, 8453, 151704),
    "ja": (11528, 10769, 151704),
    "ko": (11528, 16134, 151704),
}
QWEN_END_TOKENS = frozenset((151643, 151645))
QWEN_ASR_TEXT_ID = 151704
QWEN_SKIPPED_IDS = frozenset(list(range(151643, 151657)) + list(range(151669, 151704)))


def _hz_to_mel_slaney(freq: np.ndarray | float) -> np.ndarray:
    f_sp = 200.0 / 3.0
    min_log_hz = 1000.0
    min_log_mel = min_log_hz / f_sp
    logstep = math.log(6.4) / 27.0
    freq = np.asarray(freq, dtype=np.float64)
    return np.where(
        freq >= min_log_hz,
        min_log_mel + np.log(np.maximum(freq, 1e-12) / min_log_hz) / logstep,
        freq / f_sp,
    )


def _mel_to_hz_slaney(mels: np.ndarray) -> np.ndarray:
    f_sp = 200.0 / 3.0
    min_log_hz = 1000.0
    min_log_mel = min_log_hz / f_sp
    logstep = math.log(6.4) / 27.0
    mels = np.asarray(mels, dtype=np.float64)
    return np.where(
        mels >= min_log_mel,
        min_log_hz * np.exp(logstep * (mels - min_log_mel)),
        f_sp * mels,
    )


@lru_cache(maxsize=1)
def _mel_filterbank() -> np.ndarray:
    """Slaney-scale, Slaney-normalised 128-bin mel filterbank [128, 201]."""
    n_freqs = FFT_SIZE // 2 + 1
    fft_freqs = np.linspace(0.0, SAMPLE_RATE / 2.0, n_freqs, dtype=np.float64)
    mel_min = float(_hz_to_mel_slaney(0.0))
    mel_max = float(_hz_to_mel_slaney(SAMPLE_RATE / 2.0))
    mel_pts = np.linspace(mel_min, mel_max, MEL_BINS + 2, dtype=np.float64)
    f_pts = _mel_to_hz_slaney(mel_pts)
    f_diff = np.diff(f_pts)
    slopes = f_pts[None, :] - fft_freqs[:, None]
    down_slopes = -slopes[:, :-2] / f_diff[:-1]
    up_slopes = slopes[:, 2:] / f_diff[1:]
    fb = np.maximum(0.0, np.minimum(down_slopes, up_slopes))
    enorm = 2.0 / (f_pts[2 : MEL_BINS + 2] - f_pts[:MEL_BINS])
    fb *= enorm[None, :]
    return fb.T.astype(np.float32)


@lru_cache(maxsize=1)
def _periodic_hann() -> np.ndarray:
    n = np.arange(FFT_SIZE, dtype=np.float64)
    return (0.5 - 0.5 * np.cos(2.0 * math.pi * n / FFT_SIZE)).astype(np.float32)


def whisper_mel_128(samples: np.ndarray) -> tuple[np.ndarray, int]:
    """Compute Whisper / Qwen3-ASR 128-bin log-mel features [128, F] and frame count."""
    pcm = np.asarray(samples, dtype=np.float32).reshape(-1)
    if pcm.size < MIN_SAMPLES:
        pcm = np.pad(pcm, (0, MIN_SAMPLES - pcm.size))
    n_frames = pcm.size // HOP_LENGTH
    pad = FFT_SIZE // 2
    padded = np.pad(pcm, (pad, pad), mode="reflect")
    stride = padded.strides[0]
    frames = np.lib.stride_tricks.as_strided(
        padded, shape=(n_frames, FFT_SIZE), strides=(HOP_LENGTH * stride, stride)
    )
    windowed = frames * _periodic_hann()[None, :]
    spec = np.fft.rfft(windowed, n=FFT_SIZE, axis=-1)
    power = (spec.real ** 2 + spec.imag ** 2).astype(np.float32)
    mel = _mel_filterbank() @ power.T
    log_spec = np.log10(np.maximum(mel, 1e-10))
    log_spec = np.maximum(log_spec, log_spec.max() - 8.0)
    log_spec = (log_spec + 4.0) / 4.0
    return log_spec.astype(np.float32), n_frames


def token_count(frames: int) -> int:
    """Valid audio encoder tokens for `frames` mel frames (13 per 100-frame chunk)."""
    if frames <= 0:
        return 0
    whole, rest = divmod(frames, CHUNK_FRAMES)
    return whole * TOKENS_PER_CHUNK + (rest + 7) // 8


@lru_cache(maxsize=1)
def _gpt2_unicode_to_byte() -> dict[str, int]:
    bs = (
        list(range(ord("!"), ord("~") + 1))
        + list(range(ord("¡"), ord("¬") + 1))
        + list(range(ord("®"), ord("ÿ") + 1))
    )
    cs = list(bs)
    n = 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + n)
            n += 1
    return {chr(c): b for b, c in zip(bs, cs)}


class BPEDetokeniser:
    """Pure-Python GPT-2 byte-level BPE decoder for Qwen3-ASR vocab.json (dict or list)."""

    def __init__(
        self,
        vocab: dict[str, int] | list[str],
        skipped_ids: Iterable[int] = QWEN_SKIPPED_IDS,
        asr_text_id: int = QWEN_ASR_TEXT_ID,
    ):
        if isinstance(vocab, list):
            self.id_to_tok = {i: tok for i, tok in enumerate(vocab)}
        else:
            self.id_to_tok = {int(v): k for k, v in vocab.items()}
        self.skipped = frozenset(int(x) for x in skipped_ids)
        self.asr_text_id = int(asr_text_id)
        self.u2b = _gpt2_unicode_to_byte()

    @classmethod
    def from_file(
        cls,
        vocab_path: Path,
        skipped_ids: Iterable[int] = QWEN_SKIPPED_IDS,
        asr_text_id: int = QWEN_ASR_TEXT_ID,
    ) -> BPEDetokeniser:
        return cls(
            json.loads(vocab_path.read_text(encoding="utf-8")),
            skipped_ids=skipped_ids,
            asr_text_id=asr_text_id,
        )

    def decode(self, ids: Iterable[int]) -> str:
        seq = [int(i) for i in ids]
        if self.asr_text_id in seq:
            seq = seq[seq.index(self.asr_text_id) + 1 :]
        raw = bytearray()
        for tid in seq:
            if tid in self.skipped or tid == self.asr_text_id:
                continue
            tok = self.id_to_tok.get(tid)
            if not tok:
                continue
            for ch in tok:
                b = self.u2b.get(ch)
                if b is not None:
                    raw.append(b)
                else:
                    raw.extend(ch.encode("utf-8"))
        return raw.decode("utf-8", errors="replace").strip()


def _rope_tables(max_seq: int, head_dim: int, theta: float) -> tuple[np.ndarray, np.ndarray]:
    """Precompute float16 RoPE cos/sin tables [max_seq, head_dim] in float32 first."""
    inv_freq = 1.0 / (theta ** (np.arange(0, head_dim, 2, dtype=np.float64) / head_dim))
    pos = np.arange(max_seq, dtype=np.float64)
    angles = np.outer(pos, inv_freq)
    emb = np.concatenate([angles, angles], axis=-1)
    return np.cos(emb).astype(np.float16), np.sin(emb).astype(np.float16)


def _import_coreml():
    try:
        import CoreML
        import Foundation
        import objc
    except ImportError as exc:
        raise SystemExit(
            "Qwen3-ASR Core ML runner requires pyobjc-framework-CoreML "
            "(run with `uv run --with pyobjc-framework-CoreML ...`)."
        ) from exc
    return CoreML, Foundation, objc


def _load_mlmodel(path: Path, compute_units: str, function_name: str | None = None):
    CoreML, Foundation, _ = _import_coreml()
    unit_map = {
        "ALL": CoreML.MLComputeUnitsAll,
        "CPU_AND_GPU": CoreML.MLComputeUnitsCPUAndGPU,
        "CPU_AND_NE": CoreML.MLComputeUnitsCPUAndNeuralEngine,
        "CPU_ONLY": CoreML.MLComputeUnitsCPUOnly,
    }
    cfg = CoreML.MLModelConfiguration.alloc().init()
    cfg.setComputeUnits_(unit_map[compute_units])
    if function_name is not None:
        cfg.setFunctionName_(function_name)
    url = Foundation.NSURL.fileURLWithPath_(str(path))
    model, err = CoreML.MLModel.modelWithContentsOfURL_configuration_error_(url, cfg, None)
    if err is not None or model is None:
        raise RuntimeError(f"Failed to load {path.name} ({compute_units}): {err}")
    return model


def _alloc_multiarray(shape: tuple[int, ...], dtype: np.dtype):
    CoreML, _, _ = _import_coreml()
    dt = np.dtype(dtype)
    ml_dt = {
        np.dtype(np.float16): CoreML.MLMultiArrayDataTypeFloat16,
        np.dtype(np.float32): CoreML.MLMultiArrayDataTypeFloat32,
        np.dtype(np.int32): CoreML.MLMultiArrayDataTypeInt32,
    }[dt]
    ma, err = CoreML.MLMultiArray.alloc().initWithShape_dataType_error_(list(shape), ml_dt, None)
    if err is not None or ma is None:
        raise RuntimeError(f"Failed to allocate MLMultiArray {shape} {dt}: {err}")
    nbytes = int(np.prod(shape)) * dt.itemsize
    view = np.frombuffer(ma.dataPointer().as_buffer(nbytes), dtype=dt).reshape(shape)
    return ma, view


def _read_multiarray(ma, dtype: np.dtype) -> np.ndarray:
    dt = np.dtype(dtype)
    shape = tuple(int(x) for x in ma.shape())
    strides_elems = tuple(int(x) for x in ma.strides())
    expected_c = []
    acc = 1
    for dim in reversed(shape):
        expected_c.append(acc)
        acc *= dim
    expected_c.reverse()
    if strides_elems == tuple(expected_c):
        nbytes = int(np.prod(shape)) * dt.itemsize
        return np.frombuffer(ma.dataPointer().as_buffer(nbytes), dtype=dt).reshape(shape).copy()
    # Non-contiguous Core ML output (e.g. ANE-padded last dimension): respect element strides.
    max_elem = 1 + sum((dim - 1) * st for dim, st in zip(shape, strides_elems) if dim > 0)
    raw = np.frombuffer(ma.dataPointer().as_buffer(max_elem * dt.itemsize), dtype=dt)
    byte_strides = tuple(st * dt.itemsize for st in strides_elems)
    return np.lib.stride_tricks.as_strided(raw, shape=shape, strides=byte_strides).copy()


def _make_provider(mapping: dict[str, object]):
    CoreML, _, _ = _import_coreml()
    prov, err = CoreML.MLDictionaryFeatureProvider.alloc().initWithDictionary_error_(mapping, None)
    if err is not None or prov is None:
        raise RuntimeError(f"Failed to build MLDictionaryFeatureProvider: {err}")
    return prov


def _piece_decoder():
    """Import `PieceDecoder` even when invoked from a grid venv without voice2text installed."""
    repo = str(REPO)
    if repo not in sys.path:
        sys.path.insert(0, repo)
    from v2t.backends import PieceDecoder

    return PieceDecoder


def resolve_model_dir(repo_or_path: str) -> Path:
    """Resolve a local path, grid-models folder, dev cache, or Hugging Face snapshot."""
    direct = Path(repo_or_path).expanduser()
    if direct.is_dir():
        return direct
    slug = repo_or_path.replace("/", "-").lower()
    for base in (
        Path.home() / ".v2t" / "eval" / "grid-models",
        Path.home() / ".v2t-dev" / "v2t-bench" / "cache",
    ):
        for name in (slug, repo_or_path.split("/")[-1]):
            cand = base / name
            if cand.is_dir():
                return cand
    from huggingface_hub import snapshot_download

    try:
        return Path(snapshot_download(repo_or_path, local_files_only=True))
    except Exception:
        return Path(snapshot_download(repo_or_path))


class MatttQwenCoreML:
    """Runner for `mattt/qwen3-asr-1.7b-coreml` (`AudioEncoder.mlmodelc` + `TextDecoder.mlmodelc`)."""

    def __init__(
        self,
        model_dir: Path,
        encoder_units: str = "CPU_AND_NE",
        decoder_units: str = "CPU_AND_GPU",
    ):
        self.model_dir = Path(model_dir)
        self.cfg = json.loads((self.model_dir / "qwen3_asr_config.json").read_text(encoding="utf-8"))
        self.block = int(self.cfg["block_length"])
        self.context = int(self.cfg["context_length"])
        self.hidden = int(self.cfg["hidden_size"])
        self.audio_pad_id = int(self.cfg["special_tokens"]["audio_pad"])
        self.pad_id = int(self.cfg["special_tokens"]["end_of_text"])
        self.end_tokens = frozenset(int(x) for x in self.cfg["end_tokens"])
        self.detok = BPEDetokeniser.from_file(
            self.model_dir / "vocab.json",
            skipped_ids=self.cfg["skipped_token_ids"],
            asr_text_id=self.cfg["special_tokens"]["asr_text"],
        )
        t0 = time.perf_counter()
        self.encoder = _load_mlmodel(self.model_dir / "AudioEncoder.mlmodelc", encoder_units)
        t1 = time.perf_counter()
        self.decoder = _load_mlmodel(self.model_dir / "TextDecoder.mlmodelc", decoder_units)
        t2 = time.perf_counter()
        self.load_times = {"encoder_s": round(t1 - t0, 3), "decoder_s": round(t2 - t1, 3)}

        # Preallocated native MLMultiArray buffers (reused across calls).
        self._ma_mel, self._v_mel = _alloc_multiarray((1, MEL_BINS, WINDOW_FRAMES), np.float32)
        self._ma_mlen, self._v_mlen = _alloc_multiarray((1,), np.int32)
        self._enc_prov = _make_provider({"mel": self._ma_mel, "mel_length": self._ma_mlen})

        self._ma_ids, self._v_ids = _alloc_multiarray((1, self.block), np.int32)
        self._ma_emb, self._v_emb = _alloc_multiarray((1, self.block, self.hidden), np.float32)
        self._ma_pos, self._v_pos = _alloc_multiarray((self.block,), np.int32)
        self._ma_mask, self._v_mask = _alloc_multiarray((1, 1, self.block, self.context), np.float32)
        self._dec_prov = _make_provider(
            {
                "input_ids": self._ma_ids,
                "audio_embeddings": self._ma_emb,
                "position_ids": self._ma_pos,
                "causal_mask": self._ma_mask,
            }
        )
        self._cols = np.arange(self.context, dtype=np.int32)[None, :]
        self._blk_arange = np.arange(self.block, dtype=np.int32)

    def _encode_mel(self, mel: np.ndarray, valid: int) -> np.ndarray:
        outs = []
        for start in range(0, valid, WINDOW_FRAMES):
            length = min(valid - start, WINDOW_FRAMES)
            self._v_mel.fill(0.0)
            self._v_mel[0, :, :length] = mel[:, start : start + length]
            self._v_mlen[0] = length
            res, err = self.encoder.predictionFromFeatures_error_(self._enc_prov, None)
            if err is not None:
                raise RuntimeError(f"AudioEncoder predict failed: {err}")
            ae = _read_multiarray(res.featureValueForName_("audio_embeddings").multiArrayValue(), np.float32)
            outs.append(ae[0, : token_count(length)])
        return np.concatenate(outs, axis=0)

    def _decode_segment(self, wav: np.ndarray, lang: str | None = "en", max_new_tokens: int = 400) -> str:
        _, _, objc = _import_coreml()
        with objc.autorelease_pool():
            return self._decode_segment_inner(wav, lang=lang, max_new_tokens=max_new_tokens)

    def _decode_segment_inner(self, wav: np.ndarray, lang: str | None = "en", max_new_tokens: int = 400) -> str:
        _, _, objc = _import_coreml()
        mel, valid = whisper_mel_128(wav)
        audio_emb = self._encode_mel(mel, valid)
        n_audio = int(audio_emb.shape[0])

        prefix = list(self.cfg["prompt"]["prefix"])
        suffix = list(self.cfg["prompt"]["suffix"])
        if lang and lang in self.cfg["prompt"]["languages"]:
            suffix = suffix + list(self.cfg["prompt"]["languages"][lang]["prefill"])

        prompt_ids = prefix + [self.audio_pad_id] * n_audio + suffix
        prompt_audio = np.zeros((len(prompt_ids), self.hidden), dtype=np.float32)
        prompt_audio[len(prefix) : len(prefix) + n_audio] = audio_emb

        state = self.decoder.newState()
        pos = 0

        def feed(ids: list[int], emb: np.ndarray | None = None) -> int:
            nonlocal pos
            next_tok = self.pad_id
            for s in range(0, len(ids), self.block):
                chunk = ids[s : s + self.block]
                cnt = len(chunk)
                if pos + cnt > self.context:
                    return self.pad_id
                with objc.autorelease_pool():
                    self._v_ids.fill(self.pad_id)
                    self._v_ids[0, :cnt] = chunk
                    self._v_emb.fill(0.0)
                    if emb is not None:
                        self._v_emb[0, :cnt] = emb[s : s + cnt]
                    self._v_pos[:] = np.minimum(pos + self._blk_arange, self.context - 1)
                    self._v_mask[0, 0] = np.where(self._cols > self._v_pos[:, None], -1e4, 0.0)
                    res, err = self.decoder.predictionFromFeatures_usingState_error_(self._dec_prov, state, None)
                    if err is not None:
                        raise RuntimeError(f"TextDecoder predict failed: {err}")
                    tids = _read_multiarray(res.featureValueForName_("token_ids").multiArrayValue(), np.int32)
                    pos += cnt
                    next_tok = int(tids[0, cnt - 1])
            return next_tok

        tok = feed(prompt_ids, prompt_audio)
        generated: list[int] = []
        cap = min(max_new_tokens, max(0, self.context - pos))
        for _ in range(cap):
            if tok in self.end_tokens:
                break
            generated.append(tok)
            tok = feed([tok], None)
        return self.detok.decode(generated)

    def decode(self, wav: np.ndarray, lang: str | None = "en") -> str:
        pcm = np.asarray(wav, dtype=np.float32).reshape(-1)
        if not pcm.size:
            return ""
        if pcm.size <= 35 * SAMPLE_RATE:
            return self._decode_segment(pcm, lang=lang)
        PieceDecoder = _piece_decoder()

        pd = PieceDecoder(
            lambda piece: self._decode_segment(piece, lang=lang),
            SAMPLE_RATE,
            piece_s=28.0,
            search_s=4.0,
            whole_s=35.0,
        )
        pd.add(pcm)
        return pd.finish()


class XpchuQwenCoreMLANE:
    """Runner for `xpchu/Qwen3-ASR-1.7B-CoreML-ANE` (all-ANE encoder + 4-part stateful decoder)."""

    def __init__(
        self,
        model_dir: Path,
        encoder_units: str = "CPU_AND_NE",
        decoder_units: str = "CPU_AND_NE",
    ):
        self.model_dir = Path(model_dir)
        self.cfg = json.loads((self.model_dir / "config.json").read_text(encoding="utf-8"))
        self.hidden = int(self.cfg["hidden_size"])
        self.vocab_size = int(self.cfg["vocab_size"])
        self.head_dim = int(self.cfg["head_dim"])
        self.rope_theta = float(self.cfg["rope_theta"])
        self.max_seq = int(self.cfg["max_seq"])
        self.prefill_len = int(self.cfg["prefill"])
        self.n_parts = int(self.cfg["parts"])
        self.detok = BPEDetokeniser.from_file(self.model_dir / "vocab.json")
        self.rope_cos, self.rope_sin = _rope_tables(self.max_seq, self.head_dim, self.rope_theta)
        self.embeddings = np.memmap(
            self.model_dir / "embeddings.bin",
            dtype=np.float16,
            mode="r",
            shape=(self.vocab_size, self.hidden),
        )

        t0 = time.perf_counter()
        self.encoder = _load_mlmodel(self.model_dir / "encoder.mlmodelc", encoder_units)
        t1 = time.perf_counter()
        self.prefill_parts = [
            _load_mlmodel(self.model_dir / f"decoder_part{i}.mlmodelc", decoder_units, function_name="prefill")
            for i in range(1, self.n_parts + 1)
        ]
        self.decode_parts = [
            _load_mlmodel(self.model_dir / f"decoder_part{i}.mlmodelc", decoder_units, function_name="decode")
            for i in range(1, self.n_parts + 1)
        ]
        t2 = time.perf_counter()
        self.load_times = {"encoder_s": round(t1 - t0, 3), "decoder_s": round(t2 - t1, 3)}

        # Preallocated MLMultiArray buffers for encoder, prefill (T=128), and decode (T=1).
        self._ma_mel, self._v_mel = _alloc_multiarray((1, 1, MEL_BINS, WINDOW_FRAMES), np.float16)
        self._ma_tmask, self._v_tmask = _alloc_multiarray((1, 1, 1, WINDOW_TOKENS), np.float16)
        self._enc_prov = _make_provider({"mel": self._ma_mel, "token_mask": self._ma_tmask})

        self._ma_p_emb, self._v_p_emb = _alloc_multiarray((1, self.prefill_len, self.hidden), np.float16)
        self._ma_p_cos, self._v_p_cos = _alloc_multiarray((1, 1, self.prefill_len, self.head_dim), np.float16)
        self._ma_p_sin, self._v_p_sin = _alloc_multiarray((1, 1, self.prefill_len, self.head_dim), np.float16)
        self._ma_p_amask, self._v_p_amask = _alloc_multiarray((1, 1, self.prefill_len, self.max_seq), np.float16)
        self._ma_p_wmask, self._v_p_wmask = _alloc_multiarray((1, 1, self.max_seq, self.prefill_len), np.float16)

        self._ma_d_emb, self._v_d_emb = _alloc_multiarray((1, 1, self.hidden), np.float16)
        self._ma_d_cos, self._v_d_cos = _alloc_multiarray((1, 1, 1, self.head_dim), np.float16)
        self._ma_d_sin, self._v_d_sin = _alloc_multiarray((1, 1, 1, self.head_dim), np.float16)
        self._ma_d_amask, self._v_d_amask = _alloc_multiarray((1, 1, 1, self.max_seq), np.float16)
        self._ma_d_wmask, self._v_d_wmask = _alloc_multiarray((1, 1, self.max_seq, 1), np.float16)

        self._seq_cols = np.arange(self.max_seq, dtype=np.int32)[None, :]
        self._pf_arange = np.arange(self.prefill_len, dtype=np.int32)

    def _encode_mel(self, mel: np.ndarray, valid: int) -> np.ndarray:
        outs = []
        for start in range(0, valid, WINDOW_FRAMES):
            length = min(valid - start, WINDOW_FRAMES)
            n_tok = token_count(length)
            self._v_mel.fill(0.0)
            self._v_mel[0, 0, :, :length] = mel[:, start : start + length].astype(np.float16)
            self._v_tmask.fill(-10000.0)
            self._v_tmask[0, 0, 0, :n_tok] = 0.0
            res, err = self.encoder.predictionFromFeatures_error_(self._enc_prov, None)
            if err is not None:
                raise RuntimeError(f"encoder predict failed: {err}")
            ae = _read_multiarray(res.featureValueForName_("audio_embeddings").multiArrayValue(), np.float16)
            outs.append(ae[0, :n_tok])
        return np.concatenate(outs, axis=0)

    def _decode_segment(self, wav: np.ndarray, lang: str | None = "en", max_new_tokens: int = 220) -> str:
        _, _, objc = _import_coreml()
        with objc.autorelease_pool():
            return self._decode_segment_inner(wav, lang=lang, max_new_tokens=max_new_tokens)

    def _decode_segment_inner(self, wav: np.ndarray, lang: str | None = "en", max_new_tokens: int = 220) -> str:
        _, _, objc = _import_coreml()
        mel, valid = whisper_mel_128(wav)
        audio_emb = self._encode_mel(mel, valid)

        prefix_ids = list(QWEN_PREFIX_IDS)
        suffix_ids = list(QWEN_SUFFIX_IDS)
        if lang and lang in QWEN_LANG_PREFILL:
            suffix_ids = suffix_ids + list(QWEN_LANG_PREFILL[lang])

        prompt_emb = np.concatenate(
            [
                np.array(self.embeddings[prefix_ids], dtype=np.float16),
                audio_emb,
                np.array(self.embeddings[suffix_ids], dtype=np.float16),
            ],
            axis=0,
        )
        n_prompt = int(prompt_emb.shape[0])
        if n_prompt >= self.max_seq - 2:
            raise ValueError(f"Prompt length {n_prompt} exceeds max_seq {self.max_seq}")

        states = [m.newState() for m in self.decode_parts]

        # Prefill the first n_prompt - 1 tokens in blocks of prefill_len (128), then run the final
        # prompt token through decode (T=1) so logits come from the exact last prompt position.
        pos = 0
        prefill_total = n_prompt - 1
        while pos < prefill_total:
            cnt = min(self.prefill_len, prefill_total - pos)
            with objc.autorelease_pool():
                self._v_p_emb.fill(0.0)
                self._v_p_emb[0, :cnt] = prompt_emb[pos : pos + cnt]
                positions = np.minimum(pos + self._pf_arange, self.max_seq - 1)
                self._v_p_cos[0, 0] = self.rope_cos[positions]
                self._v_p_sin[0, 0] = self.rope_sin[positions]
                self._v_p_amask[0, 0] = np.where(self._seq_cols <= positions[:, None], 0.0, -10000.0).astype(
                    np.float16
                )
                self._v_p_wmask.fill(0.0)
                for i in range(cnt):
                    self._v_p_wmask[0, 0, pos + i, i] = 1.0

                hidden_ma = self._ma_p_emb
                for part_idx, model in enumerate(self.prefill_parts):
                    prov = _make_provider(
                        {
                            "input_embeds": hidden_ma,
                            "rope_cos": self._ma_p_cos,
                            "rope_sin": self._ma_p_sin,
                            "attention_mask": self._ma_p_amask,
                            "write_mask": self._ma_p_wmask,
                        }
                    )
                    res, err = model.predictionFromFeatures_usingState_error_(prov, states[part_idx], None)
                    if err is not None:
                        raise RuntimeError(f"decoder_part{part_idx + 1} prefill failed: {err}")
                    if part_idx < self.n_parts - 1:
                        hidden_ma = res.featureValueForName_("hidden_state").multiArrayValue()
            pos += cnt

        def step_decode(embed_row: np.ndarray, cur_pos: int) -> int:
            with objc.autorelease_pool():
                self._v_d_emb[0, 0] = embed_row
                self._v_d_cos[0, 0, 0] = self.rope_cos[cur_pos]
                self._v_d_sin[0, 0, 0] = self.rope_sin[cur_pos]
                self._v_d_amask.fill(-10000.0)
                self._v_d_amask[0, 0, 0, : cur_pos + 1] = 0.0
                self._v_d_wmask.fill(0.0)
                self._v_d_wmask[0, 0, cur_pos, 0] = 1.0

                hidden_ma = self._ma_d_emb
                logits_ma = None
                for part_idx, model in enumerate(self.decode_parts):
                    prov = _make_provider(
                        {
                            "input_embeds": hidden_ma,
                            "rope_cos": self._ma_d_cos,
                            "rope_sin": self._ma_d_sin,
                            "attention_mask": self._ma_d_amask,
                            "write_mask": self._ma_d_wmask,
                        }
                    )
                    res, err = model.predictionFromFeatures_usingState_error_(prov, states[part_idx], None)
                    if err is not None:
                        raise RuntimeError(f"decoder_part{part_idx + 1} decode failed: {err}")
                    if part_idx < self.n_parts - 1:
                        hidden_ma = res.featureValueForName_("hidden_state").multiArrayValue()
                    else:
                        logits_ma = res.featureValueForName_("logits").multiArrayValue()
                logits = _read_multiarray(logits_ma, np.float16)
                return int(np.argmax(logits[0, 0]))

        tok = step_decode(prompt_emb[n_prompt - 1], pos)
        pos += 1
        generated: list[int] = []
        cap = min(max_new_tokens, max(0, self.max_seq - pos))
        for _ in range(cap):
            if tok in QWEN_END_TOKENS:
                break
            generated.append(tok)
            tok = step_decode(self.embeddings[tok], pos)
            pos += 1
        return self.detok.decode(generated)

    def decode(self, wav: np.ndarray, lang: str | None = "en") -> str:
        pcm = np.asarray(wav, dtype=np.float32).reshape(-1)
        if not pcm.size:
            return ""
        # 24 s = 312 audio tokens, leaving ~180 output tokens inside max_seq=512
        if pcm.size <= 24 * SAMPLE_RATE:
            return self._decode_segment(pcm, lang=lang)
        PieceDecoder = _piece_decoder()

        pd = PieceDecoder(
            lambda piece: self._decode_segment(piece, lang=lang),
            SAMPLE_RATE,
            piece_s=20.0,
            search_s=4.0,
            whole_s=24.0,
        )
        pd.add(pcm)
        return pd.finish()


class QwenCoreMLGridRuntime:
    """`utils/asr_grid/grid.py` runtime adapter for Qwen3-ASR Core ML conversions."""

    uses_mlx = False

    def __init__(self, repo: str, mode: str):
        # Optional fragment overrides compute units, e.g. repo#enc=CPU_AND_NE&dec=CPU_AND_GPU
        base_repo, _, frag = repo.partition("#")
        opts = dict(item.split("=", 1) for item in frag.split("&") if "=" in item)
        folder = resolve_model_dir(base_repo)
        if (folder / "AudioEncoder.mlmodelc").is_dir():
            self.engine = MatttQwenCoreML(
                folder,
                encoder_units=opts.get("enc", "CPU_AND_NE"),
                decoder_units=opts.get("dec", "CPU_AND_GPU"),
            )
        elif (folder / "decoder_part1.mlmodelc").is_dir():
            self.engine = XpchuQwenCoreMLANE(
                folder,
                encoder_units=opts.get("enc", "CPU_AND_NE"),
                decoder_units=opts.get("dec", "CPU_AND_NE"),
            )
        else:
            raise SystemExit(f"Unsupported Qwen3-ASR Core ML layout in {folder}")

    def decode(self, audio: np.ndarray, lang: str = "en") -> str:
        return self.engine.decode(audio, lang=lang)

    def close(self) -> None:
        self.engine = None

    def run(self, clip: dict) -> dict:
        import soundfile as sf

        wav, sr = sf.read(clip["path"], dtype="float32", always_2d=True)
        wav = wav.mean(axis=1)
        if sr != SAMPLE_RATE:
            from scipy.signal import resample_poly

            wav = resample_poly(wav, SAMPLE_RATE, sr).astype(np.float32)
        t0 = time.perf_counter()
        text = self.decode(wav, lang=clip.get("lang") or "en")
        return {"offline": text, "offline_s": round(time.perf_counter() - t0, 4)}
