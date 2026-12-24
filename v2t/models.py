"""The menu app's model pickers: which models v2t offers, and the state of each.

`v2t config --json` prints `pickers()` as its `models` section, so the Swift menu
draws the rows without knowing any model itself. The list is
`backends.STT_CHOICES` and `backends.CLEANUP_CHOICES`; this module adds, for this
Mac and this config, whether each is downloaded, whether it can be picked, whether
it is the one in use, and the `config set` pairs that switch to it.

Checks are file lookups only (no model import, no network), so the menu's call
stays near the 60 ms it took before.
"""

from __future__ import annotations

import importlib.util
import os
from pathlib import Path
from urllib.parse import urlparse

from . import backends, config

# The module each extra brings, to tell whether it is installed.
_EXTRA_MODULES = {"whisper": "mlx_whisper", "qwen": "mlx_audio"}


def _extra_installed(extra: str) -> bool:
    return not extra or importlib.util.find_spec(_EXTRA_MODULES[extra]) is not None


def _default_model(backend: str) -> str:
    if backend in backends.STT:
        return backends.STT[backend].default_model
    return backends.CLEANUP[backend].default_model


def _ollama_pulled(tag: str) -> bool:
    """Whether Ollama holds `tag` (`name:tag` or `namespace/name:tag`), from its manifest file."""
    root = Path(os.environ.get("OLLAMA_MODELS") or Path.home() / ".ollama" / "models")
    name, _, version = tag.partition(":")
    if "/" not in name:
        name = f"library/{name}"
    return (root / "manifests" / "registry.ollama.ai" / name / (version or "latest")).is_file()


def _ollama_host(url: str) -> str:
    """The host in ollama.url; the URL itself when it does not parse (config.toml
    accepts any string, and a bad one must not break the pickers)."""
    try:
        return urlparse(url).hostname or url
    except ValueError:
        return url


def _whole_whisper(repo: str) -> bool:
    """A Whisper snapshot with its weights, as WhisperSTT needs; config.json alone is
    an interrupted download."""
    return any((s / "weights.safetensors").exists() or (s / "weights.npz").exists()
               for s in backends.hf_snapshots(repo))


def _downloaded(choice: backends.ModelChoice, cfg: config.Config) -> bool | None:
    """True or False for a model v2t loads; None for Off, or for an Ollama on
    another machine, whose models this Mac cannot see."""
    if choice.backend in ("off", "apple"):  # Apple's model comes with macOS
        return None
    model = choice.model or _default_model(choice.backend)
    if choice.backend == "ollama":
        local = _ollama_host(cfg.ollama_url) in ("localhost", "127.0.0.1", "::1")
        return _ollama_pulled(model) if local else None
    if choice.backend == "parakeet-coreml":
        from . import coreml

        return coreml.downloaded(choice.model)
    if choice.backend == "whisper" and not Path(model).is_dir():
        return _whole_whisper(model)
    return backends.cached_locally(model)


def _download_dir(choice: backends.ModelChoice) -> str | None:
    """The Hugging Face cache folder a first use downloads into, so the menu app can
    show how far a download has got by its size; None when v2t does not download
    the model there (Off, Ollama, Bark's compiled copy, a local folder)."""
    model = choice.model or _default_model(choice.backend)
    if choice.backend in ("off", "ollama", "apple") or "/" not in model or Path(model).expanduser().is_dir():
        return None
    if choice.backend == "parakeet-coreml" and choice.model:  # Bark: compiled into the v2t home
        return None
    try:
        from huggingface_hub import constants
    except ImportError:
        return None
    return str(Path(constants.HF_HUB_CACHE) / f"models--{model.replace('/', '--')}")


def _size(gb: float) -> str:
    return f"{gb:.2g} GB"


