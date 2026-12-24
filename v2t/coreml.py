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
compiled; loading only `coremltools.libcoremlpython`'s native `_MLModelProxy` takes
about 2 ms instead of 1.3 to 1.6 s for `import coremltools`, falling back to the full
package only when the `.so` cannot be found (and for Bark 3.0 Pro's one-time compile).

The pure parts (`tdt_greedy`, `detokenize`, the window cutting through PieceDecoder)
need neither coremltools nor the model files, so the tests run without them.
"""

from __future__ import annotations

import ctypes
import json
import os
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Callable, Iterable, NamedTuple

import numpy as np

from . import coreml_windows, priority
from .backends import PieceDecoder
from .term_bias import TermBias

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
# evaluated revision, quantises `Encoder.mlpackage` locally to weight-shared per-channel
# symmetric int8 (`full15` default + `short8` 8 s window, halving the encoder from 1,197
# to 600 MB), compiles once with Core ML (coremltools, no Xcode) under the names in FILES,
# and keeps in bark_pro_folder(); the download is deleted after. On 120 interleaved English
# clips on an M1 Pro (#92), int8 + short8 cut median wait from 186.5 to 92.8 ms (0.41x,
# faster on 120/120 clips) with identical 8.608% WER; first cold ANE compile (30.8 s full15,
# 21.9 s short8) runs inside the startup helper (STT_PRIMER) so it never blocks the hotkey.
BARK_PRO_REPO = "ConwayResearch/Underdog-Bark-3.0-Pro"
BARK_PRO_REVISION = "4b5c51e04aa8d16dda9ecdff71bc29f7360149e4"
BARK_PRO_ENCODER_FORMAT = "int8"
BARK_PRO_PACKAGES = {  # compiled name (FILES) -> package in the repository
    "Preprocessor.mlmodelc": "coreml/Preprocessor.mlpackage",
    "Encoder_v2.mlmodelc": "coreml/Encoder.mlpackage",  # quantised locally to int8 (full15 + short8)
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
Joint = Callable[[int, object], tuple]  # (token, duration), then the candidates for a TermBias


def tdt_greedy(
    frames: int,
    joint: Joint,
    predict: Predict,
    state: object,
    blank: int = BLANK,
    max_symbols: int = MAX_SYMBOLS,
    bias: TermBias | None = None,
) -> list[int]:
    """Greedy TDT decoding over `frames` encoder frames; the token ids emitted.

    `predict(token, state)` runs the prediction network on one token and returns
    (output, new state); `joint(t, output)` scores encoder frame `t` against that
    output and returns (token, duration in frames). A blank never feeds the
    prediction network back. A duration of 0 stays on the frame for another token,
    except after a blank or `max_symbols` tokens on one frame, where it moves on one.

    With `bias`, the user's dictionary terms, `joint` also returns its likeliest token ids and
    their logits, and a term that fits whole from here is written in place of the model's words.
    """
    out, state = predict(blank, state)  # the blank doubles as start-of-sequence
    tokens: list[int] = []
    t = emitted = 0
    held = -1  # the frame a term's last token stayed on: none starts there, or one could repeat
    while t < frames:
        token, duration, *candidates = reply = joint(t, out)
        if bias and candidates and t != held:
            term = bias.look(joint, predict, frames, blank, max_symbols, t, emitted, out, state, reply)
            if term:
                found, out, state = term
                tokens += [i for i, _, _ in found]
                began, (_, last, t) = t, found[-1]
                emitted = (emitted if t == began else 0) + sum(at == t for _, at, _ in found)
                held = t if last == t else -1
                continue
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


def _bark_pro_has_revision(folder: Path) -> bool:
    """True when `folder` holds a complete compiled Bark 3.0 Pro at BARK_PRO_REVISION
    (either the legacy fp16 encoder or the current int8 encoder)."""
    try:
        return not missing_files(folder) and (folder / "revision").read_text().strip() == BARK_PRO_REVISION
    except OSError:
        return False


def bark_pro_ready(folder: Path | None = None) -> bool:
    """True when Bark 3.0 Pro is compiled at BARK_PRO_REVISION with the current int8
    encoder format: its `revision` file is written last, so a folder that has both is whole."""
    folder = folder or bark_pro_folder()
    try:
        return (
            _bark_pro_has_revision(folder)
            and (folder / "encoder_format").read_text().strip() == BARK_PRO_ENCODER_FORMAT
        )
    except OSError:
        return False


def _has_bark_scratch(target: Path) -> bool:
    """Whether stale partial/backup/download folders sit beside `target`."""
    if not target.parent.exists():
        return False
    return (
        any(target.parent.glob(f"{target.name}-partial-*"))
        or any(target.parent.glob(f"{target.name}-old-*"))
        or target.with_name(target.name + "-download").exists()
    )


def _bark_pro_compiled() -> Path:
    """Bark 3.0 Pro's compiled models, downloading and compiling them the first time.

    The packages go to a folder beside the compiled copy (a resumable Hugging Face
    download), the encoder is quantised to weight-shared per-channel symmetric int8
    (`full15` + `short8`), each package is compiled by Core ML into a folder of this
    process's own, which then replaces the compiled copy atomically, and the download
    is deleted. A lock file keeps a second process (the menu app's engine and a CLI run)
    waiting until the first is done, then it finds the compiled copy ready.
    """
    import fcntl

    target = bark_pro_folder()
    if bark_pro_ready(target) and not _has_bark_scratch(target):
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    with open(target.with_name(target.name + ".lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        _recover_and_cleanup_bark_scratch(target)
        if bark_pro_ready(target):  # compiled while this process waited, or recovered
            shutil.rmtree(target.with_name(target.name + "-download"), ignore_errors=True)
            return target
        return _bark_pro_compile(target)


def _recover_and_cleanup_bark_scratch(target: Path) -> None:
    """Recover from an interrupted atomic swap and remove stale scratch (caller holds lock).

    If Stop killed a helper between `target.rename(backup)` and `partial.rename(target)`,
    `target` is absent while a completed `partial` (int8) or a valid `old` backup still
    exists beside it; promote the completed `partial` first, else restore `old`, before
    deleting leftover scratch folders.
    """
    if not target.exists():
        for cand in sorted(target.parent.glob(f"{target.name}-partial-*")):
            if cand.is_dir() and bark_pro_ready(cand):
                cand.rename(target)
                break
    if not target.exists():
        for cand in sorted(target.parent.glob(f"{target.name}-old-*")):
            if cand.is_dir() and _bark_pro_has_revision(cand):
                cand.rename(target)
                break
    for pattern in (f"{target.name}-partial-*", f"{target.name}-old-*"):
        for stray in target.parent.glob(pattern):
            shutil.rmtree(stray, ignore_errors=True)


def _bark_pro_compile(target: Path) -> Path:
    """Download, quantise the encoder to int8, and compile Bark 3.0 Pro into `target`;
    the caller holds the lock."""
    from huggingface_hub import snapshot_download

    from loguru import logger

    logger.info(
        "Bark 3.0 Pro: downloading its Core ML files (1.23 GB), then building its int8 encoder once"
    )
    download = target.with_name(target.name + "-download")
    patterns = [f"{package}/*" for package in BARK_PRO_PACKAGES.values()] + [BARK_PRO_VOCAB]
    try:
        source = Path(
            snapshot_download(
                BARK_PRO_REPO, revision=BARK_PRO_REVISION, allow_patterns=patterns, local_dir=download
            )
        )
    except Exception as error:
        if _bark_pro_has_revision(target):
            logger.warning(
                f"Bark 3.0 Pro: could not download packages to rebuild the int8 encoder ({error}); "
                "using the existing compiled copy"
            )
            return target
        raise

    logger.info(
        f"Bark 3.0 Pro: quantising encoder to int8 and compiling into {target}; "
        "the first load after prepares the Neural Engine"
    )
    ct = _import_coremltools()
    pid = os.getpid()
    partial = target.with_name(f"{target.name}-partial-{pid}")
    int8_pkg = target.with_name(f"{target.name}-partial-{pid}-encoder-int8.mlpackage")
    work_dir = target.with_name(f"{target.name}-partial-{pid}-work")
    backup = target.with_name(f"{target.name}-old-{pid}")
    for path in (partial, int8_pkg, work_dir, backup):
        shutil.rmtree(path, ignore_errors=True)
    partial.mkdir(parents=True)
    try:
        for name, package in BARK_PRO_PACKAGES.items():
            if name == FILES[1]:  # Encoder_v2.mlmodelc -> int8 multifunction (full15 + short8)
                coreml_windows.quantize_multifunction_int8(
                    source / package, int8_pkg, work_dir=work_dir
                )
                ct.utils.compile_model(str(int8_pkg), str(partial / name))
                shutil.rmtree(int8_pkg, ignore_errors=True)
                shutil.rmtree(work_dir, ignore_errors=True)
            else:
                ct.utils.compile_model(str(source / package), str(partial / name))
        shutil.copyfile(source / BARK_PRO_VOCAB, partial / FILES[-1])
        (partial / "encoder_format").write_text(BARK_PRO_ENCODER_FORMAT + "\n")
        (partial / "revision").write_text(BARK_PRO_REVISION + "\n")
        if target.exists():
            target.rename(backup)
        try:
            partial.rename(target)
        except Exception:
            if backup.exists() and not target.exists():
                backup.rename(target)
            raise
        shutil.rmtree(backup, ignore_errors=True)
    finally:
        for path in (partial, int8_pkg, work_dir):
            shutil.rmtree(path, ignore_errors=True)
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


class _ComputeUnit:
    """ComputeUnit names accepted by `coremltools.libcoremlpython._MLModelProxy`."""

    ALL = "ALL"
    CPU_AND_GPU = "CPU_AND_GPU"
    CPU_ONLY = "CPU_ONLY"
    CPU_AND_NE = "CPU_AND_NE"


class _ProxyCompiledModel:
    """`coremltools.models.CompiledMLModel`'s predict path straight on `_MLModelProxy`.

    `CompiledMLModel` checks `data`, casts any float16 NumPy inputs to float32, and
    calls `_MLModelProxy(path, compute_units.name, "", {}, None).predict(data, None)`.
    Calling the native proxy directly skips `import coremltools` (~1.3 s warm, #222).
    """

    def __init__(
        self,
        proxy_cls,
        path: str,
        compute_units: str,
        function_name: str | None = None,
    ):
        if not isinstance(path, str):
            raise TypeError('The "path" parameter must be of type "str".')
        if function_name is None:
            function_name = ""
        if not isinstance(function_name, str):
            raise TypeError('The "function_name" parameter must be of type "str".')
        unit = compute_units.name if hasattr(compute_units, "name") else compute_units
        self._proxy = proxy_cls(path, unit, function_name, {}, None)

    def predict(self, data: dict) -> dict:
        if not isinstance(data, dict):
            raise TypeError(f'"data" parameter must be a dict, but got {type(data)}.')
        prepared = {
            key: (
                value.astype(np.float32)
                if isinstance(value, np.ndarray) and value.dtype == np.float16
                else value
            )
            for key, value in data.items()
        }
        return self._proxy.predict(prepared, None)


def _find_libcoremlpython() -> Path | None:
    """Locate `coremltools`' native `libcoremlpython` `.so` without importing `coremltools`."""
    import importlib.machinery
    import importlib.util
    import sys

    if "coremltools" in sys.modules and sys.modules["coremltools"] is None:
        return None
    try:
        spec = importlib.util.find_spec("coremltools")
    except (ImportError, ValueError):
        return None
    if spec is None or not spec.submodule_search_locations:
        return None
    for location in spec.submodule_search_locations:
        directory = Path(location)
        for suffix in importlib.machinery.EXTENSION_SUFFIXES:
            candidate = directory / f"libcoremlpython{suffix}"
            if candidate.is_file():
                return candidate
    return None


def _import_libcoremlpython():
    """Load `coremltools.libcoremlpython` directly from its `.so`, or return None to fall back.

    Registers the extension under `sys.modules["coremltools.libcoremlpython"]` without
    importing `coremltools`: a later full `import coremltools` (e.g. Bark 3.0 Pro's
    `compile_model`) then reuses the same module instead of re-running pybind11's type
    registration (`type "_MLModelProxy" is already registered`).
    """
    import importlib.util
    import sys

    if "coremltools" in sys.modules and sys.modules["coremltools"] is None:
        return None
    if "coremltools.libcoremlpython" in sys.modules:
        existing = sys.modules["coremltools.libcoremlpython"]
        return existing if existing is not None and hasattr(existing, "_MLModelProxy") else None
    so_path = _find_libcoremlpython()
    if so_path is None:
        return None
    spec = importlib.util.spec_from_file_location("coremltools.libcoremlpython", str(so_path))
    if spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    sys.modules["coremltools.libcoremlpython"] = module
    try:
        spec.loader.exec_module(module)
    except Exception:
        sys.modules.pop("coremltools.libcoremlpython", None)
        return None
    if not hasattr(module, "_MLModelProxy"):
        sys.modules.pop("coremltools.libcoremlpython", None)
        return None
    return module


def _import_coremltools(*, require_native: bool = True):
    """coremltools without the converters' optional backends.

    `import coremltools` imports transformers, torch and scikit-learn whenever they
    are installed, for converting models, which v2t never does; on a fresh install
    (mlx-lm brings transformers, librosa scikit-learn) that took 5.0 to 5.2 s against
    1.3 to 1.6 s with them hidden (2026-10-26). They are hidden only during the import
    and stay importable afterwards (the cleanup's mlx-lm needs transformers).
    Pass `require_native=False` for pure-Python MIL/package passes (such as
    `quantize_multifunction_int8`) that do not execute Core ML models.
    """
    import sys

    hidden = [name for name in ("transformers", "torch", "sklearn") if name not in sys.modules]
    for name in hidden:
        sys.modules[name] = None  # an import of it now raises ImportError
    try:
        import coremltools

        if require_native:
            # Absent on Python 3.14 and non-macOS hosts, where `import coremltools`
            # still works and only the first model load fails, blaming an egg install.
            import coremltools.libcoremlpython  # noqa: F401
    finally:
        for name in hidden:
            if sys.modules.get(name) is None:
                del sys.modules[name]
    return coremltools


def _import_coreml_runtime():
    """`(runtime, label)` for running compiled Core ML models.

    Prefers loading only `coremltools.libcoremlpython`'s `_MLModelProxy` (~2 ms);
    falls back to `_import_coremltools()` when the `.so` cannot be found or loaded.
    """
    import types

    native = _import_libcoremlpython()
    if native is not None:
        proxy_cls = native._MLModelProxy

        def compiled_model(
            path: str,
            compute_units: str = _ComputeUnit.ALL,
            function_name: str | None = None,
        ):
            try:
                return _ProxyCompiledModel(
                    proxy_cls, path, compute_units, function_name=function_name
                )
            except TypeError:
                if not isinstance(path, str) or (
                    function_name is not None and not isinstance(function_name, str)
                ):
                    raise
                ct = _import_coremltools()
                unit = compute_units.name if hasattr(compute_units, "name") else compute_units
                kwargs = {"compute_units": getattr(ct.ComputeUnit, unit)}
                if function_name is not None:
                    kwargs["function_name"] = function_name
                return ct.models.CompiledMLModel(path, **kwargs)

        runtime = types.SimpleNamespace(
            ComputeUnit=_ComputeUnit,
            models=types.SimpleNamespace(CompiledMLModel=compiled_model),
        )
        return runtime, "libcoremlpython"
    return _import_coremltools(), "coremltools"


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


class _ShortEncoder(NamedTuple):
    """One short-window Core ML encoder handle: dispatches when `mel_len <= max_frames`,
    passing `mel[:, :, :input_frames]` (or the full 15 s mel when `input_frames` is None
    or >= `mel.shape[2]`)."""

    max_frames: int
    model: object
    input_frames: int | None = None


def short_windows(folder: Path) -> list[tuple[str, int, int]]:
    """The shorter encoder windows `folder`'s model has or can be given, shortest first:
    each one's function name, the most mel frames it takes and the width it is fed. Bark 3.0
    Pro's `short8` is built in; Parakeet v3's `w5` and `w8` are derived (coreml_windows)."""
    builtin = coreml_windows.builtin_short_windows(folder)
    if builtin or not coreml_windows.can_build_short_windows(folder):
        return list(builtin)
    return [(name, frames, frames) for name, frames in coreml_windows.SHORT_WINDOWS]


def load_short_window(folder: Path, window: tuple[str, int, int]) -> tuple[_ShortEncoder, float]:
    """One of `short_windows(folder)`, and the seconds Core ML took to load it."""
    name, max_frames, input_frames = window
    path = folder / FILES[1]
    if not coreml_windows.builtin_short_windows(folder):
        path = coreml_windows.ensure_short_encoder(folder)
        if path is None:
            raise RuntimeError("the shorter windows cannot be built")
    ct, _ = _import_coreml_runtime()
    began = time.perf_counter()
    model = ct.models.CompiledMLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_NE, function_name=name)
    return _ShortEncoder(max_frames, model, input_frames), time.perf_counter() - began


# What the helper process of ShortWindows runs, and its exit code when Core ML had to prepare
# the window: only a later load can tell whether macOS kept what was prepared.
WINDOW_PRIMER = "import sys; from v2t import coreml; sys.exit(coreml.prime_short_window(*sys.argv[1:]))"
HAD_TO_PREPARE = 3
# Preparing one window asks for 1.2 to 1.5 GB of disk at once and keeps about 0.6 GB (the
# Neural Engine compiler's log, an M1 Pro on macOS 27, 23 Dec 2026).
WINDOW_DISK_BYTES = 1_500_000_000


def prime_short_window(folder: str, name: str) -> int:
    """Load one shorter window in this process; the exit code for WINDOW_PRIMER."""
    window = next(window for window in short_windows(Path(folder)) if window[0] == name)
    _, seconds = load_short_window(Path(folder), window)
    return HAD_TO_PREPARE if seconds > PREPARED_S else 0


def spare_disk_bytes() -> int | None:
    """What macOS says it can give to files it could do without, where Core ML keeps its
    prepared models: far less than what is free, as it clears them to keep room. On an M1 Pro
    with 13.3 GB free of 494 GB it was 1.0 GB. None when macOS does not say."""
    from Foundation import NSURL, NSURLVolumeAvailableCapacityForOpportunisticUsageKey

    volume = NSURL.fileURLWithPath_("/Library/Caches")
    ok, spare, _ = volume.getResourceValue_forKey_error_(
        None, NSURLVolumeAvailableCapacityForOpportunisticUsageKey, None
    )
    return int(spare) if ok and spare is not None else None


class ShortWindows:
    """Adds the shorter windows to a CoreMLParakeet already in use, one at a time.

    When macOS has cleared Core ML's cache, a window takes 24 to 40 s to prepare, in one call
    that holds Python's GIL. So a helper process loads each first, and again if it had to
    prepare it: `add` runs only once a helper has read the window from the cache, and then
    takes a fraction of a second. Call `ready` now and then, and `add` when it says so and
    nothing is being dictated. A window that cannot be had is left out, with a line in the
    log: the 15 s one gives the same words.
    """

    def __init__(self, model: CoreMLParakeet):
        from loguru import logger

        self.log = logger
        self.model = model
        self.waiting = short_windows(model.folder)
        self.helper: subprocess.Popen | None = None
        self.prepared = False  # the helper before this one had to prepare the window
        # `v2t serve` closes from another thread than the one that starts helpers
        self.lock = threading.Lock()
        self.closed = False

    def ready(self) -> bool:
        """Whether `add` can read the next window now; starts the helper that makes it so."""
        if not self.waiting:
            return False
        helper = self.helper
        if helper is None:
            self._start_helper()
            return False
        code = helper.poll()
        if code is None or code == 0:
            return code == 0
        if code == HAD_TO_PREPARE and not self.prepared:
            self.prepared = True
            self._start_helper()
        elif code == HAD_TO_PREPARE:
            self._give_up("macOS does not keep what Core ML prepares")
        else:
            self._give_up(f"the helper that prepares them exited with {code}")
        return False

    def _start_helper(self) -> None:
        with self.lock:
            if self.closed or not self.waiting:
                return
            name = self.waiting[0][0]
            spare = spare_disk_bytes()
            if not self.prepared and spare is not None and spare < WINDOW_DISK_BYTES:
                self._give_up(
                    f"the disk is nearly full: macOS can spare {spare / 1e9:.1f} GB "
                    f"and preparing one takes {WINDOW_DISK_BYTES / 1e9:.1f} GB"
                )
                return
            try:
                self.helper = subprocess.Popen(
                    [sys.executable, "-c", WINDOW_PRIMER, str(self.model.folder), name],
                    stdin=subprocess.DEVNULL,
                )
            except OSError as error:
                self._give_up(str(error))
                return
            self.log.info(f"Preparing the shorter window {name} in a helper process (pid {self.helper.pid})")

    def _give_up(self, why: str) -> None:
        names = " and ".join(name for name, _, _ in self.waiting)
        self.log.info(f"Leaving out the shorter windows ({names}): {why}. Short dictations take a little longer")
        self.waiting, self.helper = [], None

    def add(self) -> None:
        """Load the window `ready` said yes to."""
        waiting = self.waiting
        if not waiting:  # closed meanwhile
            return
        try:
            seconds = self.model.add_short_window(waiting[0])
        except Exception as error:
            self._give_up(str(error))
            return
        self.log.info(f"Core ML short window {waiting[0][0]} added in {seconds:.1f}s")
        self.waiting, self.helper, self.prepared = waiting[1:], None, False

    def close(self) -> None:
        """End a helper still at work, and start no other: the model is going."""
        with self.lock:
            self.closed, self.waiting = True, []
            if self.helper is not None and self.helper.poll() is None:
                self.helper.kill()
                self.helper.wait()
            self.helper = None


class CoreMLParakeet:
    """Parakeet v3's four Core ML models; `decode(audio)` for 16 kHz float32 audio.

    The Preprocessor (log-mel) runs on the CPU, the encoder, decoder and joint on
    the CPU and Neural Engine. `lead_silence_s` of silence goes before each
    recording (Bark 3.0 Pro's evaluated 0.25 s; none for Parakeet v3). Without
    `short_windows` only the 15 s encoder loads, which takes any recording: ShortWindows
    adds the shorter ones, which only make it faster, once the model is in use.
    """

    lead = 0  # samples of silence before each recording
    bias: TermBias | None = None  # the user's dictionary terms, when they are favoured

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
            ct, runtime_name = _import_coreml_runtime()
        except ImportError as e:
            raise SystemExit(
                "parakeet-coreml needs coremltools and its native library, which has no Python 3.14 "
                "build: reinstall voice2text (uv tool install --reinstall --python 3.13 --compile-bytecode voice2text)"
            ) from e
        # Every array handed to predict(), by address, kept until Core ML has let go (_predict).
        self._held: dict[int, np.ndarray] = {}
        self._pinned: tuple[priority.PinnedFiles, ...] = ()
        self.folder = folder
        self._short_encs: tuple[_ShortEncoder, ...] = ()
        self._last_used = start
        logger.info(f"import {runtime_name} {time.perf_counter() - start:.1f}s")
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
        if short_windows:
            self._load_short_windows()
        vocab = json.loads((folder / FILES[4]).read_text())
        self.vocab = {int(k): v for k, v in vocab.items()}
        self.lead = int(lead_silence_s * SAMPLE_RATE)
        self._pin_mapped_since(mapped_before)

    def _load_short_windows(self) -> None:
        """Load every shorter window now, building `w5`/`w8` first if they are not there."""
        from loguru import logger

        loaded: list[_ShortEncoder] = []
        took: list[tuple[str, float]] = []
        try:
            for window in short_windows(self.folder):
                encoder, seconds = load_short_window(self.folder, window)
                loaded.append(encoder)
                took.append((window[0], seconds))
        except Exception as e:
            logger.warning(f"Core ML short windows unavailable ({e}); using 15s window")
            return
        if not took:
            return
        self._last_used = time.perf_counter()
        self._short_encs = tuple(loaded)
        logger.info("Core ML short windows: " + ", ".join(f"{name} {s:.1f}s" for name, s in took))
        if prepared := [name for name, s in took if s > PREPARED_S]:
            logger.warning(
                f"Core ML prepared {', '.join(prepared)} for the Neural Engine instead of "
                "reading its cache: a first load, or macOS had cleared that cache"
            )

    def add_short_window(self, window: tuple[str, int, int]) -> float:
        """Load one shorter window into a model already in use; the seconds it took."""
        mapped_before = set(priority.mapped_coreml_files())
        encoder, seconds = load_short_window(self.folder, window)
        self._short_encs = tuple(sorted((*self._short_encs, encoder), key=lambda e: e.max_frames))
        self._pin_mapped_since(mapped_before)
        return seconds

    def _pin_mapped_since(self, mapped_before: set[Path]) -> None:
        """Keep the compiled BNNS weight files Core ML mapped (~35.7 MB for Parakeet v3) wired in
        RAM so macOS cannot evict them under swap pressure (vmmap on an idle engine showed 16 KB
        resident out of 72.6 MB mapped files)."""
        pinned = priority.PinnedFiles.pin(
            [path for path in priority.mapped_coreml_files() if path not in mapped_before]
        )
        self._pinned = (*self._pinned, pinned)
        if pinned.bytes:
            from loguru import logger

            logger.info(f"Pinned Core ML weights ({pinned.bytes / 2**20:.1f} MB in {len(pinned.paths)} files)")

    def _encoder_for(self, mel_len: int) -> tuple[object, int | None]:
        """Smallest ready encoder window covering `mel_len` frames, else the 15 s default.

        Returns `(model, input_frames)` where `input_frames` is the mel width the function
        declares (`None` means pass the full 15 s mel without slicing).
        """
        for entry in getattr(self, "_short_encs", ()):
            if mel_len <= entry.max_frames:
                return entry.model, entry.input_frames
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

    def favour(self, terms: Iterable[str]) -> None:
        """Favour these dictionary terms from the next window on; none turns it off."""
        self.bias = TermBias(terms, self.vocab) or None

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
        own = {
            name: np.array(
                value,
                dtype=np.float32
                if isinstance(value, np.ndarray) and value.dtype == np.float16
                else None,
                order="C",
                copy=True,
            )
            for name, value in inputs.items()
        }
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
        self._short_encs = ()
        for pinned in getattr(self, "_pinned", ()):
            pinned.close()
        self._pinned = ()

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
        enc_model, input_frames = self._encoder_for(int(mel_len.reshape(-1)[0]))
        mel_in = mel["mel"]
        if input_frames is not None and input_frames < mel_in.shape[2]:
            mel_in = mel_in[:, :, :input_frames]
        enc = self._predict(enc_model, {"mel": mel_in, "mel_length": mel_len})
        frames = enc["encoder"]

        bias = self.bias

        def joint(t: int, out) -> tuple:
            j = self._predict(
                self.joint, {"encoder_step": frames[:, :, t : t + 1], "decoder_step": out}
            )
            best = int(j["token_id"].reshape(-1)[0]), int(j["duration"].reshape(-1)[0])
            if not bias or "top_k_ids" not in j:  # Bark 3.0 Pro's joint names only its best token
                return best
            return *best, j["top_k_ids"].reshape(-1).tolist(), j["top_k_logits"].reshape(-1).tolist()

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
            int(enc["encoder_length"].reshape(-1)[0]), joint, predict, (zeros, zeros), bias=bias
        )
        self._last_used = time.perf_counter()
        return detokenize(tokens, self.vocab)
