"""ASR model grid: which speech-to-text model should v2t run, and should it stream?

Maintainer-only, not packaged. One cell = one system on one clip set, run in the
environment that has that system's runtime; cells resume where they stopped.

    python grid.py prepare                                   # build the clip-set manifests
    python grid.py run --system parakeet-v3 --set wispr      # one cell
    python grid.py report                                    # every finished cell, one table

Sets: `wispr` (your own dictations, from the Wispr Flow bench export; no labels),
`ls-clean` / `ls-other` (LibriSpeech test, labelled, English) and `fleurs-es`
(FLEURS es_419 test, labelled, Spanish), 150 clips each, seeded, plus the meeting and
earnings-call sets of fetch_noisy.py. `<set>-full` is the whole test split, for a model on
the shortlist. Labelled sets get a real WER, counted the Open ASR Leaderboard's way
(`oasr/`), with a 95% interval from resampling clips. The `wispr` set has no ground truth (Wispr's own text is not truth), so each
system is scored against the leave-one-out medoid of every other system's transcript:
the transcript the rest agree with most. Wispr votes through its API run
(`wispr-flow-api`), never through the text its app stored.

Latency is the wait after the hotkey is released: the whole-file decode for an offline
system; for a streaming one, the final push plus flush after everything before it was
fed and drained. Streaming cells also report the real-time factor (compute / audio),
which must stay under 1 to keep up live.

Everything written goes under ~/.v2t/eval/grid (owner-only): manifests, per-clip
results with transcripts, and the report, which carries numbers only. Models load
offline from the Hugging Face cache (HF_HUB_OFFLINE=1); nothing is downloaded here.
"""

from __future__ import annotations

import argparse
import importlib
import io
import json
import os
import random
import shutil
import subprocess
import sys
import tarfile
import time
from datetime import date
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))  # oasr/, also when imported as a package

os.environ.setdefault("HF_HUB_OFFLINE", "1")

REPO = Path(__file__).resolve().parents[2]
EVAL = Path.home() / ".v2t/eval"
GRID = EVAL / "grid"
SETS = GRID / "sets"
RESULTS = GRID / "results"
LIBRISPEECH = EVAL / "labelled/LibriSpeech"
FLEURS_ES = EVAL / "labelled/fleurs/es_419"
NOISY = ("ami-sdm", "ami-ihm", "earnings22", "earnings22-aa")  # fetch_noisy.py, EVAL/labelled/<set>
# fetch_transit.py's ls-clean clips mixed with transit and street noise (transit-<snr>) or
# with London Underground recordings (tube-<snr>), and denoise_transit.py's copies of the
# transit sets (transit-<snr>-<denoiser>), EVAL/labelled/<set>
TRANSIT = ("transit-*", "tube-*")
BOOTSTRAP = 2000  # resamples for each labelled row's 95% interval
WISPR = EVAL / "wisprflow"
VOICEARENA = Path(os.environ.get("V2T_VOICEARENA", EVAL / "voicearena")).expanduser()  # voicearena.py
DEFAULT = "parakeet-v3-coreml"  # what v2t ships on the Mac: the report compares every system with it
SAMPLE = 150
SEED = 20260929
SAMPLE_RATE = 16000
STREAM_FEED_S = 0.5  # audio handed to a streaming session between drains
TAKEOVER_S = 60  # v2t took the streamed text from here up (now backends.WHOLE_FILE_S)
CHUNK_S = 30  # the `chunked` pass: decode each ~30 s piece while recording
CHUNK_SEARCH_S = 5  # cut at the quietest 100 ms within this many seconds of the mark
# Whole-file Parakeet attention grows with the square of the length: measured
# 2026-10-14, 6.8 GB at 336 s and over 18 GB (31 GB unchecked, which took the Mac
# down) at 738 s. Clips longer than this (eight `wispr` dictations, ls-long's
# longest) go through the runtime's own long-file chunking, in pieces this long,
# for the systems added from 2026-10-14; the earlier rows decoded them whole.
WHOLE_FILE_MAX_S = 300

# name -> runtime, repository, mode. `offline` decodes the whole clip after
# release; `hacky` is v2t as shipped (Parakeet's local-attention stream, 5 s
# pushes, streamed text taken from 60 s up); `stream` is a natively streaming
# session fed as the audio arrives.
SYSTEMS = {
    "parakeet-v3": ("parakeet-mlx", "mlx-community/parakeet-tdt-0.6b-v3", "hacky"),
    "parakeet-ultra": ("parakeet-mlx", "selcukkubur/parakeet-ultra-mlx", "hacky"),
    # v2t's opt-in parakeet-coreml decode: FluidAudio's Parakeet v3 Core ML files on
    # the Neural Engine (v2t/coreml.py), whole-file; the repo is where they come from
    "parakeet-v3-coreml": (
        "parakeet-coreml",
        "FluidInference/parakeet-tdt-0.6b-v3-coreml",
        "offline",
    ),
    "whisper-turbo": ("mlx-whisper", "mlx-community/whisper-large-v3-turbo", "offline"),
    "nemotron-3.5-stream": (
        "mlx-audio",
        "mlx-community/nemotron-3.5-asr-streaming-0.6b",
        "stream",
    ),
    "voxtral-rt-4bit": (
        "mlx-audio",
        "mlx-community/Voxtral-Mini-4B-Realtime-2602-4bit",
        "stream",
    ),
    "qwen3-asr-1.7b": ("mlx-audio", "mlx-community/Qwen3-ASR-1.7B-bf16", "offline"),
    "qwen3-asr-1.7b-8bit": (
        "mlx-audio",
        "mlx-community/Qwen3-ASR-1.7B-8bit",
        "offline",
    ),
    # the same weights as parakeet-v3 and whisper-turbo, through mlx-audio's own
    # implementations: could one package replace parakeet-mlx and mlx-whisper?
    "parakeet-v3-mlxaudio": (
        "mlx-audio",
        "mlx-community/parakeet-tdt-0.6b-v3",
        "offline",
    ),
    "whisper-turbo-mlxaudio": (
        "mlx-audio",
        "mlx-community/whisper-large-v3-turbo",
        "offline",
    ),
    # Cohere Transcribe 03-2026 (2B, Apache-2.0), told the clip's language. mlx-audio
    # reads the original Transformers checkpoint; CohereLabs gates it behind a login,
    # so this is an ungated mirror (same weights hash as a second mirror, same
    # config and tokenizer as the original). The MLX conversions on the Hub
    # (beshkenadze/*, mlx-community/*) use mlx-audio-swift or mlx-speech tensor
    # names, which mlx-audio's Python loader silently leaves unloaded.
    "cohere-transcribe": (
        "mlx-audio",
        "viethang/cohere-transcribe-03-2026",
        "offline",
    ),
    # ...decoding only the speech: Cohere loops on silence ("the world is a world of
    # peace" for 13k characters, 2026-10-24 read-through), so this cuts each clip into
    # speech segments first (speech_segments) and joins their texts
    "cohere-transcribe-vad": (
        "mlx-audio",
        "viethang/cohere-transcribe-03-2026#vad",
        "offline",
    ),
    # Moondream's ternary (1.58-bit) Parakeet v3, 178 MB
    "parakeet-redux": ("mlx-audio", "moondream/parakeet-redux", "offline"),
    # NVIDIA's English Parakeet Unified, offline (full-context) mode only, from the
    # fp32 MLX conversion cast to bf16 like every other parakeet-mlx row
    "parakeet-unified-en": (
        "parakeet-mlx",
        "littlebearlabs/parakeet-unified-en-0.6b-mlx",
        "offline",
    ),
    # NVIDIA's Nemotron-Labs Unified ASR 0.6B (25 European languages, the multilingual
    # Parakeet Unified) on Core ML through FluidAudio's Swift managers (fa_helper):
    # no MLX conversion exists. Told each clip's language as its prompt (en, es), the
    # offline encoder in fp16 (FluidAudio's CLI default for it) and int8 (half the
    # download), with the model's own language ID (`auto`), and streaming at 1.12 s
    # and 0.56 s latency (chunk + right context; the left context is 5.6 s)
    "nemotron-unified": (
        "fluidaudio",
        "FluidInference/nemotron-labs-unified-asr-0.6b-coreml#precision=fp16",
        "offline",
    ),
    "nemotron-unified-int8": (
        "fluidaudio",
        "FluidInference/nemotron-labs-unified-asr-0.6b-coreml#precision=int8",
        "offline",
    ),
    "nemotron-unified-auto": (
        "fluidaudio",
        "FluidInference/nemotron-labs-unified-asr-0.6b-coreml#precision=fp16&lang=auto",
        "offline",
    ),
    "nemotron-unified-stream-1.12": (
        "fluidaudio",
        "FluidInference/nemotron-labs-unified-asr-0.6b-coreml#precision=fp16&context=70,7,7",
        "stream",
    ),
    "nemotron-unified-stream-0.56": (
        "fluidaudio",
        "FluidInference/nemotron-labs-unified-asr-0.6b-coreml#precision=fp16&context=70,2,5",
        "stream",
    ),
    # the same Parakeet v3 files as parakeet-v3-coreml through FluidAudio's own Swift
    # decode, as the iPhone runs them: Nemotron Unified's like-for-like runtime
    "parakeet-v3-fluidaudio": (
        "fluidaudio",
        "FluidInference/parakeet-tdt-0.6b-v3-coreml",
        "offline",
    ),
    # NeMo reference checkpoints, from local files only.
    "ribbon-1": ("nemo", "OpenWhispr/ribbon-1", "offline"),
    "transcribepsy2": ("nemo", "qvac/TranscribePsy2-0.6B", "offline"),
    "transcribepsy2-clean": ("nemo", "qvac/TranscribePsy2-0.6B#clean", "offline"),
    # Parakeet v3 fine-tunes. Ribbon's two archives contain distinct, pre-folded
    # weights, not a prompt switch. TranscribePsy2's Core ML export is verbatim only.
    "ribbon-1-coreml": ("fluidaudio", "OpenWhispr/ribbon-1", "offline"),
    "ribbon-1-coreml-clean": ("fluidaudio", "OpenWhispr/ribbon-1#transcript=clean", "offline"),
    "transcribepsy2-coreml": ("fluidaudio", "Landgrafchik/transcribepsy2-0.6b-coreml", "offline"),
    # Parakeet v3 through v2t's own decode in Swift (utils/swift_engine, #370): the
    # same cuts, windows and greedy decoding as parakeet-v3-coreml, without Python
    "parakeet-v3-swift": (
        "swift-engine",
        "FluidInference/parakeet-tdt-0.6b-v3-coreml",
        "offline",
    ),
    # Fermion's Parakeet v3 retrained at ~2.1 bits (164 MB), English only, through
    # its own MLX runtime (fermion-research, on mlx-audio's Parakeet graph) at its
    # defaults, which dequantise the encoder to fp16 after load...
    "phonon-2": ("fermion", "FermionResearch/Phonon-2", "offline"),
    # ...and with the encoder kept packed (FERMION_P2_FAST=tdt16, its bit-exact
    # path): the memory a phone would need
    "phonon-2-packed": ("fermion", "FermionResearch/Phonon-2#tdt16", "offline"),
    # Underdog Bark 3.0 (ConwayResearch, 2026-10-21): Parakeet v3 retrained through
    # Parakeet Ultra and packed into a 163 MB `model.bark`, English only. MLX runs it
    # through mlx-audio's Parakeet graph as its own bark_mlx.py does (unpacked to
    # fp16, or 4-bit affine); Core ML through its bark_coreml.py (encoder on the
    # Neural Engine, numpy TDT decoder, audio over 15 s cut at pauses)
    "bark-3.0": ("bark", "ConwayResearch/Underdog-Bark-3.0#mlx-16", "offline"),
    "bark-3.0-4bit": ("bark", "ConwayResearch/Underdog-Bark-3.0#mlx-4", "offline"),
    "bark-3.0-coreml": ("bark", "ConwayResearch/Underdog-Bark-3.0#coreml-ane", "offline"),
    # ...and Bark 3.0 Pro, the full-precision member (bf16 safetensors, 1.25 GB)
    "bark-3.0-pro": ("bark", "ConwayResearch/Underdog-Bark-3.0-Pro#mlx-16", "offline"),
    "bark-3.0-pro-4bit": ("bark", "ConwayResearch/Underdog-Bark-3.0-Pro#mlx-4", "offline"),
    # Pro's Core ML files have FluidAudio's Parakeet v3 layout and inputs, so v2t's
    # own parakeet-coreml decode runs them unchanged (encoder: its default full15)
    "bark-3.0-pro-coreml": ("parakeet-coreml", "ConwayResearch/Underdog-Bark-3.0-Pro", "offline"),
    # ...Bark 3.0 Plus (180 MB, a more accurate packing), and Bark 3.0 Clean, Plus
    # trained to drop fillers, false starts and repeats (verbatim references count
    # every one it drops against it)
    "bark-3.0-plus": ("bark", "ConwayResearch/Underdog-Bark-3.0-Plus#mlx-16", "offline"),
    "bark-3.0-plus-coreml": ("bark", "ConwayResearch/Underdog-Bark-3.0-Plus#coreml-ane", "offline"),
    "bark-3.0-clean": ("bark", "ConwayResearch/Underdog-Bark-3.0-Clean#mlx-16", "offline"),
    # Parakeet v3 as v2t's `parakeet` backend loads it since 0.5.15 (8-bit), whole-file
    "parakeet-v3-8bit": ("parakeet-mlx", "mlx-community/parakeet-tdt-0.6b-v3#8bit", "offline"),
    # Cohere Transcribe 2 Nano (7 Dec 2026, 456M, Apache-2.0) through transformers, as its
    # model card runs it; MLX conversions exist but mlx-audio 0.5.7 has no cohere_asr_v2 (#275)
    "cohere-transcribe-2-nano": ("transformers", "CohereLabs/cohere-transcribe-2.0-nano", "offline"),
    # ...in its clean mode (transcript_mode="clean": fillers and repeated words left out, which
    # its card says suits dictation), and the 2B Cohere Transcribe 2 both ways
    "cohere-transcribe-2-nano-clean": ("transformers", "CohereLabs/cohere-transcribe-2.0-nano#clean", "offline"),
    "cohere-transcribe-2": ("transformers", "CohereLabs/cohere-transcribe-2.0", "offline"),
    "cohere-transcribe-2-clean": ("transformers", "CohereLabs/cohere-transcribe-2.0#clean", "offline"),
    "cohere-transcribe-2-coreml": (
        "fluidaudio", "FluidInference/cohere-transcribe-2.0-coreml#precision=f16", "offline",
    ),
    "cohere-transcribe-2-coreml-clean": (
        "fluidaudio", "FluidInference/cohere-transcribe-2.0-coreml#precision=f16&transcript=clean", "offline",
    ),
    # FluidInference's Core ML port of Nano through FluidAudio's CoherePipeline
    # (fa_helper), encoder and decoder on the Neural Engine, as an iPhone would run it:
    # the INT8 encoder (q8/, 345 MB) a phone would ship, and the fp16 one (f16/, 685 MB);
    # both with the fp16 decoder, told the clip's language, verbatim
    "cohere-transcribe-2-nano-coreml": (
        "fluidaudio",
        "FluidInference/cohere-transcribe-2.0-nano-coreml#precision=q8",
        "offline",
    ),
    # ...the INT8 one in its clean mode, as the transformers rows above have it
    "cohere-transcribe-2-nano-coreml-clean": (
        "fluidaudio",
        "FluidInference/cohere-transcribe-2.0-nano-coreml#precision=q8&transcript=clean",
        "offline",
    ),
    "cohere-transcribe-2-nano-coreml-f16": (
        "fluidaudio",
        "FluidInference/cohere-transcribe-2.0-nano-coreml#precision=f16",
        "offline",
    ),
    # Qwen3-ASR 1.7B Core ML ports (#64): mattt (2.36 GB, 8 s encoder + block-16 GPU decoder,
    # ctx=1024) and xpchu (2.67 GB, 8 s encoder + 4-part all-ANE decoder, ctx=512).
    "qwen3-asr-1.7b-coreml": (
        "qwen-coreml",
        "mattt/qwen3-asr-1.7b-coreml#enc=CPU_AND_NE&dec=CPU_AND_GPU",
        "offline",
    ),
    "qwen3-asr-1.7b-coreml-ane": (
        "qwen-coreml",
        "xpchu/Qwen3-ASR-1.7B-CoreML-ANE#enc=CPU_AND_NE&dec=CPU_AND_NE",
        "offline",
    ),
    # Wispr Flow's cloud service through the desktop app's own gRPC route, run by
    # .ignored_scripts/wispr_api.py, local only (not `run`): one request per clip after release
    "wispr-flow-api": ("wispr-cloud", "flow_api.v1.TranscriptionService/Transcribe", "offline"),
}
ENGLISH_ONLY = {"parakeet-unified-en", "phonon-2", "phonon-2-packed"} | {
    s for s in SYSTEMS if s.startswith("bark-")
}  # no fleurs-es