def _row(choice: backends.ModelChoice, cfg: config.Config, current: bool, default: bool,
         settings: list[list[str]], chosen: bool | None = None) -> dict:
    downloaded = _downloaded(choice, cfg)
    available, note = True, ""
    if not _extra_installed(choice.extra):
        available, note = False, "needs an extra install, see v2t's docs"
    elif choice.backend == "apple":
        note = "built into macOS"
    elif choice.backend == "ollama" and downloaded is None:
        note = f"on {_ollama_host(cfg.ollama_url)}"
    elif choice.backend == "ollama" and not downloaded:
        available = False
        note = f"needs: ollama pull {choice.model or _default_model('ollama')}"
    elif downloaded:
        note = f"{_size(choice.size_gb)}, downloaded"
    elif downloaded is False:
        note = f"downloads {_size(choice.size_gb)} on first use"
    return {
        "id": choice.backend + (f":{choice.model}" if choice.model else ""),
        "label": choice.label + (" (default)" if default else ""),
        "size_gb": None if choice.backend == "apple" else choice.size_gb,  # macOS holds Apple's model
        "downloaded": downloaded,
        "available": available,
        "current": current,
        # the model that runs when this picker's feature is on: for cleanup, the one
        # config.toml names even while cleanup is off (the window says what it would use)
        "chosen": current if chosen is None else chosen,
        "note": note,
        "download_dir": _download_dir(choice) if downloaded is False else None,
        "set": settings,
        # what this Mac must have for the menu app to list the row: "apple-intelligence",
        # which only the app can check (CleanupRows in v2t/native/AppleCleanup.swift)
        "requires": choice.requires,
    }


def _custom(model: str) -> dict:
    """A model set by hand in config.toml that no row offers: shown ticked, not pickable."""
    return {
        "id": "custom", "label": backends.short_model(model), "size_gb": None,
        "downloaded": None, "available": False, "current": True, "chosen": True,
        "note": "set in config.toml", "download_dir": None, "set": [],
    }


def transcription(cfg: config.Config) -> list[dict]:
    default = config.Config()
    in_use = (cfg.backend, cfg.stt_model or _default_model(cfg.backend))
    rows = []
    for choice in backends.STT_CHOICES:
        if choice.backend not in backends.STT:
            continue
        rows.append(_row(
            choice, cfg,
            current=in_use == (choice.backend, choice.model or _default_model(choice.backend)),
            default=(choice.backend, choice.model) == (default.backend, default.stt_model),
            settings=[["transcription.backend", choice.backend], ["transcription.model", choice.model]],
        ))
    if not any(row["current"] for row in rows):
        rows.append(_custom(cfg.stt_model or cfg.backend))
    return rows


def cleanup(cfg: config.Config) -> list[dict]:
    default = config.Config()
    in_use = (
        ("off", "") if not cfg.cleanup_enabled
        else (cfg.cleanup_engine, backends.cleanup_model_id(cfg.cleanup_engine, cfg.cleanup_model))
    )
    chosen = (cfg.cleanup_engine, backends.cleanup_model_id(cfg.cleanup_engine, cfg.cleanup_model))
    rows = []
    for choice in backends.CLEANUP_CHOICES:
        if choice.backend == "off":
            rows.append(_row(choice, cfg, current=in_use[0] == "off", default=False,
                             settings=[["cleanup.enabled", "false"]], chosen=False))
            continue
        model = (choice.backend, choice.model or _default_model(choice.backend))
        rows.append(_row(
            choice, cfg,
            current=in_use == model,
            chosen=chosen == model,
            default=(choice.backend, choice.model) == (default.cleanup_engine, default.cleanup_model),
            settings=[["cleanup.enabled", "true"], ["cleanup.engine", choice.backend],
                      ["cleanup.model", choice.model]],
        ))
    if not any(row["current"] for row in rows):
        rows.append(_custom(cfg.cleanup_model or cfg.cleanup_engine))
    return rows


def pickers(cfg: config.Config) -> dict:
    """The `models` section of `v2t config --json`."""
    rows = cleanup(cfg)
    return {
        "transcription": transcription(cfg),
        "cleanup": rows,
        # cleanup is off and config.toml names a model no row offers: its short name,
        # for the window's "Turn it on to use …" (the picker itself lists no such row)
        "cleanup_custom": "" if any(row["chosen"] for row in rows)
        else backends.short_model(cfg.cleanup_model or cfg.cleanup_engine),
    }
