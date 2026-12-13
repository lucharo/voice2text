"""Parakeet v3 on Core ML (the Neural Engine), for the `parakeet-coreml` backend.

FluidAudio's compiled model files run through coremltools, with greedy TDT decoding
written here; no Swift, no MLX. The encoder takes one fixed 15 s window, so audio is
decoded in pieces of at most one window, cut at quiet moments; the live text while
the key is held is those pieces plus a decode of the audio after the last one
(backends.ParakeetCoreMLSTT.pieces, app.process_live).

Measured on an M4 Pro (#56): on 450 labelled clips (LibriSpeech clean and other,
FLEURS Spanish) 2.00 / 4.66 / 5.67% WER against 2.03 / 4.28 / 5.40% for MLX 8-bit,
the decode 0.64x MLX's (per-clip median ratio, interleaved), shorter on every clip;
peak memory 0.34 GB against 2.6 GB. The four models load in 0.1 to 0.3 s once
compiled; `import coremltools` adds 1.3 to 1.6 s, as it also imports scikit-learn,
which parakeet-mlx's librosa installs (and torch when that is installed).

The pure parts (`tdt_greedy`, `detokenize`, the window cutting through PieceDecoder)
need neither coremltools nor the model files, so the tests run without them.
"""

from __future__ import annotations

import ctypes
import json
import os
import shutil
import threading
import time
from pathlib import Path
from typing import Callable

import numpy as np

from . import coreml_windows, priority
from .backends import PieceDecoder

# The compiled models on Hugging Face. v2t downloads only the files in FILES (about
# 0.63 GB of the repo's 3.6 GB) into the Hugging Face cache, unless FluidAudio has
# already put them in its own folder, which is read first.
COREML_REPO = "FluidInference/parakeet-tdt-0.6b-v3-coreml"
COREML_DIR = (
    Path.home() / "Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3"
)
FILES = (
    "Preprocessor.mlmodelc",
    "Encoder_v2.mlmodelc",
    "Decoder.mlmodelc",
    "JointDecisionv3.mlmodelc",
    "parakeet_v3_vocab.json",
)
# A Neural Engine model that loads slower than this was prepared for the Neural Engine
# rather than read from Core ML's cache: on its first load, or after macOS evicted the
# cached copy (#207). With the cache warm the four models load in 0.1 to 0.3 s (#56), and
# the encoder took 12.6 to 20.8 s each time it was prepared, in the #207 probe.
PREPARED_S = 3.0
# Bark 3.0 Pro (ConwayResearch, CC-BY-4.0), English only, opt-in as
# transcription.model = BARK_PRO_REPO. A fine-tune of Parakeet v3 shipping Core ML
# files in FluidAudio's layout, with the same inputs and outputs, so CoreMLParakeet
# runs it unchanged. On the 2026-10 grid (#79, #80) it was more accurate than
# Parakeet v3 on noisy speech (mean -1.2 WER points over five sets), tied on clean
# read speech and dictations, at 1.1 to 1.2 times its wait.
#
# The repository ships .mlpackage files (1.23 GB), which v2t downloads from the
# evaluated revision, compiles once with Core ML (coremltools, no Xcode) under the
# names in FILES, and keeps in bark_pro_folder(); the download is deleted after.
BARK_PRO_REPO = "ConwayResearch/Underdog-Bark-3.0-Pro"
BARK_PRO_REVISION = "4b5c51e04aa8d16dda9ecdff71bc29f7360149e4"
BARK_PRO_PACKAGES = {  # compiled name (FILES) -> package in the repository
    "Preprocessor.mlmodelc": "coreml/Preprocessor.mlpackage",
    "Encoder_v2.mlmodelc": "coreml/Encoder.mlpackage",  # default function full15, 15 s
    "Decoder.mlmodelc": "coreml/Decoder.mlpackage",
    "JointDecisionv3.mlmodelc": "coreml/JointDecisionv3.mlpackage",
}
BARK_PRO_VOCAB = "coreml/parakeet_v3_vocab.json"
# Silence put before each recording, the model card's evaluated setting (and the grid's)
LEAD_SILENCE_S = {BARK_PRO_REPO: 0.25}
SAMPLE_RATE = 16000
WINDOW = 240000  # the Preprocessor's input is fixed at 1 x 240000 samples, 15 s
BLANK = 8192  # the TDT blank, which also starts the decoder off
MAX_SYMBOLS = 10  # tokens per encoder frame before forcing a step (FluidAudio's TdtConfig)
DECODER_STATE = (2, 1, 640)  # the prediction network's LSTM h and c
# Audio over one window is cut at the quietest 0.1 s within PIECE_SEARCH_S of every
# PIECE_S mark (PieceDecoder's rule), so no piece is longer than PIECE_S +
# PIECE_SEARCH_S = WINDOW. On 40 recordings of 65-286 s this gave 2.45% WER (#52).
PIECE_S = 12.0
PIECE_SEARCH_S = 3.0
# After this long unused, a 1 s silent pass at recording start wakes aned and faults back
# any compressed Espresso/Python heap pages while the user is still speaking (~69 ms warm).
IDLE_WARM_S = 60.0
WARM_LOG_S = 0.5