# `race` also takes `<system>@<git ref>` for a parakeet-coreml system: the same system
# through v2t's code as it was at that commit, to time a change before and after in one
# process. The old package is unpacked under $V2T_HOME (required, so nothing lands in
# ~/.v2t) as `v2t_<sha>`, and models it compiles go to its own home beside it.
AT = "@"


def split_system(system: str) -> tuple[str, str]:
    """(grid system, git ref or "") for `<system>` or `<system>@<ref>`."""
    base, _, ref = system.partition(AT)
    return base, ref


def commit_of(ref: str) -> str:
    """The full commit sha git `ref` names in this repository."""
    return subprocess.run(
        ["git", "-C", str(REPO), "rev-parse", "--verify", f"{ref}^{{commit}}"],
        check=True, capture_output=True, text=True,
    ).stdout.strip()


def pinned_system(system: str) -> str:
    """`<system>@<full sha>` for `<system>@<ref>`, so a ref such as origin/main names a
    file (rows go to `<system>.jsonl.<tag>`) and the rows say which commit ran."""
    base, ref = split_system(system)
    return f"{base}{AT}{commit_of(ref)}" if ref else system


def v2t_at(ref: str) -> str:
    """Import name of v2t's package as it was at git `ref`, unpacked under $V2T_HOME."""
    home = os.environ.get("V2T_HOME")
    if not home:
        raise SystemExit(f"<system>{AT}{ref} needs V2T_HOME set to a throwaway folder")
    sha = commit_of(ref)
    name = f"v2t_{sha[:12]}"
    root = Path(home).expanduser() / "v2t-at"
    if not (root / name / "__init__.py").exists():
        partial = root / f"{name}.partial"
        shutil.rmtree(partial, ignore_errors=True)
        partial.mkdir(parents=True)
        archive = subprocess.run(
            ["git", "-C", str(REPO), "archive", sha, "v2t"], check=True, capture_output=True
        ).stdout
        with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
            tar.extractall(partial, filter="data")
        (partial / "v2t").rename(root / name)
        partial.rmdir()
    if str(root) not in sys.path:
        sys.path.insert(0, str(root))
    importlib.import_module(name)
    _own_buffer_calls(name)
    return name


def _own_buffer_calls(package: str) -> None:
    """Give an older v2t's `backends` its own PyObject_GetBuffer and PyBuffer_Release.

    Each v2t sets argtypes on ctypes.pythonapi's function objects, which every module
    shares, naming its own Py_buffer structure; with two versions loaded the second one's
    argtypes make the first one's calls fail with a ctypes.ArgumentError."""
    import ctypes

    old = importlib.import_module(f"{package}.backends")
    if not hasattr(old, "_PyBuffer"):
        return
    api = ctypes.PyDLL(None)
    old._get_buffer = api.PyObject_GetBuffer
    old._get_buffer.argtypes = [ctypes.py_object, ctypes.POINTER(old._PyBuffer), ctypes.c_int]
    old._release_buffer = api.PyBuffer_Release
    old._release_buffer.argtypes = [ctypes.POINTER(old._PyBuffer)]
    current = sys.modules.get("v2t.backends")
    if current is not None and hasattr(current, "_PyBuffer"):
        ctypes.pythonapi.PyObject_GetBuffer.argtypes = [
            ctypes.py_object, ctypes.POINTER(current._PyBuffer), ctypes.c_int
        ]
        ctypes.pythonapi.PyBuffer_Release.argtypes = [ctypes.POINTER(current._PyBuffer)]


# --- text -------------------------------------------------------------------

def normalise(text: str | None, lang: str) -> list[str]:
    """The Open ASR Leaderboard's normalised words (oasr/, its code at a pinned commit)."""
    from oasr import normalise as leaderboard_normalise

    return leaderboard_normalise(text, lang)


def edits(ref: list[str], hyp: list[str], lang: str = "en") -> int:
    """Word errors between two normalised word lists, aligned as the leaderboard aligns them:
    a compound split differently ("to night" against "tonight") costs nothing."""
    from oasr import edits as leaderboard_edits

    return leaderboard_edits(ref, hyp, lang)


def private_dir(path: Path) -> Path:
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    path.chmod(0o700)
    return path


def read_jsonl(path: Path) -> list[dict]:
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line]


# --- clip sets ----------------------------------------------------------------


def prepare() -> None:
    private_dir(SETS)
    sets = {"wispr": wispr_set()}
    # each split only where it was downloaded (fetch_transit.py fetches test-clean alone)
    for split, name in (("test-clean", "ls-clean"), ("test-other", "ls-other")):
        if (LIBRISPEECH / split).is_dir():
            sets[name] = librispeech_set(split)
            sets[f"{name}-full"] = librispeech_set(split, None)
    if all((LIBRISPEECH / split).is_dir() for split in ("test-clean", "test-other")):
        sets["ls-long"] = librispeech_long_set()
    if FLEURS_ES.exists():
        sets["fleurs-es"] = fleurs_set()
        sets["fleurs-es-full"] = fleurs_set(None)
    for name in NOISY:
        root = EVAL / "labelled" / name
        if (root / "transcripts.tsv").exists() or (root / "chunks.tsv").exists():
            sets[name] = noisy_set(name)
        if (root / "transcripts-full.tsv").exists():
            sets[f"{name}-full"] = noisy_set(name, full=True)
    for root in sorted(p for pattern in TRANSIT for p in (EVAL / "labelled").glob(pattern)):
        if (root / "noise.tsv").exists():  # written last, so the set is complete
            sets[root.name] = noisy_set(root.name)
    if (VOICEARENA / "meta.csv").exists():
        sets["voicearena"] = voicearena_set()
    for name, clips in sets.items():
        path = SETS / f"{name}.jsonl"
        path.write_text("".join(json.dumps(c) + "\n" for c in clips))
        path.chmod(0o600)
        hours = sum(c["duration_s"] for c in clips) / 3600
        print(f"{name}: {len(clips)} clips, {hours:.2f} h -> {path}")


def _duration(path: Path) -> float:
    import soundfile as sf

    return sf.info(str(path)).duration


def wispr_set() -> list[dict]:
    """Every exported Wispr clip, with the text Wispr's app stored for it (`wispr_asr`).

    That text is Wispr's final output, often already formatted and on fallback
    dictations cut to the last sentence (2026-10-24 read-through), so it is scored by
    `score_wispr_flow` but never votes in the consensus.
    """
    meta = {c["id"]: c for c in read_jsonl(WISPR / "results.jsonl")}
    clips = []
    for wav in sorted((WISPR / "audio").glob("*.wav")):
        clips.append(
            {
                "id": wav.stem,
                "path": str(wav),
                "duration_s": round(_duration(wav), 3),
                "lang": "en",
                "text": None,
                "wispr_asr": meta.get(wav.stem, {}).get("wispr_asr"),
            }
        )
    return clips


def librispeech_set(split: str, sample: int | None = SAMPLE) -> list[dict]:
    rows = []
    for trans in sorted((LIBRISPEECH / split).rglob("*.trans.txt")):
        for line in trans.read_text().splitlines():
            utt, text = line.split(" ", 1)
            rows.append((utt, trans.parent / f"{utt}.flac", text))
    random.Random(SEED).shuffle(rows)
    return [
        {
            "id": utt,
            "path": str(path),
            "duration_s": round(_duration(path), 3),
            "lang": "en",
            "text": text,
        }
        for utt, path, text in sorted(rows[:sample])
    ]


def librispeech_long_set() -> list[dict]:
    """Labelled long clips: consecutive utterances of one chapter joined into one file.

    Every other labelled clip is under 60 s, so v2t's 60 s rule never fires on them.
    These, 60 to 300 s like the long dictations, put the stream and the chunk pass
    against a real reference. 20 chapters from each test split, seeded.
    """
    import soundfile as sf

    out_dir = private_dir(SETS / "ls-long")
    rng = random.Random(SEED)
    clips = []
    for split in ("test-clean", "test-other"):
        chapters = sorted(p for p in (LIBRISPEECH / split).glob("*/*") if p.is_dir())
        for chapter in sorted(rng.sample(chapters, 20)):
            target = rng.uniform(60, 300)
            trans = next(chapter.glob("*.trans.txt"))
            audio, texts = [], []
            for line in trans.read_text().splitlines():
                utt, text = line.split(" ", 1)
                audio.append(sf.read(str(chapter / f"{utt}.flac"), dtype="float32")[0])
                texts.append(text)
                if sum(len(a) for a in audio) >= target * SAMPLE_RATE:
                    break
            joined = np.concatenate(audio)
            if len(joined) < 60 * SAMPLE_RATE:
                continue  # a chapter too short to reach the rule
            clip_id = f"{chapter.parent.name}-{chapter.name}-long"
            path = out_dir / f"{clip_id}.wav"
            sf.write(str(path), joined, SAMPLE_RATE, subtype="PCM_16")
            clips.append(
                {
                    "id": clip_id,
                    "path": str(path),
                    "duration_s": round(len(joined) / SAMPLE_RATE, 3),
                    "lang": "en",
                    "text": " ".join(texts),
                }
            )
    return clips


def noisy_set(name: str, full: bool = False) -> list[dict]:
    """A set fetch_noisy.py already wrote: its WAVs and their reference texts.

    `earnings22-aa` has no text per clip: each chunk carries its call (`parent`) and place
    in it (`chunk`), and `score_set` joins the chunks' text against the call's transcript.
    """
    root = EVAL / "labelled" / name
    clips = []
    if (root / "chunks.tsv").exists():
        for line in (root / "chunks.tsv").read_text().splitlines():
            cid, parent, index = line.split("\t")
            path = root / "audio" / f"{cid}.wav"
            clips.append({"id": cid, "path": str(path), "duration_s": round(_duration(path), 3),
                          "lang": "en", "text": None, "parent": parent, "chunk": int(index)})
        return clips
    audio = root / ("audio-full" if full else "audio")
    # the transit sets say which recording each clip was mixed with (fetch_transit.py)
    noise = dict(line.split("\t")[:2] for line in (root / "noise.tsv").read_text().splitlines()) \
        if (root / "noise.tsv").exists() else {}
    for line in (root / ("transcripts-full.tsv" if full else "transcripts.tsv")).read_text().splitlines():
        cid, text = line.split("\t", 1)
        path = audio / f"{cid}.wav"
        clips.append(
            {"id": cid, "path": str(path), "duration_s": round(_duration(path), 3), "lang": "en", "text": text,
             **({"noise": noise[cid]} if cid in noise else {})}
        )
    return clips


def voicearena_set() -> list[dict]:
    """Voice Arena's 151 public Dictation Bench clips (voicearena.py fetch), for the dictation
    leaderboard (leaderboard.py). The reference is what was read aloud (`spoken_text`, fillers
    and restarts included), so WER here is verbatim accuracy; the leaderboard's score is the
    AMEND judge's against what the speaker meant."""
    import csv
    import subprocess

    out = private_dir(VOICEARENA / "clips-16k")
    clips = []
    for r in csv.DictReader(open(VOICEARENA / "meta.csv")):
        # its FLACs are 44.1 kHz; every grid engine reads 16 kHz mono (load_audio)
        path = out / f"{r['id']}.wav"
        if not path.exists():
            subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", r["path"], str(path)],
                           check=True)
        clips.append({"id": r["id"], "path": str(path), "duration_s": round(_duration(path), 3),
                      "lang": "en", "text": r["spoken_text"]})
    return clips


def parent_texts(set_name: str) -> dict[str, str]:
    """Call id -> transcript, for a set scored per call (fetch_noisy.py's parents.tsv)."""
    path = EVAL / "labelled" / set_name / "parents.tsv"
    return dict(line.split("\t", 1) for line in path.read_text().splitlines()) if path.exists() else {}


def interval(counts: list[tuple[int, int]], n: int = BOOTSTRAP) -> tuple[float, float]:
    """95% interval of pooled WER, resampling the (errors, words) units with replacement."""
    if len(counts) < 2:
        return float("nan"), float("nan")
    rng = random.Random(SEED)
    vals = []
    for _ in range(n):
        pick = [counts[rng.randrange(len(counts))] for _ in counts]
        words = sum(w for _, w in pick)
        vals.append(sum(e for e, _ in pick) / words if words else float("nan"))
    vals.sort()
    return vals[int(0.025 * n)], vals[int(0.975 * n) - 1]


def paired(ours, theirs, per, n: int = BOOTSTRAP) -> tuple[float, float, float]:
    """(difference, low, high) between two systems on the same clips: sum(ours)/sum(per) minus
    sum(theirs)/sum(per), and its 95% interval from resampling whole clips. Both systems keep the
    clips each draw picked, so what makes a clip hard for both cancels out; comparing their two
    separate intervals does not do that, and calls real differences ties."""
    diff, per = np.asarray(ours, float) - np.asarray(theirs, float), np.asarray(per, float)
    if len(per) < 2 or not per.sum():
        nan = float("nan")
        return (diff.sum() / per.sum() if per.sum() else nan), nan, nan
    picks = np.random.default_rng(SEED).integers(0, len(per), (n, len(per)))
    below = per[picks].sum(axis=1)
    low, high = np.percentile(diff[picks].sum(axis=1)[below > 0] / below[below > 0], [2.5, 97.5])
    return float(diff.sum() / per.sum()), float(low), float(high)


def points(change: tuple[float, float, float]) -> str:
    """A `paired` difference of two rates, in percentage points."""
    return "–" if change[1] != change[1] else "{:+.2f} ({:+.2f} to {:+.2f})".format(*(100 * c for c in change))


def fleurs_set(sample: int | None = SAMPLE) -> list[dict]:
    """FLEURS es_419 test. The reference is the raw transcription with its parentheses
    taken out, as in the leaderboard's copy of the set: the normaliser deletes `(...)` and
    its words, which would charge a correct transcript for every word inside (#76)."""
    rows = []
    for line in (FLEURS_ES / "test.tsv").read_text().splitlines():
        fields = line.split("\t")
        wav = FLEURS_ES / "audio/test" / fields[1]
        if wav.exists():
            text = " ".join(fields[2].replace("(", " ").replace(")", " ").split())
            rows.append((fields[1], wav, text))
    random.Random(SEED).shuffle(rows)
    return [
        {
            "id": name.removesuffix(".wav"),
            "path": str(path),
            "duration_s": round(_duration(path), 3),
            "lang": "es",
            "text": text,
        }
        for name, path, text in sorted(rows[:sample])
    ]


def load_audio(path: str) -> np.ndarray:
    """Mono float32 at 16 kHz (every set is 16 kHz already)."""
    import soundfile as sf

    audio, rate = sf.read(path, dtype="float32", always_2d=True)
    if rate != SAMPLE_RATE:
        raise SystemExit(f"{path}: {rate} Hz, expected {SAMPLE_RATE}")
    return audio.mean(axis=1)


def release_cache() -> None:
    """Return MLX's buffer cache between clips, outside any timing.

    MLX keeps freed buffers for reuse, and a long clip's buffers rarely fit the next
    one: the cache grew about 3.5 GB per ls-long clip, so a 40-clip pass swapped a
    48 GB Mac and inflated the waits (2026-10-06).
    """
    try:
        import mlx.core as mx
    except ImportError:  # a runtime without MLX (transformers)
        return
    mx.clear_cache()


def _bench_mod():
    import bench

    return bench


def measured(work) -> dict:
    """`work()`'s result plus MLX peak memory while this clip ran (weights included),
    in GB. Scoped strictly to `work()` via `mx.reset_peak_memory()`, so a heavy clip
    never bleeds its high-water mark into later per-clip rows; process-lifetime
    physical footprint peak is recorded at the run level in `.runs.jsonl`."""
    import mlx.core as mx

    mx.reset_peak_memory()
    result = work()
    # a runtime outside this process (fluidaudio) reports its own peak
    return {"peak_mem_gb": round(mx.get_peak_memory() / 1e9, 3), **result}


def measured_engine(engine, work) -> dict:
    """`work()`'s result with per-clip memory recorded for both MLX and non-MLX engines.

    Runtimes whose model lives in a child process (`external_memory = True`, e.g.
    `FluidAudio`) report their own peak; when they return none, leave memory
    unavailable rather than substituting the Python parent's footprint. Non-MLX
    in-process runtimes record their current physical footprint after the clip so an
    earlier heavy clip's lifetime high-water mark does not contaminate later rows.
    """
    if getattr(engine, "uses_mlx", True):
        return measured(work)
    result = work()
    if "peak_mem_gb" not in result and not getattr(engine, "external_memory", False):
        current_gb, _peak_gb = _bench_mod().process_memory_gb()
        if current_gb is not None:
            result = {"peak_mem_gb": current_gb, **result}
    return result


# --- runtimes -----------------------------------------------------------------


class ParakeetMLX:
    """v2t's own Parakeet backend: whole-file decode plus, for `hacky`, the
    shipped streaming path (5 s pushes through ChunkFeeder, finish on release)."""

    def __init__(self, repo: str, mode: str):
        sys.path.insert(0, str(REPO))
        from v2t import backends

        self.backends = backends
        repo, _, flag = repo.partition("#")
        # v2t quantizes Parakeet to PARAKEET_BITS at load since 0.5.15; the grid's
        # parakeet-mlx rows are bf16 unless the repo ends in `#8bit`
        # (scoped to this constructor, so a race loading `parakeet-v3` before
        # `parakeet-v3-8bit` still quantizes the second)
        quantized = backends._quantized
        if flag != "8bit":
            backends._quantized = lambda model: model
        try:
            if (Path(_snapshot(repo)) / "config.json").exists():
                self.stt = backends.ParakeetSTT(repo)  # bf16, as parakeet-mlx loads it
            else:
                self.stt = backends.ParakeetSTT.__new__(backends.ParakeetSTT)
                self.stt.model = load_nemo_layout(_snapshot(repo))
        finally:
            backends._quantized = quantized
        self.mode = mode

    def run(self, clip: dict) -> dict:
        t0 = time.perf_counter()
        if self.mode == "hacky" or clip["duration_s"] <= WHOLE_FILE_MAX_S:
            text = self.stt.transcribe(clip["path"])
        else:  # parakeet-mlx's own chunking (15 s overlap, its default)
            text = self.stt.model.transcribe(
                clip["path"], chunk_duration=WHOLE_FILE_MAX_S
            ).text.strip()
        out = {"offline": text, "offline_s": time.perf_counter() - t0}
        if self.mode == "hacky":
            out.update(self._stream(load_audio(clip["path"])))
        return out

    def decode(self, audio: np.ndarray) -> str:
        """What `transcribe` does after reading the file (parakeet-mlx 0.5)."""
        import mlx.core as mx
        from parakeet_mlx.audio import get_logmel

        model = self.stt.model
        mel = get_logmel(mx.array(audio), model.preprocessor_config)  # float32, as load_audio
        return model.generate(mel)[0].text.strip()

    def _stream(self, audio: np.ndarray) -> dict:
        if not hasattr(self.stt, "stream"):
            raise SystemExit(
                "v2t removed the hacky stream after 0.5.16 (#19): its rows are historical; "
                "check out v0.5.16 to run `hacky` again"
            )
        stream = self.stt.stream()
        busy = [0.0]

        def sink(chunk: np.ndarray) -> None:
            t0 = time.perf_counter()
            stream.feed(chunk)
            busy[0] += time.perf_counter() - t0

        feeder = self.backends.ChunkFeeder(sink, SAMPLE_RATE)
        try:
            step = feeder.chunk_samples
            for start in range(0, len(audio), step):
                feeder.push(audio[start : start + step])
            t_release = time.perf_counter()
            text = stream.finish(feeder.take())
            stream = None
            wait = time.perf_counter() - t_release
        finally:
            if stream is not None:
                stream.close()
        return {"stream": text, "stream_wait_s": wait,
                "stream_feed_s": busy[0], "stream_busy_s": busy[0] + wait}