Predict = Callable[[int, object], tuple[object, object]]
Joint = Callable[[int, object], tuple[int, int]]


def tdt_greedy(
    frames: int,
    joint: Joint,
    predict: Predict,
    state: object,
    blank: int = BLANK,
    max_symbols: int = MAX_SYMBOLS,
) -> list[int]:
    """Greedy TDT decoding over `frames` encoder frames; the token ids emitted.

    `predict(token, state)` runs the prediction network on one token and returns
    (output, new state); `joint(t, output)` scores encoder frame `t` against that
    output and returns (token, duration in frames). A blank never feeds the
    prediction network back. A duration of 0 stays on the frame for another token,
    except after a blank or `max_symbols` tokens on one frame, where it moves on one.
    """
    out, state = predict(blank, state)  # the blank doubles as start-of-sequence
    tokens: list[int] = []
    t = emitted = 0
    while t < frames:
        token, duration = joint(t, out)
        if token != blank:
            tokens.append(token)
            out, state = predict(token, state)
            emitted += 1
        if duration == 0 and (token == blank or emitted >= max_symbols):
            duration = 1
        if duration > 0:
            emitted = 0
        t += duration
    return tokens


def detokenize(tokens: list[int], vocab: dict[int, str]) -> str:
    """SentencePiece pieces to text: '▁' marks the start of a word."""
    return "".join(vocab.get(i, "") for i in tokens).replace("\u2581", " ").strip()


def missing_files(folder: Path) -> list[str]:
    return [name for name in FILES if not (folder / name).exists()]


def incomplete_files(folder: Path) -> list[str]:
    """missing_files, plus each compiled model that lacks its coremldata.bin: a
    compiled model is a folder, whole once that last file arrived."""
    return missing_files(folder) + [
        name for name in FILES
        if name.endswith(".mlmodelc") and (folder / name).exists() and not (folder / name / "coremldata.bin").exists()
    ]


def downloaded(model: str = "") -> bool:
    """Whether `model` (a `transcription.model` for parakeet-coreml; blank for the
    default) loads without a download, by the rules model_folder() loads by. The
    menu app's Transcription Model picker reads this."""
    if model == BARK_PRO_REPO:
        return bark_pro_ready()
    if model and model != COREML_REPO:
        return not missing_files(Path(model).expanduser())
    if not missing_files(COREML_DIR):
        return True
    from .backends import hf_snapshots

    return any(not incomplete_files(snapshot) for snapshot in hf_snapshots(COREML_REPO))


def bark_pro_folder() -> Path:
    """Where v2t keeps Bark 3.0 Pro's compiled models, under the v2t home."""
    from .config import home

    return home() / "models" / "underdog-bark-3.0-pro-coreml"