def _snapshot(repo: str) -> str:
    from huggingface_hub import snapshot_download

    return snapshot_download(repo)  # offline: the cached snapshot's path


def load_nemo_layout(folder: str):
    """v2t's own loader for NeMo-layout Parakeet checkpoints (backends.load_nemo_layout)."""
    sys.path.insert(0, str(REPO))
    from v2t.backends import load_nemo_layout as load

    return load(Path(folder))


class MLXWhisper:
    def __init__(self, repo: str, mode: str):
        sys.path.insert(0, str(REPO))
        from v2t import backends

        self.stt = backends.WhisperSTT(repo)

    def run(self, clip: dict) -> dict:
        t0 = time.perf_counter()
        text = self.stt.transcribe(clip["path"])
        return {"offline": text, "offline_s": time.perf_counter() - t0}

    def decode(self, audio: np.ndarray) -> str:
        return self.stt._mlx_whisper.transcribe(
            audio, path_or_hf_repo=self.stt.model_path
        )["text"].strip()

    def close(self) -> None:
        self.stt.close()


def _coreml_model_folder(repo: str, package: str = "v2t") -> Path:
    """Resolve the Core ML model directory used by `ParakeetCoreML` for `repo`: where
    `package`'s v2t reads Parakeet v3, else ~/.v2t/eval/grid-models/<name>-coreml."""
    sys.path.insert(0, str(REPO))
    coreml = importlib.import_module(f"{package}.coreml")

    if repo == coreml.COREML_REPO:
        return coreml.model_folder()
    return EVAL / "grid-models" / f"{repo.split('/')[-1].lower()}-coreml"


class ParakeetCoreML:
    """v2t's Core ML decode (backends.ParakeetCoreMLSTT.decode), reading the files
    where v2t does (coreml.model_folder).

    Another repository in the same layout (Bark 3.0 Pro) is read from
    ~/.v2t/eval/grid-models/<name>-coreml: its .mlpackage files compiled (v2t's
    coreml.model_folder does the same), the encoder named Encoder_v2.mlmodelc. Those
    get v2t's lead silence for that repository (coreml.LEAD_SILENCE_S, 0.25 s).
    """

    def __init__(self, repo: str, mode: str, package: str = "v2t"):
        sys.path.insert(0, str(REPO))
        self.uses_mlx = False
        home = os.environ.get("V2T_HOME")
        if package != "v2t":  # an older v2t (`race` <system>@<ref>) compiles into its own home
            os.environ["V2T_HOME"] = str(Path(home).expanduser() / f"home-{package}")
        try:
            coreml = importlib.import_module(f"{package}.coreml")
            folder = _coreml_model_folder(repo, package)
            if repo == coreml.COREML_REPO:
                # where v2t itself finds them: FluidAudio's folder, else the Hugging Face cache
                self.model = coreml.CoreMLParakeet(folder)
            else:
                self.model = coreml.CoreMLParakeet(folder, coreml.LEAD_SILENCE_S.get(repo, 0.25))
        finally:
            if package != "v2t":
                os.environ["V2T_HOME"] = home
        # none where Core ML did not load them: v2t goes on without
        self.windows = len(getattr(self.model, "_short_encs", ()))

    def run(self, clip: dict) -> dict:
        audio = load_audio(clip["path"])
        t0 = time.perf_counter()
        text = self.decode(audio)
        return {"offline": text, "offline_s": time.perf_counter() - t0}

    def decode(self, audio: np.ndarray) -> str:
        return self.model.decode(audio)


VAD_FRAME_S = 0.03  # energy frames for speech_segments
VAD_FLOOR_DB = -30  # frames this far below the clip's loudest 1% are silence...
VAD_ABS_DB = -55  # ...and so is any frame under this, whatever the clip (dBFS)
VAD_GAP_S = 0.8  # silences shorter than this stay inside a segment
VAD_PAD_S = 0.2  # kept either side of each segment
VAD_MAX_S = 25  # longer segments are cut at their quietest frame


def speech_segments(audio: np.ndarray) -> list[tuple[int, int]]:
    """(start, end) samples of the speech in a clip, by frame energy.

    A frame is speech when its RMS is within VAD_FLOOR_DB of the clip's 99th
    percentile frame and above VAD_ABS_DB; speech closer than VAD_GAP_S merges, each
    segment is padded and cut to at most VAD_MAX_S at its quietest frame. On the
    2026-10-24 dictations speech sat at -35 to -18 dBFS and a ten-minute near-silent
    clip at -51 dBFS in its loudest 1%.
    """
    hop = int(VAD_FRAME_S * SAMPLE_RATE)
    n = len(audio) // hop
    if n == 0:
        return []
    frames = audio[: n * hop].reshape(n, hop)
    db = 20 * np.log10(np.sqrt((frames**2).mean(axis=1)) + 1e-9)
    speech = np.flatnonzero(db > max(np.percentile(db, 99) + VAD_FLOOR_DB, VAD_ABS_DB))
    if not len(speech):
        return []
    gap, pad = int(VAD_GAP_S / VAD_FRAME_S), int(VAD_PAD_S / VAD_FRAME_S)
    runs, start, prev = [], speech[0], speech[0]
    for f in speech[1:]:
        if f - prev > gap:
            runs.append((start, prev))
            start = f
        prev = f
    runs.append((start, prev))
    longest = int(VAD_MAX_S / VAD_FRAME_S)
    out = []
    for a, b in runs:
        a, b = max(0, a - pad), min(n - 1, b + pad)
        while b - a > longest:
            window = db[a + longest // 2 : a + longest]
            cut = a + longest // 2 + int(np.argmin(window))
            out.append((a * hop, cut * hop))
            a = cut
        out.append((a * hop, (b + 1) * hop))
    return out


class MLXAudio:
    """mlx-audio 0.5.7: `generate` for offline models, a streaming session
    (feed / step / close) for natively streaming ones. A repo ending in `#vad`
    decodes only the speech segments of each clip (speech_segments)."""

    def __init__(self, repo: str, mode: str):
        from mlx_audio.stt import load

        repo, _, flag = repo.partition("#")
        self.vad = flag == "vad"
        self.model = load(repo)
        self.mode = mode
        self.lang = "en"  # the `chunk` sets are English

    def run(self, clip: dict) -> dict:
        self.lang = clip["lang"]
        audio = load_audio(clip["path"])
        if self.mode == "offline":
            t0 = time.perf_counter()
            text = self.decode(audio)
            return {"offline": text, "offline_s": time.perf_counter() - t0}
        return self._stream(audio)

    def decode(self, audio: np.ndarray) -> str:
        if self.vad:
            texts = [self._decode(audio[a:b]) for a, b in speech_segments(audio)]
            return " ".join(t for t in texts if t)
        return self._decode(audio)

    def _decode(self, audio: np.ndarray) -> str:
        if "parakeet" in type(self.model).__name__.lower():
            import mlx.core as mx

            # its generate takes a path or an mx.array; past WHOLE_FILE_MAX_S, its
            # own chunking (2 s overlap, its default)
            long = len(audio) > WHOLE_FILE_MAX_S * SAMPLE_RATE
            return self.model.generate(
                mx.array(audio), chunk_duration=WHOLE_FILE_MAX_S if long else None
            ).text.strip()
        if "cohere" in type(self.model).__module__:
            # no language detection: it must be told (defaults to English)
            return self.model.generate(audio, language=self.lang).text.strip()
        return self.model.generate(audio).text.strip()

    def _session(self, audio_s: float):
        kind = type(self.model).__name__.lower()
        if "voxtral" in kind:
            # one decoder position per 80 ms, plus the delay and right pad
            return self.model.create_streaming_session(
                max_tokens=int(audio_s / 0.08) + 512
            )
        return self.model.create_streaming_session()

    @staticmethod
    def _pending(session) -> bool:
        """Work already fed but not yet decoded (pinned to mlx-audio 0.5.7 internals)."""
        if hasattr(session, "_audio_q"):  # Voxtral
            if session._audio_q:
                return True
            if not session._prefilled:
                return session._n_adapter() >= session._prompt_len
            return session._n_adapter() > session._pos
        return bool(session._audio) or bool(session._encoded)  # Nemotron

    def _drain(self, session, parts: list[str]) -> None:
        parts.extend(session.step(max_decode_tokens=64))
        while not session.done and self._pending(session):
            parts.extend(session.step(max_decode_tokens=64))

    def _stream(self, audio: np.ndarray) -> dict:
        session = self._session(len(audio) / SAMPLE_RATE)
        feed = int(SAMPLE_RATE * STREAM_FEED_S)
        parts: list[str] = []
        busy = 0.0
        stopped = None  # the session ended itself (an end token) before release
        last = max(0, (len(audio) - 1) // feed * feed)  # the push that follows release
        for start in range(0, last, feed):
            t0 = time.perf_counter()
            session.feed(audio[start : start + feed])
            self._drain(session, parts)
            busy += time.perf_counter() - t0
            if stopped is None and session.done:
                stopped = round((start + feed) / SAMPLE_RATE, 1)
        t_release = time.perf_counter()
        session.feed(audio[last:])
        session.close()
        while not session.done:
            parts.extend(session.step(max_decode_tokens=64))
        wait = time.perf_counter() - t_release
        return {
            "stream": "".join(parts).strip(),
            "stream_wait_s": wait,
            "stream_busy_s": busy + wait,
            "stopped_early_s": stopped,
        }


class Fermion:
    """Phonon-2 through fermion-research's MLX engine, as `fermion transcribe` runs
    it: one decode up to 35 s, longer audio cut at pauses into 25-35 s windows.

    The container is unpacked from the Hugging Face snapshot into
    ~/.v2t/eval/grid-models, so the package's own cache (~/.cache/fermion) is
    never written. `repo#levers` sets FERMION_P2_FAST before loading.
    """

    def __init__(self, repo: str, mode: str):
        repo, _, levers = repo.partition("#")
        if levers:
            os.environ["FERMION_P2_FAST"] = levers
        folder = EVAL / "grid-models" / repo.split("/")[-1].lower()
        if not (folder / "model.fermion").exists():
            from fermion._speech import fetch

            archive = next(Path(_snapshot(repo)).glob("*.tar.zst"))
            fetch._unpack(archive, private_dir(folder.parent) / folder.name)
        import fermion

        self.model = fermion.load_speech(str(folder))

    def run(self, clip: dict) -> dict:
        audio = load_audio(clip["path"])
        t0 = time.perf_counter()
        text = self.decode(audio)
        return {"offline": text, "offline_s": time.perf_counter() - t0}

    def decode(self, audio: np.ndarray) -> str:
        return self.model.transcribe_array(audio)[0].strip()


# V2T_FA_HELPER: a helper built outside a synced checkout (swift build --scratch-path DIR
# leaves DIR/release/fa-helper), so its 1 GB .build does not travel with the tree
FA_HELPER = Path(
    os.environ.get("V2T_FA_HELPER")
    or Path(__file__).resolve().parent / "fa_helper/.build/release/fa-helper"
)
SWIFT_ENGINE = Path(
    os.environ.get("V2T_SWIFT_ENGINE")
    or Path(__file__).resolve().parents[1] / "swift_engine/.build/release/v2t-engine"
)
NEMOTRON_UNIFIED_DIR = EVAL / "grid-models/nemotron-unified-coreml/coreml"
COHERE_NANO_DIR = EVAL / "grid-models/cohere-transcribe-2-nano-coreml"
# Exact repo keys: a new Cohere must not silently benchmark Nano (or vice versa).
FLUID_ARMS = {
    "FluidInference/nemotron-labs-unified-asr-0.6b-coreml": "nemotron",
    "FluidInference/parakeet-tdt-0.6b-v3-coreml": "parakeet-v3",
    "FluidInference/cohere-transcribe-2.0-nano-coreml": "cohere-nano",
    "FluidInference/cohere-transcribe-2.0-coreml": "cohere-2",
    "Landgrafchik/transcribepsy2-0.6b-coreml": "transcribepsy2",
    "OpenWhispr/ribbon-1": "ribbon-1",
}


class FluidAudio:
    """FluidAudio's Swift Core ML managers, through fa_helper (a long-lived process
    fed one clip per JSON line), for models with no Python or MLX route.

    `repo#key=value&...` sets the request: `precision` (fp16, int8), `lang` (a
    Nemotron Unified language prompt; unset = the clip's own language, `auto` =
    the model's language ID), `context` (a streaming encoder's left,chunk,right in
    80 ms frames), `transcript` (Cohere's `clean` mode; unset = verbatim). A Parakeet
    repo runs FluidAudio's Parakeet v3 (Encoder_v2, int8)
    from FluidAudio's own folder, the files v2t's `parakeet-coreml` reads; a Cohere
    repo runs Transcribe 2 or Nano from its own <precision> folder (q8, f16). Timings
    are the helper's: the decode with the audio already in memory, as
    ParakeetCoreML times it; memory is the helper's peak physical footprint.
    """

    helper = FA_HELPER
    package = Path(__file__).resolve().parent / "fa_helper"

    def __init__(self, repo: str, mode: str):
        if not self.helper.exists():
            raise SystemExit(f"no {self.helper}: swift build -c release --package-path {self.package}")
        repo, _, opts = repo.partition("#")
        self.opts = dict(kv.split("=", 1) for kv in opts.split("&") if kv)
        self.arm = FLUID_ARMS[repo]
        self.mode = mode
        self.uses_mlx = False
        self.external_memory = True  # model and buffers live in fa-helper, not Python
        self.last_peak_mem_gb: float | None = None
        self.retries = 0
        self._start()

    def _start(self) -> None:
        import subprocess

        self.proc = subprocess.Popen(
            [str(self.helper), *map(str, self._arguments())],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1,
        )

    def _arguments(self) -> list:
        models = EVAL / "grid-models"
        if self.arm == "nemotron":
            return ["--nemotron-dir", NEMOTRON_UNIFIED_DIR]
        if self.arm == "cohere-nano":
            return ["--cohere-dir", COHERE_NANO_DIR]
        if self.arm == "cohere-2":
            return ["--cohere-dir", models / "cohere-transcribe-2-coreml"]
        if self.arm == "ribbon-1":
            clean = self.opts.get("transcript") == "clean"
            return ["--parakeet-dir", models / ("ribbon-1-coreml-clean" if clean else "ribbon-1-coreml")]
        if self.arm == "transcribepsy2":
            return ["--parakeet-dir", models / "transcribepsy2-coreml"]
        sys.path.insert(0, str(REPO))
        from v2t.coreml import model_folder

        return ["--parakeet-dir", model_folder()]

    def _ask(self, path: str, lang: str, retry: bool = True) -> dict:
        request = {"arm": self.arm, "path": path, "mode": self.mode, "lang": lang, **self.opts}
        self.proc.stdin.write(json.dumps(request) + "\n")
        self.proc.stdin.flush()
        for line in self.proc.stdout:
            if line.startswith("@@ "):
                reply = json.loads(line[3:])
                if "error" not in reply:
                    return reply
                # the Neural Engine sometimes times out a prediction ("ANE op async
                # execution has timed out", seen on the 1.12 s stream, 2026-10-29):
                # restart the helper and decode the clip once more; the row says so
                if retry and "timed out" in reply["error"]:
                    self.proc.kill()
                    self._start()
                    self.retries += 1
                    return {**self._ask(path, lang, retry=False), "retried": True}
                raise RuntimeError(f"{self.helper.name}: {reply['error']}")
        raise RuntimeError(f"{self.helper.name} exited ({self.proc.wait()})")

    def run(self, clip: dict) -> dict:
        r = self._ask(clip["path"], clip["lang"])
        retried = {"retried": True} if r.get("retried") else {}
        if self.mode == "offline":
            return {"offline": r["text"], "offline_s": r["decode_s"],
                    "peak_mem_gb": round(r["peak_mem_gb"], 3), **retried}
        steps = r["step_s"]
        return {
            "stream": r["text"],
            "stream_wait_s": r["wait_s"],
            # compute only: a backlog at release is in wait_s but already in feed_s
            "stream_busy_s": r["feed_s"] + r["wait_s"] - r.get("backlog_s", 0.0),
            "stream_steps": len(steps),
            "step_p50_s": q(steps, 0.5) if steps else None,
            "step_p90_s": q(steps, 0.9) if steps else None,
            "partials": r["partial_texts"],
            "peak_mem_gb": round(r["peak_mem_gb"], 3),
            **retried,
        }

    def decode(self, audio: np.ndarray) -> str:
        import soundfile as sf

        tmp = private_dir(GRID / "tmp") / f"fa-{os.getpid()}.wav"
        sf.write(tmp, audio, SAMPLE_RATE)
        self.last_peak_mem_gb = None
        reply = self._ask(str(tmp), "en")  # `chunk` sets are English
        if reply.get("peak_mem_gb") is not None:
            self.last_peak_mem_gb = round(float(reply["peak_mem_gb"]), 3)
        return reply["text"]


class SwiftEngine(FluidAudio):
    """v2t's own Core ML decode in Swift (utils/swift_engine), asked as fa_helper is.

    It reads the files ParakeetCoreML reads, the shorter encoder windows v2t builds
    included, so any difference in text or time is Swift's.
    """

    helper = SWIFT_ENGINE
    package = Path(__file__).resolve().parents[1] / "swift_engine"

    def _arguments(self) -> list:
        sys.path.insert(0, str(REPO))
        from v2t.coreml import model_folder
        from v2t.coreml_windows import SHORT_WINDOWS, ensure_short_encoder

        folder = model_folder()
        short = ensure_short_encoder(folder)
        self.windows = len(SHORT_WINDOWS) if short else 0  # `race` checks that Python loaded as many
        return ["--serve", "--models", folder, *(["--short", short.parents[2]] if short else [])]

    def _ask(self, path: str, lang: str, retry: bool = True) -> dict:
        reply = super()._ask(path, lang, retry)
        if reply.get("short_windows", self.windows) != self.windows:  # said once per start; it runs without them
            raise SystemExit("the Swift engine did not load the shorter encoder windows Python has")
        return reply


def check_same_windows(engines: dict) -> None:
    """Stop a race of the Swift engine against Python where the two hold different shorter
    encoder windows: that would time the windows, not the languages."""
    windows = {
        system: engine.windows for system, engine in engines.items()
        if split_system(system)[0] in ("parakeet-v3-coreml", "parakeet-v3-swift")
    }
    if "parakeet-v3-swift" in windows and len(set(windows.values())) > 1:
        raise SystemExit(f"not the same number of shorter encoder windows: {windows}")


class Bark:
    """Underdog Bark 3.0 as its own scripts run it, 0.25 s of silence in front (none
    for Clean, its evaluated setting).

    The repository (model.bark, bark_mlx.py, bark_loader.py, coreml/) is read from
    ~/.v2t/eval/grid-models/underdog-bark-3.0, the Pro one (model.safetensors,
    mlx/config.json) from underdog-bark-3.0-pro: rsync them there from a machine that
    reaches Hugging Face (Plus and Clean likewise). `#mlx-16` / `#mlx-4` unpack the weights once into an
    mlx-audio folder beside them (bark_mlx.prepare's layout; the 4-bit one is that
    folder quantised the way prepare does, group 64 affine); `#coreml-ane` loads
    the repository's own bark_coreml.Transcriber on the Neural Engine. Past WHOLE_FILE_MAX_S the MLX
    rows use mlx-audio's own chunking, like every mlx-audio Parakeet row.
    """

    def __init__(self, repo: str, mode: str):
        repo, _, flag = repo.partition("#")
        models = EVAL / "grid-models"
        name = repo.split("/")[-1].lower()
        self.pad_s = 0.0 if name.endswith("-clean") else 0.25
        source = models / name  # this model's own files: weights never come from another
        if not source.is_dir():
            raise SystemExit(f"{repo}: download it elsewhere and rsync it to {source}")
        # code only: Pro ships no loader of its own, so Bark 3.0's bark_mlx.py converts its names
        small = source if (source / "bark_mlx.py").exists() else models / "underdog-bark-3.0"
        sys.path.insert(0, str(small))
        if flag == "coreml-ane":
            package = source / "coreml/ane"
            if not (package / "bark_coreml.py").exists():
                raise SystemExit(f"{repo}: no Core ML package at {package}")
            sys.path.insert(0, str(package))
            from bark_coreml import Transcriber

            self.coreml = Transcriber(str(package), "ane")
            self.uses_mlx = False
            return
        self.coreml = None
        import mlx.core as mx
        from mlx_audio.stt import load

        bits = int(flag.removeprefix("mlx-"))
        fp16 = models / f"{name}-mlx-fp16"
        if not fp16.exists():
            self._publish(fp16, lambda tmp: self._unpack(models / name, small, tmp))
        folder = fp16
        if bits < 16:
            folder = models / f"{name}-mlx-{bits}bit"
            if not folder.exists():
                self._publish(folder, lambda tmp: self._quantise(fp16, tmp, bits))
        self.model = load(str(folder), strict=True, model_type="parakeet")
        mx.eval(self.model.parameters())

    @staticmethod
    def _publish(out: Path, build) -> None:
        """Build a model folder beside `out` and rename it into place only once
        complete, so an interrupted unpack never leaves a folder a rerun would trust."""
        import shutil

        tmp = out.with_name(out.name + ".partial")
        shutil.rmtree(tmp, ignore_errors=True)  # a previous interrupted build
        private_dir(tmp)
        build(tmp)
        if out.is_symlink():  # a link to a folder that is gone (exists() is False)
            out.unlink()
        tmp.rename(out)

    @staticmethod
    def _unpack(source: Path, small: Path, out: Path) -> None:
        import shutil

        if (source / "model.bark").exists():  # Bark 3.0's packed file
            from bark_mlx import prepare

            prepare(str(source / "model.bark"), str(out), bits=16)
            return
        import mlx.core as mx  # Pro: transformers' ParakeetForTDT safetensors (bf16)
        from bark_mlx import to_mlx_names

        sd = {k: np.array(v.astype(mx.float32)) for k, v in mx.load(str(source / "model.safetensors")).items()}
        weights = {k: mx.array(v).astype(mx.float16) for k, v in to_mlx_names(sd).items()}
        mx.save_safetensors(str(out / "model.safetensors"), weights)
        for f in ("tokenizer.model", "tokenizer.vocab", "vocab.txt"):
            shutil.copy(small / "mlx" / f, out / f)
        shutil.copy(source / "mlx/config.json", out / "config.json")

    @staticmethod
    def _quantise(fp16: Path, out: Path, bits: int) -> None:
        import shutil

        import mlx.core as mx
        from mlx import nn
        from mlx.utils import tree_flatten
        from mlx_audio.stt import load

        model = load(str(fp16), strict=True, model_type="parakeet")
        nn.quantize(model, group_size=64, bits=bits)
        for f in ("tokenizer.model", "tokenizer.vocab", "vocab.txt"):
            shutil.copy(fp16 / f, out / f)
        mx.save_safetensors(str(out / "model.safetensors"), dict(tree_flatten(model.parameters())))
        cfg = json.loads((fp16 / "config.json").read_text())
        cfg["quantization"] = {"bits": bits, "group_size": 64, "mode": "affine"}
        (out / "config.json").write_text(json.dumps(cfg))

    def run(self, clip: dict) -> dict:
        audio = load_audio(clip["path"])
        t0 = time.perf_counter()
        text = self.decode(audio)
        return {"offline": text, "offline_s": time.perf_counter() - t0}

    def decode(self, audio: np.ndarray) -> str:
        if self.coreml is not None:
            return self.coreml.transcribe(audio, SAMPLE_RATE)  # adds its own 0.25 s
        import mlx.core as mx

        wave = np.concatenate([np.zeros(int(self.pad_s * SAMPLE_RATE), np.float32), audio])
        long = len(wave) > WHOLE_FILE_MAX_S * SAMPLE_RATE
        return self.model.generate(
            mx.array(wave), dtype=mx.bfloat16,
            chunk_duration=WHOLE_FILE_MAX_S if long else None, verbose=False,
        ).text.strip()


class NeMoTDT:
    """CPU accuracy references, not app timings. See README for the reviewed Psy2 loader."""

    uses_mlx = False

    def __init__(self, repo: str, mode: str):
        from nemo.collections.asr.models import ASRModel

        repo, _, flag = repo.partition("#")
        name = repo.split("/")[-1]
        checkpoint = EVAL / "grid-models" / name / f"{name}.nemo"
        # Tether's loader treats a missing path as a Hub repo. Fail locally instead.
        if not checkpoint.is_file():
            raise FileNotFoundError(checkpoint)
        if repo == "qvac/TranscribePsy2-0.6B":
            import transcribepsy2

            self.model = transcribepsy2.load(str(checkpoint), map_location="cpu", clean_mode=flag == "clean")
        else:
            self.model = ASRModel.restore_from(str(checkpoint), map_location="cpu").eval()
        decoding = self.model.cfg.decoding
        decoding.strategy = "greedy_batch"
        self.model.change_decoding_strategy(decoding, verbose=False)

    def run(self, clip: dict) -> dict:
        audio = load_audio(clip["path"])
        t0 = time.perf_counter()
        text = self.decode(audio)
        return {"offline": text, "offline_s": time.perf_counter() - t0}

    def decode(self, audio: np.ndarray) -> str:
        result = self.model.transcribe(audio, batch_size=1, return_hypotheses=True, verbose=False)
        return result[0].text.strip()


class CohereTransformers:
    """Cohere Transcribe 2 through transformers (its code is on transformers' main branch,
    Dec 2026) on PyTorch's MPS device, as the model card runs it: told each clip's
    language, verbatim mode (its default; `#clean` asks for its clean mode), greedy.
    Audio past 35 s it splits at quiet points itself. Needs its own environment
    (`grid-envs/transformers`)."""

    uses_mlx = False

    def __init__(self, repo: str, mode: str):
        import torch
        from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor

        repo, _, flag = repo.partition("#")
        self.transcript_mode = flag or "verbatim"
        self.torch = torch
        self.processor = AutoProcessor.from_pretrained(repo)
        device = "mps" if torch.backends.mps.is_available() else "cpu"
        self.model = AutoModelForSpeechSeq2Seq.from_pretrained(repo).to(device).eval()

    def run(self, clip: dict) -> dict:
        audio = load_audio(clip["path"])
        t0 = time.perf_counter()
        text = self.decode(audio, clip["lang"])
        wait = time.perf_counter() - t0
        row = {"offline": text, "offline_s": wait}
        if self.model.device.type == "mps":
            # MPS has no peak counter; its caching allocator keeps every block a clip
            # used, so the driver's allocation after the clip covers its peak (weights included)
            row["peak_mem_gb"] = round(self.torch.mps.driver_allocated_memory() / 1e9, 3)
        return row

    def decode(self, audio: np.ndarray, lang: str = "en") -> str:
        inputs = self.processor.apply_transcription_request(
            audio, language=lang, transcript_mode=self.transcript_mode
        )
        inputs = inputs.to(self.model.device, dtype=self.model.dtype)
        with self.torch.inference_mode():
            out = self.model.generate(**inputs)
        return self.processor.decode(
            out, skip_special_tokens=True, audio_chunk_index=inputs["audio_chunk_index"]
        )[0].strip()

    def close(self) -> None:
        self.model = None
        self.processor = None


RUNTIMES = {
    "bark": Bark,
    "transformers": CohereTransformers,
    "nemo": NeMoTDT,
    "fermion": Fermion,
    "fluidaudio": FluidAudio,
    "parakeet-mlx": ParakeetMLX,
    "mlx-whisper": MLXWhisper,
    "mlx-audio": MLXAudio,
    "qwen-coreml": lambda repo, mode: __import__("qwen_coreml").QwenCoreMLGridRuntime(repo, mode),
    "parakeet-coreml": ParakeetCoreML,
    "swift-engine": SwiftEngine,
}


def _runs_path(out_path: Path) -> Path:
    """Sidecar run-metadata log (`<system>.runs.jsonl`) beside `<system>.jsonl`, so
    clip-row readers never see metadata lines."""
    return out_path.with_name(f"{out_path.name.replace('.jsonl', '.runs.jsonl', 1)}")


def _record_run(out_path: Path, meta: dict) -> None:
    path = _runs_path(out_path)
    with path.open("a") as f:
        f.write(json.dumps(meta) + "\n")
    os.chmod(path, 0o600)


def cell_runs(set_name: str, system: str) -> list[dict]:
    """Recorded hardware/load/memory metadata runs for `(set_name, system)`."""
    base = system.removesuffix(CHUNKED)
    suffix = ".chunked.runs.jsonl" if system.endswith(CHUNKED) else ".runs.jsonl"
    return read_jsonl(RESULTS / set_name / f"{base}{suffix}")


_GRID_WARM_LOAD_PROBE = """\
import json
import sys
import time
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from utils.asr_grid import grid

runtime, repo, mode, out_file = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
t0 = time.perf_counter()
eng = grid.RUNTIMES[runtime](repo, mode)
if runtime == "mlx-whisper":
    import mlx.core as mx
    from mlx_whisper.transcribe import ModelHolder

    ModelHolder.get_model(eng.stt.model_path, mx.float16)
elapsed = time.perf_counter() - t0
getattr(eng, "close", lambda: None)()
Path(out_file).write_text(json.dumps({"load_warm_s": elapsed}))
"""


def _measure_warm_load(runtime: str, repo: str, mode: str) -> float | None:
    """Measure a warm load in a fresh process after the model has been warmed.

    Returns None when the model loads in an external helper, outside the constructor's
    timing (`fluidaudio`, `swift-engine`), or cannot be probed cleanly in a subprocess. Never substitutes the initial
    constructor duration for a warm load.
    """
    if runtime in ("fluidaudio", "swift-engine"):
        return None
    if runtime == "parakeet-coreml":
        folder = _coreml_model_folder(repo)
        return _bench_mod()._measure_fresh_warm_load_stt(f"parakeet-coreml:{folder}")
    import subprocess
    import tempfile

    with tempfile.TemporaryDirectory(prefix="v2t-grid-warm-") as tmp:
        out_path = Path(tmp) / "warm.json"
        proc = subprocess.run(
            [
                sys.executable,
                "-c",
                _GRID_WARM_LOAD_PROBE,
                str(REPO),
                runtime,
                repo,
                mode,
                str(out_path),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0 or not out_path.exists():
            return None
        return float(json.loads(out_path.read_text())["load_warm_s"])


def run(
    system: str,
    set_name: str,
    limit: int | None,
    tag: str | None = None,
    *,
    cold_load: bool = False,
) -> None:
    runtime, repo, mode = SYSTEMS[system]
    if runtime not in RUNTIMES:
        raise SystemExit(f"{system} runs through a local script kept out of the repo: uv run --script .ignored_scripts/wispr_api.py run --set {set_name}")
    clips = read_jsonl(SETS / f"{set_name}.jsonl")
    if not clips:
        raise SystemExit(f"no clips for {set_name}; run `prepare` first")
    if system in ENGLISH_ONLY and any(c["lang"] != "en" for c in clips):
        raise SystemExit(f"{system} is English only")
    # a tagged run (a timing baseline) goes beside the cell, never into it
    out_path = private_dir(RESULTS / set_name) / f"{system}.jsonl{'.' + tag if tag else ''}"
    done = {r["id"] for r in read_jsonl(out_path)}
    todo = [c for c in clips if c["id"] not in done][:limit]
    print(
        f"{system} on {set_name}: {len(done)} done, {len(todo)} to go ({repo}, {mode})"
    )
    if not todo:
        return
    bench_mod = _bench_mod()
    machine = bench_mod.machine_info()
    start = machine_state()
    load_cold_s: float | None = None
    if cold_load and runtime == "parakeet-coreml":
        load_cold_s = bench_mod.cold_coreml_load_s(str(_coreml_model_folder(repo)))
        if load_cold_s is not None:
            print(f"cold Core ML load in {load_cold_s:.1f}s")
    t0 = time.perf_counter()
    engine = RUNTIMES[runtime](repo, mode)
    load_s = time.perf_counter() - t0
    print(f"loaded in {load_s:.1f}s ({bench_mod.format_machine(machine)})")
    warm = min(clips, key=lambda c: c["duration_s"])
    t_warm = time.perf_counter()
    engine.run(warm)  # warm-up on the shortest clip: the first decode compiles kernels
    warm_s = time.perf_counter() - t_warm
    if runtime != "parakeet-coreml":
        load_cold_s = load_s + warm_s
    release_cache()
    peaks: list[float] = []
    uses_mlx = getattr(engine, "uses_mlx", True)
    external_memory = getattr(engine, "external_memory", False)
    with out_path.open("a") as out:
        os.chmod(out_path, 0o600)
        for n, clip in enumerate(todo, 1):
            result = {
                "id": clip["id"],
                "duration_s": clip["duration_s"],
                **measured_engine(engine, lambda e=engine, c=clip: e.run(c)),
            }
            if result.get("peak_mem_gb") is not None:
                peaks.append(result["peak_mem_gb"])
            out.write(json.dumps(result) + "\n")
            out.flush()
            release_cache()
            if n % 10 == 0 or n == len(todo):
                print(f"  {n}/{len(todo)}", flush=True)
    end = machine_state()
    process_peak_gb = (
        None if external_memory else bench_mod.peak_memory_gb(uses_mlx=uses_mlx)
    )
    peak_candidates = [*peaks, *( [process_peak_gb] if process_peak_gb is not None else [] )]
    peak_mem_gb = max(peak_candidates) if peak_candidates else None
    getattr(engine, "close", lambda: None)()
    engine = None
    bench_mod._release_memory()
    load_warm_s = _measure_warm_load(runtime, repo, mode)
    _record_run(
        out_path,
        {
            "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "system": system,
            "set": set_name,
            "tag": tag,
            "machine": machine,
            "start": start,
            "end": end,
            "load_s": round(load_s, 3),
            "load_warm_s": round(load_warm_s, 3) if load_warm_s is not None else None,
            "load_cold_s": round(load_cold_s, 3) if load_cold_s is not None else None,
            "warm_s": round(warm_s, 3),
            "peak_mem_gb": peak_mem_gb,
            "process_peak_mem_gb": process_peak_gb,
            "clips": len(todo),
        },
    )


def machine_state() -> dict:
    """Machine hardware (chip, cores, memory_gb) plus live load, free memory and free disk."""
    return _bench_mod().machine_state()


def race(systems: list[str], set_name: str, limit: int | None, tag: str) -> None:
    """Time systems against each other fairly on a loaded Mac: every system loaded
    in this one process (and its helpers), clip by clip, the order rotated each
    clip. Rows go to `<system>.jsonl.<tag>`, which the report ignores; prints each
    system's per-clip wait ratio to the first system and the share of clips it is
    faster on, overall and per third of the run (a ratio that holds in every third
    is the finding; the seconds move with the load)."""
    systems = [pinned_system(s) for s in systems]
    clips = read_jsonl(SETS / f"{set_name}.jsonl")[:limit]
    english_only = [s for s in systems if split_system(s)[0] in ENGLISH_ONLY]
    if english_only and any(c["lang"] != "en" for c in clips):
        raise SystemExit(f"{', '.join(english_only)}: English only, and {set_name} is not")
    machine = _bench_mod().machine_info()
    start = machine_state()
    print(f"race on {set_name}, {len(clips)} clips, {start}")
    engines = {}
    load_s: dict[str, float] = {}
    for system in systems:
        base, ref = split_system(system)
        runtime, repo, mode = SYSTEMS[base]
        t0 = time.perf_counter()
        if ref and runtime != "parakeet-coreml":
            raise SystemExit(f"{system}: only parakeet-coreml systems take {AT}<ref>")
        engines[system] = (
            ParakeetCoreML(repo, mode, v2t_at(ref)) if ref else RUNTIMES[runtime](repo, mode)
        )
        load_s[system] = round(time.perf_counter() - t0, 3)
        print(f"  {system} loaded in {load_s[system]:.1f}s")
    check_same_windows(engines)
    warm = min(clips, key=lambda c: c["duration_s"])
    for engine in engines.values():
        engine.run(warm)
        release_cache()
    waits: dict[str, list[float]] = {s: [] for s in systems}
    outs = {s: (private_dir(RESULTS / set_name) / f"{s}.jsonl.{tag}").open("a") for s in systems}
    for k, clip in enumerate(clips):
        order = systems[k % len(systems):] + systems[: k % len(systems)]
        for system in order:
            row = {
                "id": clip["id"],
                "duration_s": clip["duration_s"],
                **measured_engine(engines[system], lambda e=engines[system], c=clip: e.run(c)),
            }
            release_cache()
            waits[system].append(wait_s(system, row))
            outs[system].write(json.dumps(row) + "\n")
            outs[system].flush()
    end = machine_state()
    for out in outs.values():
        out.close()
    base = np.array(waits[systems[0]])
    thirds = np.array_split(np.arange(len(clips)), 3)
    print(f"end state {end}")
    for system in systems:
        ratio = np.array(waits[system]) / base
        per = " ".join(f"{np.median(ratio[t]):.2f}" for t in thirds if len(t))
        print(
            f"  {system}: wait p50 {np.median(waits[system]):.3f}s, ratio to "
            f"{systems[0]} {np.median(ratio):.2f} (thirds {per}), faster on "
            f"{np.mean(ratio < 1):.0%} of clips"
        )
    log = private_dir(GRID / "races") / f"{tag}-{set_name}.json"
    log.write_text(json.dumps({"systems": systems, "set": set_name, "machine": machine,
                               "load_s": load_s, "start": start, "end": end, "waits": waits}))
    log.chmod(0o600)


def agree(system: str, against: str) -> None:
    """WER of one system's final text against another's, per set, on the clips both
    finished: how far a stream drifts from the same model's whole-file text."""
    for set_path in sorted(SETS.glob("*.jsonl")):
        a_path = RESULTS / set_path.stem / f"{system}.jsonl"
        b_path = RESULTS / set_path.stem / f"{against}.jsonl"
        if not (a_path.exists() and b_path.exists()):
            continue
        clips = {c["id"]: c for c in read_jsonl(set_path)}
        a = {r["id"]: r for r in read_jsonl(a_path)}
        b = {r["id"]: r for r in read_jsonl(b_path)}
        errors = words = 0
        shared = set(a) & set(b) & set(clips)
        for cid in sorted(shared):
            lang = clips[cid]["lang"]
            ref = normalise(final_text(against, b[cid]), lang)
            errors += edits(ref, normalise(final_text(system, a[cid]), lang), lang)
            words += len(ref)
        if words:
            print(f"{set_path.stem}: {system} against {against}: {errors / words:.2%} "
                  f"({len(shared)} clips)")


# --- chunked: the batch models' version of v2t's 60 s rule ---------------------


def chunk_cuts(audio: np.ndarray) -> list[tuple[int, int]]:
    """Where a recording would be cut while it is still going on.

    Every CHUNK_S, at the quietest 100 ms within CHUNK_SEARCH_S of the mark (the
    splitter mlx-audio's Qwen3-ASR uses for long files). A cut needs the audio up
    to CHUNK_SEARCH_S past its mark, so only the cuts that audio exists for are
    made before release; the rest is one piece decoded after it. Returns
    (cut, sample at which the cut is known) pairs.
    """
    window = SAMPLE_RATE // 10
    search = CHUNK_SEARCH_S * SAMPLE_RATE
    cuts, start = [], 0
    while start + CHUNK_S * SAMPLE_RATE + search <= len(audio):
        lo = start + CHUNK_S * SAMPLE_RATE - search
        region = audio[lo : lo + 2 * search]
        energy = np.convolve(region**2, np.ones(window) / window, mode="valid")
        start = lo + int(np.argmin(energy)) + window // 2
        cuts.append((start, lo + 2 * search))
    return cuts


def chunked(engine, audio: np.ndarray) -> dict:
    """Decode a recording piece by piece as it would arrive, then the rest on release.

    Each piece is decoded once its cut is known; a piece still decoding when the next
    is ready queues behind it. The wait is from release to the last piece's text.
    """
    cuts = chunk_cuts(audio)
    bounds = [0, *(cut for cut, _ in cuts), len(audio)]
    known = [known for _, known in cuts] + [len(audio)]  # the last piece: at release
    texts, finished, busy, peaks = [], 0.0, 0.0, []
    for lo, hi, ready in zip(bounds, bounds[1:], known):
        if hasattr(engine, "last_peak_mem_gb"):
            engine.last_peak_mem_gb = None
        t0 = time.perf_counter()
        texts.append(engine.decode(audio[lo:hi]))
        took = time.perf_counter() - t0
        busy += took
        finished = max(ready / SAMPLE_RATE, finished) + took
        piece_peak = getattr(engine, "last_peak_mem_gb", None)
        if piece_peak is not None:
            peaks.append(piece_peak)
    out = {
        "chunked": " ".join(t for t in texts if t),
        "chunked_wait_s": finished - len(audio) / SAMPLE_RATE,
        "chunked_busy_s": busy,
        "pieces": len(bounds) - 1,
    }
    if peaks:
        out["peak_mem_gb"] = max(peaks)
    return out


def run_chunked(system: str, set_name: str, limit: int | None) -> None:
    runtime, repo, mode = SYSTEMS[system]
    if mode == "stream":
        raise SystemExit(f"{system} streams natively; `chunk` is for whole-file decoders")
    clips = [
        c
        for c in read_jsonl(SETS / f"{set_name}.jsonl")
        if c["duration_s"] >= TAKEOVER_S
    ]
    out_path = private_dir(RESULTS / set_name) / f"{system}.chunked.jsonl"
    done = {r["id"] for r in read_jsonl(out_path)}
    todo = [c for c in clips if c["id"] not in done][:limit]
    print(f"{system} chunked on {set_name}: {len(done)} done, {len(todo)} to go")
    if not todo:
        return
    bench_mod = _bench_mod()
    machine = bench_mod.machine_info()
    start = machine_state()
    t0 = time.perf_counter()
    engine = RUNTIMES[runtime](repo, mode)
    load_s = time.perf_counter() - t0
    warm = load_audio(min(clips, key=lambda c: c["duration_s"])["path"])
    t_warm = time.perf_counter()
    engine.decode(warm[: CHUNK_S * SAMPLE_RATE])  # warm-up, one piece long
    warm_s = time.perf_counter() - t_warm
    release_cache()
    peaks: list[float] = []
    uses_mlx = getattr(engine, "uses_mlx", True)
    external_memory = getattr(engine, "external_memory", False)
    with out_path.open("a") as out:
        os.chmod(out_path, 0o600)
        for n, clip in enumerate(todo, 1):
            result = {"id": clip["id"], "duration_s": clip["duration_s"]}
            audio = load_audio(clip["path"])
            result.update(measured_engine(engine, lambda e=engine, a=audio: chunked(e, a)))
            if result.get("peak_mem_gb") is not None:
                peaks.append(result["peak_mem_gb"])
            out.write(json.dumps(result) + "\n")
            out.flush()
            release_cache()
            if n % 10 == 0 or n == len(todo):
                print(f"  {n}/{len(todo)}", flush=True)
    end = machine_state()
    process_peak_gb = (
        None if external_memory else bench_mod.peak_memory_gb(uses_mlx=uses_mlx)
    )
    peak_candidates = [*peaks, *( [process_peak_gb] if process_peak_gb is not None else [] )]
    peak_mem_gb = max(peak_candidates) if peak_candidates else None
    getattr(engine, "close", lambda: None)()
    engine = None
    bench_mod._release_memory()
    load_warm_s = _measure_warm_load(runtime, repo, mode)
    load_cold_s = None if runtime == "parakeet-coreml" else round(load_s + warm_s, 3)
    _record_run(
        out_path,
        {
            "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "system": f"{system}{CHUNKED}",
            "set": set_name,
            "machine": machine,
            "start": start,
            "end": end,
            "load_s": round(load_s, 3),
            "load_warm_s": round(load_warm_s, 3) if load_warm_s is not None else None,
            "load_cold_s": load_cold_s,
            "warm_s": round(warm_s, 3),
            "peak_mem_gb": peak_mem_gb,
            "process_peak_mem_gb": process_peak_gb,
            "clips": len(todo),
        },
    )


# --- report -------------------------------------------------------------------


CHUNKED = "+chunked"  # a whole-file system scored with its `chunk` pass from 60 s up


def mode_of(system: str) -> str:
    return "chunked" if system.endswith(CHUNKED) else SYSTEMS[split_system(system)[0]][2]


def final_text(system: str, row: dict) -> str:
    """The text a user would get: v2t's hacky rule, the stream, or the whole file."""
    mode = mode_of(system)
    if mode in ("hacky", "chunked") and row["duration_s"] >= TAKEOVER_S:
        return row["stream" if mode == "hacky" else "chunked"]
    return row["stream"] if mode == "stream" else row["offline"]


def wait_s(system: str, row: dict) -> float:
    mode = mode_of(system)
    if mode in ("hacky", "chunked") and row["duration_s"] >= TAKEOVER_S:
        return row["stream_wait_s" if mode == "hacky" else "chunked_wait_s"]
    return row["stream_wait_s"] if mode == "stream" else row["offline_s"]


def q(values: list[float], p: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(round(p * (len(ordered) - 1))))]


def compute_s(system: str, row: dict) -> float:
    mode = mode_of(system)
    if mode == "chunked":
        return row["chunked_busy_s" if row["duration_s"] >= TAKEOVER_S else "offline_s"]
    if mode == "hacky" and row["duration_s"] < TAKEOVER_S:
        # Older results stored feed + finalisation together; both timings exist.
        feed = row.get("stream_feed_s", row["stream_busy_s"] - row["stream_wait_s"])
        return feed + row["offline_s"]
    return row["offline_s"] if mode == "offline" else row["stream_busy_s"]


def chunked_cells(set_name: str, cells: dict, common: list[str]) -> dict:
    """`<system>+chunked` for each whole-file system whose chunk pass covers the
    common clips from 60 s up: its own rows with the chunked text merged in."""
    out = {}
    for path in sorted((RESULTS / set_name).glob("*.chunked.jsonl")):
        base = path.name.removesuffix(".chunked.jsonl")
        if base not in cells:
            continue
        extra = {r["id"]: r for r in read_jsonl(path)}
        long = [cid for cid in common if cells[base][cid]["duration_s"] >= TAKEOVER_S]
        if not all(cid in extra for cid in long):
            continue  # pass not finished: leave it out rather than score a subset
        out[base + CHUNKED] = {
            cid: {**cells[base][cid], **extra.get(cid, {})} for cid in common
        }
    return out


def family(system: str) -> str:
    """parakeet-v3, its fine-tunes and its low-bit retrains (Ultra, Redux, Phonon-2) are
    one family; so are the two Qwen3-ASR builds."""
    head = system.split("-")[0]
    return "parakeet" if head in ("phonon", "bark", "ribbon", "transcribepsy2") else head


def incomplete_cells(set_name: str) -> dict[str, tuple[int, int]]:
    """Cells of a set that miss clips of its manifest: system -> (done, total).

    `score_set` scores the clips every cell finished, so one cell cut short (or an
    empty file left by a crash) shrinks or empties every row of the set.
    """
    ids = {c["id"] for c in read_jsonl(SETS / f"{set_name}.jsonl")}
    out = {}
    for path in sorted((RESULTS / set_name).glob("*.jsonl")):
        if path.stem in SYSTEMS:
            done = len(ids & {r["id"] for r in read_jsonl(path)})
            if done < len(ids):
                out[path.stem] = (done, len(ids))
    return out


def score_set(set_name: str) -> list[dict]:
    """One row per system on the clips every system finished, so rows compare.

    Rows carry the pooled error and reference-word counts, the per-clip waits and
    the compute and audio totals, so sets can be pooled downstream.
    """
    clips = {c["id"]: c for c in read_jsonl(SETS / f"{set_name}.jsonl")}
    cells = {
        p.stem: {r["id"]: r for r in read_jsonl(p)}
        for p in sorted((RESULTS / set_name).glob("*.jsonl"))
        if p.stem in SYSTEMS
    }
    if not cells:
        return []
    common = sorted(set(clips).intersection(*[set(rows) for rows in cells.values()]))
    if not common:
        return []
    # chunked variants are scored like any system but never vote, so adding one
    # leaves every other row unchanged
    scored = {**cells, **chunked_cells(set_name, cells, common)}
    errors = dict.fromkeys(scored, 0)
    words = dict.fromkeys(scored, 0)
    units: dict[str, list[tuple[int, int]]] = {s: [] for s in scored}  # for the interval
    parents: dict[str, str] = {}
    if any("parent" in c for c in clips.values()):  # a per-call set: every call needs its transcript
        parents = parent_texts(set_name)
        missing = sorted({c["parent"] for c in clips.values()} - {p for p, t in parents.items() if t.strip()})
        if missing:
            raise SystemExit(f"{set_name}: no transcript for calls {missing}; rerun fetch_noisy.py {set_name}")
    if parents:  # scored per call: each call's chunks joined in order, as the leaderboard does
        calls: dict[str, list[str]] = {}
        for cid in sorted(clips, key=lambda c: (clips[c]["parent"], clips[c]["chunk"])):
            calls.setdefault(clips[cid]["parent"], []).append(cid)
        # only calls every system finished: a call cut short would count its missing audio
        # as deletions; waits and compute then cover the same chunks
        done = set(common)
        calls = {p: ids for p, ids in calls.items() if done.issuperset(ids)}
        common = [cid for ids in calls.values() for cid in ids]
        if not common:
            return []
        for parent, ids in calls.items():
            ref = normalise(parents[parent], "en")
            for s in scored:
                hyp = " ".join(t for cid in ids if (t := (final_text(s, scored[s][cid]) or "").strip()))
                e = edits(ref, normalise(hyp, "en"))
                errors[s] += e
                words[s] += len(ref)
                units[s].append((e, len(ref)))
    for cid in common if not parents else []:
        clip = clips[cid]
        hyps = {s: normalise(final_text(s, scored[s][cid]), clip["lang"]) for s in scored}
        if clip["text"] is not None:
            ref = normalise(clip["text"], clip["lang"])
            for s in scored:
                e = edits(ref, hyps[s], clip["lang"])
                errors[s] += e
                words[s] += len(ref)
                units[s].append((e, len(ref)))
            continue
        # no label: the medoid of the other systems, leaving out the system's own
        # family, whose near-identical text would otherwise vote for it. Wispr's stored
        # text no longer votes: it is its final, often formatted or truncated, output
        voters = {s: hyps[s] for s in cells}
        names = list(voters)
        pair = {
            frozenset((a, b)): edits(voters[a], voters[b])
            for i, a in enumerate(names)
            for b in names[i + 1 :]
        }

        def dist(a: str, b: str) -> int:
            return 0 if a == b else pair[frozenset((a, b))]

        for s in scored:
            others = [n for n in names if family(n) != family(s)]
            if not others:  # a lone system: nothing to agree with
                continue
            ref_name = min(others, key=lambda c: sum(dist(c, o) for o in others))
            errors[s] += edits(voters[ref_name], hyps[s])
            words[s] += len(voters[ref_name])
    rows = []
    for system, rows_by_id in scored.items():
        if not words[system]:
            continue  # no reference words: this cell cannot supply an error rate
        waits = [wait_s(system, rows_by_id[cid]) for cid in common]
        busy = sum(
            compute_s(system, rows_by_id[cid])
            for cid in common
        )
        audio = sum(clips[cid]["duration_s"] for cid in common)
        peaks = [rows_by_id[cid].get("peak_mem_gb") for cid in common]
        runs = cell_runs(set_name, system)
        last_run = runs[-1] if runs else None
        run_peaks = [r["peak_mem_gb"] for r in runs if r.get("peak_mem_gb") is not None]
        known_peaks = [p for p in peaks if p is not None] + run_peaks
        peak_gb = (
            max(known_peaks)
            if (None not in peaks or run_peaks) and known_peaks
            else None
        )
        machines = []
        for r in runs:
            if m := r.get("machine"):
                label = _bench_mod().format_machine(m)
                if label not in machines:
                    machines.append(label)
        rows.append(
            {
                "system": system,
                "mode": mode_of(system),
                "n": len(common),
                "errors": errors[system],
                "words": words[system],
                "wer": errors[system] / words[system]
                if words[system]
                else float("nan"),
                "wer_95": interval(units[system]),  # (nan, nan) for the unlabelled sets
                "vs_default": paired(
                    [e for e, _ in units[system]], [e for e, _ in units[DEFAULT]], [w for _, w in units[system]]
                )
                if units.get(DEFAULT) and system != DEFAULT
                else None,
                "waits": waits,
                "wait_p50": q(waits, 0.5) if waits else float("nan"),
                "wait_p90": q(waits, 0.9) if waits else float("nan"),
                "wait_max": max(waits) if waits else float("nan"),
                "busy_s": busy,
                "audio_s": audio,
                "rtf": busy / audio if audio else float("nan"),
                # recorded since 2026-10-14; older cells have none
                "peak_gb": peak_gb,
                "load_s": last_run.get("load_s") if last_run else None,
                "load_cold_s": last_run.get("load_cold_s") if last_run else None,
                "load_warm_s": last_run.get("load_warm_s") if last_run else None,
                "machine": ", ".join(machines) if machines else None,
            }
        )
    return sorted(rows, key=lambda r: r["wer"])


WISPR_FLOW = {"wispr-flow": False, "wispr-flow-fallback": True}  # row -> usedFallbackAsr


def score_wispr_flow() -> list[dict]:
    """Wispr Flow's own ASR on the `wispr` set, as rows shaped like `score_set`'s.

    Its transcript is scored against the medoid of every grid system's transcript (it
    never votes for itself), on the clips every cell finished. The clips split on Wispr's
    own `usedFallbackAsr` flag (from the bench export): `wispr-flow` is its normal path,
    `wispr-flow-fallback` the dictations where it fell back to another ASR, which is
    what happens when its websocket is blocked. Wait is Wispr's own `e2eLatency`, stop to
    paste, so it includes its formatting pass; clips without one have no wait.
    """
    clips = {c["id"]: c for c in read_jsonl(SETS / "wispr.jsonl")}
    meta = {r["id"]: r for r in read_jsonl(WISPR / "results.jsonl")}
    every = {
        p.stem: {r["id"]: r for r in read_jsonl(p)}
        for p in sorted((RESULTS / "wispr").glob("*.jsonl"))
        if p.stem in SYSTEMS
    }
    # the clips every cell finished, Wispr's own API cell included, as score_set uses;
    # only the voters leave Wispr out (Wispr never votes for Wispr)
    cells = {name: rows for name, rows in every.items() if family(name) != "wispr"}
    if not cells:
        return []
    common = sorted(
        cid
        for cid in set(clips).intersection(*[set(rows) for rows in every.values()])
        if clips[cid].get("wispr_asr") and cid in meta
    )
    rows = []
    for name, fallback in WISPR_FLOW.items():
        ids = [cid for cid in common if bool(meta[cid].get("wispr_fallback_asr")) == fallback]
        errors = words = 0
        for cid in ids:
            voters = {s: normalise(final_text(s, cells[s][cid]), "en") for s in cells}
            names = list(voters)
            ref = min(names, key=lambda c: sum(edits(voters[c], voters[o]) for o in names if o != c))
            errors += edits(voters[ref], normalise(clips[cid]["wispr_asr"], "en"))
            words += len(voters[ref])
        if not words:
            continue
        waits = [meta[cid]["wispr_e2e_ms"] / 1000 for cid in ids if meta[cid].get("wispr_e2e_ms")]
        rows.append(
            {
                "system": name,
                "mode": "cloud",
                "n": len(ids),
                "errors": errors,
                "words": words,
                "wer": errors / words,
                "waits": waits,
                "wait_p50": q(waits, 0.5) if waits else float("nan"),
                "wait_p90": q(waits, 0.9) if waits else float("nan"),
                "wait_max": max(waits) if waits else float("nan"),
                "busy_s": float("nan"),
                "audio_s": sum(clips[cid]["duration_s"] for cid in ids),
                "rtf": float("nan"),
                "peak_gb": None,
            }
        )
    return rows


def report() -> None:
    machine = _bench_mod().format_machine()
    lines = [
        f"# ASR grid, {date.today().isoformat()}",
        "",
        f"Report built on: **{machine}**.",
        "",
        "WER: labelled sets against their references, counted the Open ASR Leaderboard's way "
        "(utils/asr_grid/oasr), with the 95% interval from resampling clips (calls for "
        f"earnings22-aa). Against default: the difference from `{DEFAULT}` in points, with the 95% interval "
        "of that difference on the same clips; a difference is real when its interval leaves out zero, "
        "whatever the two systems' own intervals do. `wispr` against the leave-one-out "
        "consensus of the other systems (agreement, not truth). Wait: "
        "seconds from release to final text. RTF: compute / audio. Peak: max of MLX peak "
        "and process physical footprint on the worst clip, weights included (cells from 2026-10-14 on). "
        "Load: cold / warm load seconds from the cell's `.runs.jsonl` (or initial load in parentheses when neither was measured separately).",
    ]
    for set_path in sorted(SETS.glob("*.jsonl")):
        rows = score_set(set_path.stem)
        if not rows:
            continue
        lines += [
            "",
            f"## {set_path.stem} ({rows[0]['n']} clips)",
            "",
            "| system | mode | WER | 95% | against default | wait p50 | p90 | max | RTF | peak | load (cold / warm) | machine |",
            "|---|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|",
        ]
        for r in rows:
            peak = "–" if r["peak_gb"] is None else f"{r['peak_gb']:.2f} GB"
            lo, hi = r.get("wer_95", (float("nan"),) * 2)
            band = "–" if lo != lo else f"{lo:.1%}–{hi:.1%}"
            lc, lw, ls = r.get("load_cold_s"), r.get("load_warm_s"), r.get("load_s")
            if lc is not None or lw is not None:
                load_cell = f"{'–' if lc is None else f'{lc:.1f}s'} / {'–' if lw is None else f'{lw:.1f}s'}"
            elif ls is not None:
                load_cell = f"{ls:.1f}s (init)"
            else:
                load_cell = "–"
            mach_cell = r.get("machine") or "–"
            lines.append(
                f"| {r['system']} | {r['mode']} | {r['wer']:.1%} | {band} "
                f"| {points(r['vs_default']) if r['vs_default'] else '–'} | {r['wait_p50']:.2f}s "
                f"| {r['wait_p90']:.2f}s | {r['wait_max']:.2f}s | {r['rtf']:.3f} | {peak} "
                f"| {load_cell} | {mach_cell} |"
            )
    path = GRID / f"{date.today().isoformat()}-report.md"
    path.write_text("\n".join(lines) + "\n")
    path.chmod(0o600)
    print("\n".join(lines))
    print(f"\n-> {path}")


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="command", required=True)
    sub.add_parser("prepare")
    r = sub.add_parser("run")
    r.add_argument("--system", choices=sorted(SYSTEMS), required=True)
    r.add_argument("--set", dest="set_name", required=True)
    r.add_argument("--limit", type=int)
    r.add_argument("--tag", help="write <system>.jsonl.<tag>, which the report ignores")
    r.add_argument(
        "--cold-load",
        action="store_true",
        help="for Core ML, also time a cold Neural Engine compile in an isolated cache directory",
    )
    c = sub.add_parser("chunk", help="a whole-file system, piece by piece, on clips from 60 s")
    c.add_argument("--system", choices=sorted(SYSTEMS), required=True)
    c.add_argument("--set", dest="set_name", required=True)
    c.add_argument("--limit", type=int)
    sub.add_parser("report")
    rc = sub.add_parser("race", help="time systems clip by clip in one process, order rotated")
    rc.add_argument("--systems", required=True, help="comma-separated; ratios are to the first")
    rc.add_argument("--set", dest="set_name", required=True)
    rc.add_argument("--limit", type=int)
    rc.add_argument("--tag", required=True, help="rows go to <system>.jsonl.<tag>")
    ag = sub.add_parser("agree", help="one system's text scored against another's")
    ag.add_argument("--system", choices=sorted(SYSTEMS), required=True)
    ag.add_argument("--against", choices=sorted(SYSTEMS), required=True)
    a = p.parse_args(argv)
    private_dir(GRID)
    if a.command == "prepare":
        prepare()
    elif a.command == "run":
        run(a.system, a.set_name, a.limit, a.tag, cold_load=a.cold_load)
    elif a.command == "chunk":
        run_chunked(a.system, a.set_name, a.limit)
    elif a.command == "race":
        race(a.systems.split(","), a.set_name, a.limit, a.tag)
    elif a.command == "agree":
        agree(a.system, a.against)
    else:
        report()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