def bark_pro_ready(folder: Path | None = None) -> bool:
    """True when Bark 3.0 Pro is compiled, from BARK_PRO_REVISION: its `revision`
    file is written last, so a folder that has it is whole."""
    folder = folder or bark_pro_folder()
    try:
        return not missing_files(folder) and (folder / "revision").read_text().strip() == BARK_PRO_REVISION
    except OSError:
        return False


def _bark_pro_compiled() -> Path:
    """Bark 3.0 Pro's compiled models, downloading and compiling them the first time.

    The packages go to a folder beside the compiled copy (a resumable Hugging Face
    download), each is compiled by Core ML into a folder of this process's own, which
    then replaces the compiled copy in one rename, and the download is deleted. A
    lock file keeps a second process (the menu app's engine and a CLI run) waiting
    until the first is done, then it finds the compiled copy ready.
    """
    import fcntl

    target = bark_pro_folder()
    if bark_pro_ready(target):
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    with open(target.with_name(target.name + ".lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if bark_pro_ready(target):  # compiled while this process waited
            return target
        return _bark_pro_compile(target)


def _bark_pro_compile(target: Path) -> Path:
    """Download and compile Bark 3.0 Pro into `target`; the caller holds the lock."""
    from huggingface_hub import snapshot_download

    from loguru import logger

    logger.info("Bark 3.0 Pro: downloading its Core ML files (1.23 GB), then compiling them once")
    download = target.with_name(target.name + "-download")
    patterns = [f"{package}/*" for package in BARK_PRO_PACKAGES.values()] + [BARK_PRO_VOCAB]
    source = Path(
        snapshot_download(BARK_PRO_REPO, revision=BARK_PRO_REVISION, allow_patterns=patterns, local_dir=download)
    )
    logger.info(f"Bark 3.0 Pro: compiling into {target}; the first load after takes about a minute")
    ct = _import_coremltools()
    partial = target.with_name(f"{target.name}-partial-{os.getpid()}")
    shutil.rmtree(partial, ignore_errors=True)
    partial.mkdir(parents=True)
    try:
        for name, package in BARK_PRO_PACKAGES.items():
            ct.utils.compile_model(str(source / package), str(partial / name))
        shutil.copyfile(source / BARK_PRO_VOCAB, partial / FILES[-1])
        (partial / "revision").write_text(BARK_PRO_REVISION + "\n")
        shutil.rmtree(target, ignore_errors=True)  # an incomplete or older copy
        partial.rename(target)
    finally:
        shutil.rmtree(partial, ignore_errors=True)
    shutil.rmtree(download, ignore_errors=True)
    return target


def model_folder(folder: Path | None = None, repo: str = COREML_REPO) -> Path:
    """Where the Core ML files are: `folder` when given; for Bark 3.0 Pro its compiled
    copy (compiled the first time); else FluidAudio's folder when complete, else the
    Hugging Face cache, downloading just FILES the first time."""
    if folder is not None:
        return folder
    if repo == BARK_PRO_REPO:
        return _bark_pro_compiled()
    if not missing_files(COREML_DIR):
        return COREML_DIR
    from huggingface_hub import snapshot_download

    from .backends import load_cache_first

    patterns = [f"{name}/*" if name.endswith(".mlmodelc") else name for name in FILES]

    def fetch() -> Path:
        folder = Path(snapshot_download(COREML_REPO, allow_patterns=patterns))
        missing = incomplete_files(folder)
        if missing:
            # an interrupted download: load_cache_first retries online on OSError
            raise FileNotFoundError(f"{folder} lacks {', '.join(missing)}")
        return folder

    return load_cache_first(COREML_REPO, fetch)


def _import_coremltools():
    """coremltools without the converters' optional backends.

    `import coremltools` imports transformers, torch and scikit-learn whenever they
    are installed, for converting models, which v2t never does; on a fresh install
    (mlx-lm brings transformers, librosa scikit-learn) that took 5.0 to 5.2 s against
    1.3 to 1.6 s with them hidden (2026-10-26). They are hidden only during the import
    and stay importable afterwards (the cleanup's mlx-lm needs transformers).
    """
    import sys

    hidden = [name for name in ("transformers", "torch", "sklearn") if name not in sys.modules]
    for name in hidden:
        sys.modules[name] = None  # an import of it now raises ImportError
    try:
        import coremltools
        # Absent on Python 3.14, where `import coremltools` still works and only the
        # first model load fails, blaming an egg install.
        import coremltools.libcoremlpython  # noqa: F401
    finally:
        for name in hidden:
            if sys.modules.get(name) is None:
                del sys.modules[name]
    return coremltools


# Inputs of models already dropped (a settings change that swaps the model) that Core ML
# may still be about to release: a model hands over its `_held` dict itself when it is
# freed, so no array's count changes during the handover (Core ML drops its reference
# without the GIL, #66); each array goes once its count is that dict's alone.
_orphaned: list[dict[int, np.ndarray]] = []


def orphan_held(model) -> None:
    """Keep a model's held inputs alive past the model itself: its `__del__`."""
    held = getattr(model, "_held", None)
    if held:
        _orphaned.append(held)


def release_orphaned() -> None:
    """Free the orphaned inputs Core ML has finished with (see `_release_held`)."""
    for held in list(_orphaned):
        for address in list(held):
            if ctypes.c_ssize_t.from_address(address).value == 1:
                del held[address]
        if not held:
            _orphaned.remove(held)


class CoreMLParakeet:
    """Parakeet v3's four Core ML models; `decode(audio)` for 16 kHz float32 audio.

    The Preprocessor (log-mel) runs on the CPU, the encoder, decoder and joint on
    the CPU and Neural Engine. `lead_silence_s` of silence goes before each
    recording (Bark 3.0 Pro's evaluated 0.25 s; none for Parakeet v3).
    """

    lead = 0  # samples of silence before each recording

    def __init__(
        self,
        folder: Path = COREML_DIR,
        lead_silence_s: float = 0.0,
        short_windows: bool = True,
    ):
        missing = missing_files(folder)
        if missing:
            raise SystemExit(
                f"parakeet-coreml needs Parakeet v3's Core ML files in {folder}, missing: "
                f"{', '.join(missing)}. Leave transcription.model blank to download them "
                f"from huggingface.co/{COREML_REPO}, or set backend = \"parakeet\"."
            )
        from loguru import logger

        start = time.perf_counter()
        try:
            ct = _import_coremltools()
        except ImportError as e:
            raise SystemExit(
                "parakeet-coreml needs coremltools and its native library, which has no Python 3.14 "
                "build: reinstall voice2text (uv tool install --reinstall --python 3.13 --compile-bytecode voice2text)"
            ) from e
        # Every array handed to predict(), by address, kept until Core ML has let go (_predict).
        self._held: dict[int, np.ndarray] = {}
        self._pinned: priority.PinnedFiles | None = None
        self._short_encs: tuple[tuple[int, object], ...] = ()
        self._short_lock = threading.Lock()
        self._short_thread: threading.Thread | None = None
        self._closed = False
        self._last_used = start
        logger.info(f"import coremltools {time.perf_counter() - start:.1f}s")
        units = ct.ComputeUnit
        took: dict[str, float] = {}
        prepared: list[str] = []  # Neural Engine models slow enough to have been prepared
        mapped_before = set(priority.mapped_coreml_files())

        def load(name: str, compute_units):
            began = time.perf_counter()
            loaded = ct.models.CompiledMLModel(str(folder / name), compute_units=compute_units)
            ended = time.perf_counter()
            self._last_used = ended
            seconds = took[name.removesuffix(".mlmodelc")] = ended - began
            if compute_units != units.CPU_ONLY and seconds > PREPARED_S:
                prepared.append(name.removesuffix(".mlmodelc"))
            return loaded

        self.pre = load(FILES[0], units.CPU_ONLY)
        self.enc = load(FILES[1], units.CPU_AND_NE)
        self.dec = load(FILES[2], units.CPU_AND_NE)
        self.joint = load(FILES[3], units.CPU_AND_NE)
        logger.info("Core ML models: " + ", ".join(f"{name} {s:.1f}s" for name, s in took.items()))
        if prepared:
            logger.warning(
                f"Core ML prepared {', '.join(prepared)} for the Neural Engine instead of reading "
                "its cache: a first load, or macOS had cleared that cache"
            )
        vocab = json.loads((folder / FILES[4]).read_text())
        self.vocab = {int(k): v for k, v in vocab.items()}
        self.lead = int(lead_silence_s * SAMPLE_RATE)
        # Keep the compiled BNNS weight files Core ML mapped (~35.7 MB for Parakeet v3) wired in
        # RAM so macOS cannot evict them under swap pressure (vmmap on an idle engine showed 16 KB
        # resident out of 72.6 MB mapped files).
        new_mapped = [path for path in priority.mapped_coreml_files() if path not in mapped_before]
        self._pinned = priority.PinnedFiles.pin(new_mapped)
        if self._pinned.bytes:
            logger.info(
                f"Pinned Core ML weights ({self._pinned.bytes / 2**20:.1f} MB in "
                f"{len(self._pinned.paths)} files)"
            )
        if short_windows and coreml_windows.can_build_short_windows(folder):
            self._short_thread = threading.Thread(
                target=self._prepare_short_windows,
                args=(folder, units.CPU_AND_NE, ct.models.CompiledMLModel),
                name="coreml short windows",
                daemon=True,
            )
            self._short_thread.start()

    def _prepare_short_windows(self, folder: Path, compute_units, loader) -> None:
        """Build/load 5 s and 8 s weight-shared encoder functions in the background."""
        from loguru import logger

        try:
            short_dir = coreml_windows.ensure_short_encoder(folder)
            if short_dir is None or self._closed:
                return
            loaded: list[tuple[int, object]] = []
            took: list[str] = []
            for func_name, mel_frames in coreml_windows.SHORT_WINDOWS:
                if self._closed:
                    return
                began = time.perf_counter()
                model = loader(
                    str(short_dir),
                    compute_units=compute_units,
                    function_name=func_name,
                )
                took.append(f"{func_name} {time.perf_counter() - began:.1f}s")
                loaded.append((mel_frames, model))
            with self._short_lock:
                if self._closed:
                    return
                self._short_encs = tuple(loaded)
            logger.info("Core ML short windows ready: " + ", ".join(took))
        except Exception as e:
            logger.warning(f"Core ML short windows unavailable ({e}); using 15s window")

    def wait_short_windows(self, timeout: float | None = None) -> bool:
        """Wait for background short-window loading to finish; True when active."""
        thread = getattr(self, "_short_thread", None)
        if thread is not None:
            thread.join(timeout=timeout)
        return bool(getattr(self, "_short_encs", ()))

    def _encoder_for(self, mel_len: int) -> tuple[object, int | None]:
        """Smallest ready encoder window covering `mel_len` frames, else the 15 s default."""
        for max_frames, model in getattr(self, "_short_encs", ()):
            if mel_len <= max_frames:
                return model, max_frames
        return self.enc, None

    def pieces(self) -> PieceDecoder:
        """A PieceDecoder for one recording, every piece within one window, already
        holding the lead silence: the cuts fall where a whole-file decode puts them."""
        pieces = PieceDecoder(self.window, SAMPLE_RATE, PIECE_S, PIECE_SEARCH_S)
        pieces.add(np.zeros(self.lead, np.float32))
        return pieces

    def decode(self, audio: np.ndarray) -> str:
        """Text for 16 kHz float32 audio of any length, one window per piece."""
        pieces = self.pieces()
        pieces.add(audio)
        return pieces.finish()

    def _predict(self, model, inputs: dict) -> dict:
        """`model.predict` on private copies of `inputs`, each kept referenced here.

        coremltools 9.0 wraps each NumPy input without copying it, and Core ML lets go
        of that wrapper about a second after predict() returns, on its own queue and
        without the GIL; on Python 3.12+ the release of the last reference to the
        array then segfaults (apple/coremltools#2829, fixed after 9.0; v2t #66). While
        `_held` still refers to the array, that release only drops a count. The copies
        are C-contiguous and keep their dtype, so coremltools makes no temporary of
        its own, and nothing else in Python refers to them once predict() returns.
        """
        own = {name: np.array(value, order="C", copy=True) for name, value in inputs.items()}
        for array in own.values():
            self._held[id(array)] = array
        return model.predict(own)

    def _release_held(self) -> None:
        """Free the held inputs Core ML has finished with, on this thread, with the GIL.

        An array's count is read from its object header rather than through a Python
        reference, so an array Core ML may still be releasing is never touched: only
        one whose count is down to `_held`'s own reference is dropped.
        """
        for address in list(self._held):
            if ctypes.c_ssize_t.from_address(address).value == 1:
                del self._held[address]
        release_orphaned()

    def close(self) -> None:
        """Release the pinned Core ML BNNS weight mappings and any short-window handles."""
        lock = getattr(self, "_short_lock", None)
        if lock is not None:
            with lock:
                self._closed = True
                self._short_encs = ()
        else:
            self._closed = True
            self._short_encs = ()
        pinned = getattr(self, "_pinned", None)
        if pinned is not None:
            self._pinned = None
            pinned.close()

    def __del__(self) -> None:
        self.close()
        orphan_held(self)  # Core ML may release the last inputs after the model is gone

    def warm_if_idle(self, idle_s: float = IDLE_WARM_S) -> float | None:
        """Run a 1 s silent pass after a long idle to wake the Neural Engine and fault
        compressed Core ML / Python heap pages back in while the user is still speaking."""
        if time.perf_counter() - getattr(self, "_last_used", 0.0) < idle_s:
            return None
        began = time.perf_counter()
        self.window(np.zeros(SAMPLE_RATE, np.float32))
        seconds = time.perf_counter() - began
        if seconds >= WARM_LOG_S:
            from loguru import logger

            logger.info(f"Warmed the speech model after idle ({seconds:.1f}s, while recording)")
        return seconds

    def window(self, pcm: np.ndarray) -> str:
        """Text for at most one WINDOW of audio, zero-padded to it (numpy refuses more)."""
        self._release_held()  # once per window: inputs go about a second after predict
        x = np.zeros((1, WINDOW), np.float32)
        x[0, : pcm.size] = pcm
        mel = self._predict(
            self.pre, {"audio_signal": x, "audio_length": np.array([pcm.size], np.int32)}
        )
        mel_len = mel["mel_length"].astype(np.int32)
        enc_model, max_frames = self._encoder_for(int(mel_len.reshape(-1)[0]))
        mel_in = mel["mel"]
        if max_frames is not None and max_frames < mel_in.shape[2]:
            mel_in = mel_in[:, :, :max_frames]
        enc = self._predict(enc_model, {"mel": mel_in, "mel_length": mel_len})
        frames = enc["encoder"]

        def joint(t: int, out) -> tuple[int, int]:
            j = self._predict(
                self.joint, {"encoder_step": frames[:, :, t : t + 1], "decoder_step": out}
            )
            return int(j["token_id"].reshape(-1)[0]), int(j["duration"].reshape(-1)[0])

        def predict(token: int, state):
            h, c = state
            o = self._predict(
                self.dec,
                {
                    "targets": np.array([[token]], np.int32),
                    "target_length": np.array([1], np.int32),
                    "h_in": h,
                    "c_in": c,
                }
            )
            return o["decoder"], (o["h_out"], o["c_out"])

        zeros = np.zeros(DECODER_STATE, np.float32)
        tokens = tdt_greedy(
            int(enc["encoder_length"].reshape(-1)[0]), joint, predict, (zeros, zeros)
        )
        self._last_used = time.perf_counter()
        return detokenize(tokens, self.vocab)
