"""Config + paths for v2t.

Everything lives under ~/.v2t (or $V2T_HOME, or $XDG_CONFIG_HOME/v2t):
    config.toml                  user settings
    history/history.sqlite       every transcription + metadata, one row each
    run/status.json              live state for CLI and menu-bar clients
    run/live.sock                the menu app's pill listens here (state, input level)

Zero config works: the defaults below are the shipped behaviour
(Parakeet + Qwen2.5, MLX, casual cleanup).
"""

from __future__ import annotations

import contextlib
import copy
import fcntl
import json
import os
import re
import socket
import sqlite3
import tempfile
import tomllib
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

from .hotkeys import Shortcut, parse_shortcut
from .nemotron import LANGUAGES

# Per-app processing modes applied to transcribed text before delivery (#233).
# Kept as a tuple + metadata table so a future mode (such as a terminal command
# mode) plugs in cleanly across config validation, engine dispatch, and the menu.
PROCESSING_MODES: tuple[str, ...] = ("none", "cleanup")
PROCESSING_MODE_LABELS: dict[str, str] = {
    "none": "Raw",
    "cleanup": "Cleanup",
}

# Terminals, coding editors, and coding-agent desktop apps that default to raw text
# (`none`, no LLM cleanup) when per-app processing mode is on. Each entry gives
# (display_name, bundle_ids, alias_names). Matched case-insensitively on bundle ID
# or localized app name.
DEFAULT_RAW_APPS: tuple[tuple[str, tuple[str, ...], tuple[str, ...]], ...] = (
    ("Terminal", ("com.apple.Terminal",), ()),
    ("iTerm2", ("com.googlecode.iterm2",), ("iTerm",)),
    ("Ghostty", ("com.mitchellh.ghostty",), ()),
    ("Warp", ("dev.warp.Warp-Stable", "dev.warp.Warp"), ()),
    ("WezTerm", ("com.github.wez.wezterm",), ()),
    ("kitty", ("net.kovidgoyal.kitty",), ()),
    ("Alacritty", ("org.alacritty",), ()),
    ("Hyper", ("co.zeit.hyper",), ()),
    ("Rio", ("com.raphaelamorim.rio",), ()),
    ("Tabby", ("org.tabby",), ()),
    (
        "Visual Studio Code",
        ("com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"),
        ("Code", "VS Code"),
    ),
    ("Cursor", ("com.todesktop.230313mzl4w4u92",), ()),
    ("Zed", ("dev.zed.Zed", "dev.zed.Zed-Preview"), ()),
    ("Xcode", ("com.apple.dt.Xcode",), ()),
    ("Windsurf", ("com.exafunction.windsurf",), ()),
    ("Sublime Text", ("com.sublimetext.4", "com.sublimetext.3"), ()),
    ("Claude", ("com.anthropic.claudefordesktop",), ()),
    ("Codex", ("com.openai.codex",), ()),
    ("fluide", ("com.thenewcomputer.fluide",), ()),
)

_DEFAULT_RAW_NAMES: frozenset[str] = frozenset(
    name.lower()
    for display, _bundles, aliases in DEFAULT_RAW_APPS
    for name in (display, *aliases)
)
_DEFAULT_RAW_BUNDLES: frozenset[str] = frozenset(
    bundle.lower()
    for _display, bundles, _aliases in DEFAULT_RAW_APPS
    for bundle in bundles
)


@dataclass
class Config:
    backend: str = "parakeet-coreml"  # parakeet-coreml | parakeet | whisper | qwen3-asr
    stt_model: str = ""  # blank = the backend's own default
    favour_dictionary: bool = True  # the speech model leans towards dictionary words (parakeet-coreml)
    live_transcript: bool = False  # experimental: streamed words in the pill while speaking
    preview: str = "backend"  # backend | nemotron: where the words while speaking come from
    preview_language: str = "auto"  # nemotron's language prompt (nemotron.LANGUAGES)
    cleanup_enabled: bool = True
    cleanup_engine: str = "mlx"  # mlx (in-process via mlx-lm) | ollama | apple (Apple Intelligence)
    cleanup_model: str = ""  # blank = the engine's own default
    mode: str = "casual"  # casual (default) | strict
    cleanup_per_app: bool = True  # choose processing mode (`none` | `cleanup`) by frontmost app
    app_modes: dict[str, str] = field(default_factory=dict)  # app name or bundle id -> processing mode
    hotkey: str = "fn"
    sample_rate: int = 16000
    input_device: str = ""  # a microphone's CoreAudio ID or name; blank = the Mac's default input
    pause_music: bool = False
    save_history: bool = True
    keep_last_audio: bool = True  # run/recordings/ (last N) and run/last-recording.wav
    keep_audio_count: int = 10  # how many recent recordings to keep (0 keeps none)
    ollama_url: str = "http://localhost:11434"
    # Say a phrase and a hands-free dictation starts (v2t/wake.py): through the Mac's own microphone only, paused
    # while another app records (a call); it ends after `wake_silence_s` seconds of silence, or on the hotkey
    wake_enabled: bool = False
    wake_phrase: str = "dictate"  # brief, as Luis asked; measured in utils/wake_word (19 Dec 2026)
    wake_silence_s: int = 3

    @property
    def keeps_audio(self) -> bool:
        return self.keep_last_audio and self.keep_audio_count > 0


def is_default_raw_app(app_name: str | None = None, bundle_id: str | None = None) -> bool:
    """Whether `(app_name, bundle_id)` is in the built-in terminal/editor/agent list
    that defaults to raw text (`none`) instead of LLM cleanup."""
    if bundle_id and bundle_id.strip().lower() in _DEFAULT_RAW_BUNDLES:
        return True
    if app_name and app_name.strip().lower() in _DEFAULT_RAW_NAMES:
        return True
    return False


def app_mode_override(
    app_modes: dict[str, str],
    app_name: str | None = None,
    bundle_id: str | None = None,
) -> tuple[str, str] | None:
    """Return `(matched_key, mode)` from `app_modes` for `(app_name, bundle_id)`, or None.

    Matches case-insensitively, preferring a bundle-identifier match over a display name.
    """
    if not app_modes:
        return None
    by_lower = {k.strip().lower(): (k, v) for k, v in app_modes.items() if k.strip()}
    if bundle_id and (hit := by_lower.get(bundle_id.strip().lower())) is not None:
        return hit
    if app_name and (hit := by_lower.get(app_name.strip().lower())) is not None:
        return hit
    return None


def processing_mode_for_app(
    cfg: Config,
    app_name: str | None = None,
    bundle_id: str | None = None,
) -> tuple[str, str]:
    """Effective `(mode, source)` for dictating into `(app_name, bundle_id)`.

    `mode` is in `PROCESSING_MODES` (`"none"` | `"cleanup"`).
    `source` explains why: `"off"` (global cleanup disabled), `"override"` (explicit
    entry in `[cleanup.apps]`), `"default-app"` (built-in terminal/editor/agent raw
    default), or `"global"` (fallback default).
    """
    if not cfg.cleanup_enabled:
        return ("none", "off")
    if not cfg.cleanup_per_app:
        return ("cleanup", "global")
    if hit := app_mode_override(cfg.app_modes, app_name=app_name, bundle_id=bundle_id):
        return (hit[1], "override")
    if is_default_raw_app(app_name=app_name, bundle_id=bundle_id):
        return ("none", "default-app")
    return ("cleanup", "global")


def processing_metadata() -> dict:
    """Single source of truth for per-app processing modes and built-in defaults,
    exported via `v2t config --json` so the menu app never drifts from Python."""
    return {
        "modes": [
            {"id": mode_id, "label": PROCESSING_MODE_LABELS[mode_id]}
            for mode_id in PROCESSING_MODES
        ],
        "default_raw_apps": sorted(_DEFAULT_RAW_NAMES),
        "default_raw_bundles": sorted(_DEFAULT_RAW_BUNDLES),
    }


def home() -> Path:
    """The v2t home directory. $V2T_HOME > $XDG_CONFIG_HOME/v2t > ~/.v2t."""
    if env := os.environ.get("V2T_HOME"):
        return Path(env).expanduser()
    if xdg := os.environ.get("XDG_CONFIG_HOME"):
        return Path(xdg).expanduser() / "v2t"
    return Path.home() / ".v2t"


def config_path() -> Path:
    return (
        Path(os.environ["V2T_CONFIG"]).expanduser()
        if "V2T_CONFIG" in os.environ
        else home() / "config.toml"
    )


def history_path() -> Path:
    """The SQLite history: one row per dictation or file transcription."""
    return home() / "history" / "history.sqlite"


def legacy_history_path() -> Path:
    """The JSONL history written before the database; imported into it once."""
    return home() / "history" / "transcriptions.jsonl"


def run_dir() -> Path:
    return home() / "run"


def live_socket_path() -> Path:
    """The datagram socket the menu app binds for its dictation pill."""
    return run_dir() / "live.sock"


def last_audio_path() -> Path:
    """The most recent recording's audio, kept so a cut transcription can be redone."""
    return run_dir() / "last-recording.wav"


def recordings_dir() -> Path:
    """Recent kept recordings, one WAV per dictation, named to match history rows."""
    return run_dir() / "recordings"


def unfinished_dir() -> Path:
    """The audio of the dictation under way, which a crash would lose (v2t/unfinished.py)."""
    return run_dir() / "unfinished"


_RECORDING_NAME = re.compile(
    r"^(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}Z)(?:-(\d+)|_(\d+))?\.wav$"
)


def recording_stamp(ts: str | None = None) -> str:
    """Filename-safe UTC timestamp (`2026-12-06T18-09-36Z`) matching history's `ts`."""
    moment = (
        datetime.fromisoformat(ts).astimezone(timezone.utc)
        if ts
        else datetime.now(timezone.utc)
    )
    return moment.strftime("%Y-%m-%dT%H-%M-%SZ")


def _recording_sort_key(path: Path) -> tuple[str, int, int, int, str]:
    match = _RECORDING_NAME.match(path.name)
    try:
        mtime_ns = path.stat().st_mtime_ns
    except OSError:
        mtime_ns = 0
    if not match:
        return ("", -1, 0, mtime_ns, path.name)
    stamp, row_id, seq = match.groups()
    if row_id is not None:
        return (stamp, 1, int(row_id), mtime_ns, path.name)
    return (stamp, 0, int(seq) if seq is not None else 1, mtime_ns, path.name)


def kept_recordings() -> list[Path]:
    """Kept recording WAVs in `recordings_dir()`, oldest first."""
    directory = recordings_dir()
    if not directory.is_dir():
        return []
    return sorted(
        (path for path in directory.iterdir() if path.is_file() and path.suffix == ".wav"),
        key=_recording_sort_key,
    )


def delete_recordings() -> None:
    """Delete the kept audio of every dictation, and what a crash left half written."""
    last_audio_path().unlink(missing_ok=True)
    directory = recordings_dir()
    if not directory.is_dir():
        return
    for path in directory.iterdir():
        if path.is_file() and path.name.endswith((".wav", ".wav.tmp")):
            path.unlink(missing_ok=True)
    try:
        directory.rmdir()
    except OSError:  # something else is in it
        pass


def next_recording_path(stamp: str) -> Path:
    """An unused path for `stamp` in `recordings_dir()` that always sorts after any
    existing untagged file for the same UTC second (never reusing a pruned lower index)."""
    directory = recordings_dir()
    highest = 0
    if directory.is_dir():
        for entry in directory.iterdir():
            if not entry.is_file():
                continue
            match = _RECORDING_NAME.match(entry.name)
            if match and match.group(1) == stamp and match.group(2) is None:
                highest = max(highest, int(match.group(3) or 1))
    next_seq = highest + 1
    return directory / (f"{stamp}.wav" if next_seq == 1 else f"{stamp}_{next_seq}.wav")


def recording_for_id(row_id: int, ts: str | None = None) -> Path | None:
    """Kept recording matching SQLite history `row_id` (and `ts`, when given, so a
    rebuilt database reusing low ids never points at an older recording), or None."""
    target = str(row_id)
    expected_stamp: str | None = None
    if ts:
        try:
            expected_stamp = recording_stamp(ts)
        except (TypeError, ValueError):
            return None
    for path in reversed(kept_recordings()):
        match = _RECORDING_NAME.match(path.name)
        if match and match.group(2) == target:
            if expected_stamp is not None and match.group(1) != expected_stamp:
                continue
            return path
    return None


def _private_dir(path: Path) -> Path:
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    path.chmod(0o700)
    return path


def ensure_dirs() -> None:
    _private_dir(home())
    _private_dir(history_path().parent)
    _private_dir(run_dir())


def _config_parent(path: Path) -> None:
    """Create a config parent privately, without chmodding an existing custom directory."""
    if path.parent == home():
        _private_dir(path.parent)
        return
    existed = path.parent.exists()
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if not existed:
        path.parent.chmod(0o700)


def lock_path() -> Path:
    return run_dir() / "v2t.lock"


def acquire_instance_lock():
    """Hold the single-instance lock for as long as the returned file stays open."""
    ensure_dirs()
    handle = lock_path().open("a+")
    os.chmod(handle.name, 0o600)
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        handle.close()
        raise
    handle.seek(0)
    handle.truncate()
    handle.write(str(os.getpid()))
    handle.flush()
    return handle


def running_pid() -> int | None:
    """PID holding the instance lock, or None when v2t is not running."""
    path = lock_path()
    if not path.exists():
        return None
    with path.open("a+") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            handle.seek(0)
            raw = handle.read().strip()
            return int(raw) if raw.isdigit() and int(raw) > 1 else None
        fcntl.flock(handle, fcntl.LOCK_UN)
    return None


def write_status(data: dict) -> None:
    """Atomically write private runtime status for CLI and menu-bar clients."""
    directory = run_dir()
    fd, temp_name = tempfile.mkstemp(dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as stream:
            json.dump(data, stream)
        os.replace(temp_name, directory / "status.json")
    finally:
        Path(temp_name).unlink(missing_ok=True)


def clear_status() -> None:
    (run_dir() / "status.json").unlink(missing_ok=True)


def last_error_path() -> Path:
    return run_dir() / "last-error"


def write_last_error(message: str) -> None:
    """Remember a launch failure that happened before the runtime lock existed."""
    ensure_dirs()
    path = last_error_path()
    path.write_text(" ".join(message.split()))
    path.chmod(0o600)


def read_last_error() -> str:
    try:
        return last_error_path().read_text().strip()
    except OSError:
        return ""


def clear_last_error() -> None:
    last_error_path().unlink(missing_ok=True)


def read_status() -> dict | None:
    """The running v2t's status, or None. Cleans stale or malformed state."""
    path = run_dir() / "status.json"
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text())
        pid = data["pid"]
        if not isinstance(pid, int) or pid <= 1:
            raise ValueError("invalid pid")
    except (TypeError, ValueError, KeyError, OSError):
        path.unlink(missing_ok=True)
        return None
    if running_pid() != pid:
        path.unlink(missing_ok=True)
        return None
    return data


# TOML section -> Config field. Flat dataclass, sectioned file: friendlier to edit.
_SECTIONS = {
    "transcription": {
        "backend": "backend",
        "model": "stt_model",
        "favour_dictionary": "favour_dictionary",
        "live_transcript": "live_transcript",
        "preview": "preview",
        "preview_language": "preview_language",
    },
    "cleanup": {
        "enabled": "cleanup_enabled",
        "engine": "cleanup_engine",
        "model": "cleanup_model",
        "mode": "mode",
        "per_app": "cleanup_per_app",
    },
    "hotkey": {"key": "hotkey"},
    "audio": {"sample_rate": "sample_rate", "device": "input_device"},
    "behavior": {
        "pause_music": "pause_music",
        "save_history": "save_history",
        "keep_last_audio": "keep_last_audio",
        "keep_audio_count": "keep_audio_count",
    },
    "ollama": {"url": "ollama_url"},
    "wake": {"enabled": "wake_enabled", "phrase": "wake_phrase", "silence_s": "wake_silence_s"},
}


def load(overrides: dict | None = None) -> Config:
    """Defaults < config.toml < CLI overrides. Unknown keys are ignored, not fatal."""
    cfg = Config()
    path = config_path()
    if path.exists():
        data = tomllib.loads(path.read_text())
        for section, mapping in _SECTIONS.items():
            for key, field in mapping.items():
                if key in data.get(section, {}):
                    setattr(cfg, field, data[section][key])
        if "apps" in data.get("cleanup", {}):
            raw_apps = data["cleanup"]["apps"]
            if not isinstance(raw_apps, dict):
                raise SystemExit("cleanup.apps must be a table of app = mode pairs")
            cfg.app_modes = dict(raw_apps)
    for field, value in (overrides or {}).items():
        if value is not None:
            setattr(cfg, field, value)
    _validate(cfg)
    return cfg


def _validate(cfg: Config) -> None:
    choices = {
        "backend": {"parakeet", "parakeet-coreml", "whisper", "qwen3-asr"},
        "cleanup_engine": {"mlx", "ollama", "apple"},
        "mode": {"strict", "casual"},
        "preview": {"backend", "nemotron"},
        "preview_language": set(LANGUAGES),
    }
    for attr, allowed in choices.items():
        value = getattr(cfg, attr)
        if value not in allowed:
            raise SystemExit(
                f"invalid {attr} {value!r}; choose: {', '.join(sorted(allowed))}"
            )
    cfg.hotkey = _hotkey_value(cfg.hotkey)
    if (
        isinstance(cfg.sample_rate, bool)
        or not isinstance(cfg.sample_rate, int)
        or cfg.sample_rate <= 0
    ):
        raise SystemExit("audio.sample_rate must be a positive integer")
    if (
        isinstance(cfg.keep_audio_count, bool)
        or not isinstance(cfg.keep_audio_count, int)
        or cfg.keep_audio_count < 0
    ):
        raise SystemExit("behavior.keep_audio_count must be a non-negative integer")
    if (
        isinstance(cfg.wake_silence_s, bool)
        or not isinstance(cfg.wake_silence_s, int)
        or not 1 <= cfg.wake_silence_s <= 60
    ):
        raise SystemExit("wake.silence_s must be a whole number of seconds from 1 to 60")
    if not isinstance(cfg.wake_phrase, str) or not re.search(r"[^\W_]", cfg.wake_phrase):
        raise SystemExit("wake.phrase must have at least one letter or digit")
    from v2t import wake  # here, not at the top: config loads before numpy is needed anywhere else

    if problem := wake.phrase_problem(cfg.wake_phrase):
        raise SystemExit(problem)
    for attr in (
        "cleanup_enabled",
        "cleanup_per_app",
        "favour_dictionary",
        "live_transcript",
        "pause_music",
        "save_history",
        "keep_last_audio",
        "wake_enabled",
    ):
        if not isinstance(getattr(cfg, attr), bool):
            raise SystemExit(f"{attr} must be true or false")
    for attr in ("stt_model", "cleanup_model", "ollama_url", "input_device"):
        if not isinstance(getattr(cfg, attr), str):
            raise SystemExit(f"{attr} must be a string")
    if not isinstance(cfg.app_modes, dict):
        raise SystemExit("cleanup.apps must be a table of app = mode pairs")
    allowed_modes = set(PROCESSING_MODES)
    for app_key, app_mode in cfg.app_modes.items():
        if not isinstance(app_key, str) or not app_key.strip():
            raise SystemExit("cleanup.apps keys must be non-empty app names or bundle IDs")
        if not isinstance(app_mode, str) or app_mode not in allowed_modes:
            raise SystemExit(
                f"invalid processing mode {app_mode!r} for {app_key!r}; "
                f"choose: {', '.join(PROCESSING_MODES)}"
            )


DEFAULT_TOML = """\
# v2t config — every key is optional; delete what you don't override.

[transcription]
backend = "parakeet-coreml"  # parakeet-coreml (default: Parakeet v3 on the Neural Engine)
                       # | parakeet (Parakeet on MLX) | whisper (needs voice2text[whisper])
                       # | qwen3-asr (Qwen3-ASR 1.7B: more accurate, slower; needs voice2text[qwen])
model = ""             # blank = backend default (Parakeet v3 Core ML files / parakeet-tdt-0.6b-v3
                       # / whisper-large-v3-turbo / Qwen3-ASR-1.7B-8bit); littlebearlabs/parakeet-unified-en-0.6b-mlx
                       # with backend = "parakeet" is English-only and more accurate;
                       # ConwayResearch/Underdog-Bark-3.0-Pro with parakeet-coreml is English-only,
                       # better on noisy speech (1.23 GB, compiled once into ~/.v2t/models)
favour_dictionary = true  # the speech model writes a dictionary word where the sound fits it nearly
                       # as well as its own guess (parakeet-coreml only) | false: it never does
live_transcript = false   # experimental: show the words in the pill while you speak
preview = "backend"    # backend (default): those words come from the backend | nemotron: from
                       # Nemotron Unified ASR streaming, every 0.56 s (the pasted text is unchanged)
preview_language = "auto"  # nemotron's language: auto | en | es | fr | de | ...

[cleanup]
enabled = true
engine = "mlx"         # mlx (in-process via mlx-lm, default) | ollama | apple (Apple Intelligence,
                       # macOS 26 with it turned on; runs through the menu app)
model = ""             # blank = engine default (lucharo/v2t-cleanup-0.8B-4bit / qwen3:4b-instruct-2507-q4_K_M)
mode = "casual"        # casual (punctuation + fillers only, default) | strict (restructures)
per_app = true         # pick processing mode by frontmost app (terminals/editors/agents default to raw)

# Per-app processing mode overrides ("none" | "cleanup"), keyed by app name or bundle ID:
# [cleanup.apps]
# Ghostty = "cleanup"
# Slack = "none"

[hotkey]
key = "fn"             # fn (🌐) | cmd_r | cmd_l | alt_r | alt_l | ctrl_r | ctrl_l | e.g. "cmd+u"

[audio]
sample_rate = 16000
device = ""            # blank = the Mac's default input | a microphone's name, e.g. "MacBook Pro Microphone"

[behavior]
pause_music = false
save_history = true    # one row per transcription in history/history.sqlite
keep_last_audio = true # keep recent recordings in run/recordings/ and run/last-recording.wav (v2t transcribe any that came out cut)
keep_audio_count = 10  # how many recent recordings to keep (0 keeps none)

[ollama]
url = "http://localhost:11434"

[wake]
enabled = false        # say the phrase and a hands-free dictation starts; listens through the Mac's own
                       # microphone only (macOS shows its orange dot), paused while another app records
phrase = "dictate"     # any words; the dictation starts with what you say after it
silence_s = 3          # a dictation the phrase started ends after this many seconds of silence (or the hotkey)
"""


def write_default(path: Path | None = None) -> Path:
    """Write a commented template if absent. Never clobbers an existing file."""
    path = path or config_path()
    _config_parent(path)
    if not path.exists():
        path.write_text(DEFAULT_TOML)
    path.chmod(0o600)
    return path


def write_config(text: str, path: Path | None = None) -> Path:
    """Write an explicit user config privately, preserving custom parent permissions."""
    path = path or config_path()
    _config_parent(path)
    path.write_text(text)
    path.chmod(0o600)
    return path


def settings(cfg: Config | None = None) -> dict:
    """The effective config keyed as the file spells it: `cleanup.mode`."""
    cfg = cfg or load()
    out: dict = {
        f"{section}.{key}": getattr(cfg, field)
        for section, mapping in _SECTIONS.items()
        for key, field in mapping.items()
    }
    out["cleanup.apps"] = dict(cfg.app_modes)
    return out


_BARE_TOML_KEY = re.compile(r"^[A-Za-z0-9_-]+$")


def _toml_key(key: str) -> str:
    return key if _BARE_TOML_KEY.match(key) else json.dumps(key, ensure_ascii=False)


def _hotkey_value(value: object) -> str:
    try:
        shortcut = parse_shortcut(value)
    except ValueError as error:
        raise SystemExit(str(error)) from None
    return shortcut.name if isinstance(shortcut, Shortcut) else shortcut


def _parse_setting(setting: str, raw: str) -> tuple[str, str, str, object, str | None]:
    """(section, key, field, value, TOML literal | None to delete) for one setting."""
    if setting.startswith("cleanup.apps."):
        app_key = setting[len("cleanup.apps.") :].strip()
        if not app_key:
            raise SystemExit("cleanup.apps.<app> needs an app name or bundle ID")
        if raw in ("", "default"):
            return "cleanup.apps", app_key, "app_modes", None, None
        if raw not in PROCESSING_MODES:
            raise SystemExit(
                f"invalid processing mode {raw!r} for {app_key!r}; "
                f"choose: {', '.join(PROCESSING_MODES)}, default"
            )
        return "cleanup.apps", app_key, "app_modes", raw, json.dumps(raw, ensure_ascii=False)
    section, _, key = setting.partition(".")
    field = _SECTIONS.get(section, {}).get(key)
    if field is None:
        known = ", ".join(
            [*(f"{s}.{k}" for s, m in _SECTIONS.items() for k in m), "cleanup.apps.<app>"]
        )
        raise SystemExit(f"unknown setting {setting!r}; choose: {known}")
    default = getattr(Config(), field)
    if isinstance(default, bool):
        if raw not in ("true", "false"):
            raise SystemExit(f"{setting} must be true or false")
        return section, key, field, raw == "true", raw
    if isinstance(default, int):
        try:
            value = int(raw)
        except ValueError:
            raise SystemExit(f"{setting} must be an integer") from None
        return section, key, field, value, str(value)
    if field == "hotkey":
        raw = _hotkey_value(raw)
    # A JSON string is a TOML basic string; ensure_ascii would write an emoji
    # as a surrogate pair, which TOML rejects.
    return section, key, field, raw, json.dumps(raw, ensure_ascii=False)


def set_value(setting: str, raw: str) -> Config:
    """Set one `section.key` in config.toml, as the menu app's switches do."""
    return set_values([(setting, raw)])


def set_values(pairs: list[tuple[str, str]]) -> Config:
    """Set several `section.key`s in config.toml in one write, as the menu app's
    model pickers do (a backend and its model change together).

    Only those lines change, so comments and other keys survive; a missing file
    starts from the commented template. Each value is parsed to the default's
    type and the whole config validated before anything is written, so a refused
    pair leaves the file as it was.
    """
    parsed = [_parse_setting(setting, raw) for setting, raw in pairs]
    # One writer at a time: two setters reading the same file would each put
    # back the other's old value.
    with open(_private_dir(run_dir()) / "config.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        path = config_path().resolve()  # a symlinked config (dotfiles) keeps its link
        original_text = path.read_text() if path.exists() else DEFAULT_TOML
        text = original_text
        try:
            before_doc = tomllib.loads(original_text)
        except tomllib.TOMLDecodeError as error:
            raise SystemExit(f"cannot read {path}: {error}") from None
        overrides: dict = {}
        touched_apps = any(section == "cleanup.apps" for section, *_ in parsed)
        app_modes: dict = {}
        if touched_apps and path.exists():
            raw_apps = before_doc.get("cleanup", {}).get("apps", {})
            if isinstance(raw_apps, dict):
                app_modes = dict(raw_apps)
        for section, key, attr, value, _literal in parsed:
            if section == "cleanup.apps":
                # Case-insensitive replacement so "ghostty" and "Ghostty" never coexist.
                for existing in [k for k in app_modes if k.strip().lower() == key.lower()]:
                    del app_modes[existing]
                if value is not None:
                    app_modes[key] = str(value)
            else:
                overrides[attr] = value
        if touched_apps:
            overrides["app_modes"] = app_modes
        cfg = load(overrides)
        for section, key, _, _, literal in parsed:
            if section == "cleanup.apps":
                if literal is None:
                    text = _delete_line(text, section, key, ignore_case=True)
                else:
                    text = _set_line(text, section, key, literal, ignore_case=True)
            else:
                assert literal is not None
                text = _set_line(text, section, key, literal)
        try:
            loaded = tomllib.loads(text)
        except tomllib.TOMLDecodeError as error:
            names = ", ".join(setting for setting, _ in pairs)
            raise SystemExit(f"could not write {names} to {path}: {error}") from None
        # Verify every requested change landed AND no unrelated table/key/multiline value changed.
        expected_doc = copy.deepcopy(before_doc)
        for (setting, _), (section, key, _, value, _) in zip(pairs, parsed):
            if section == "cleanup.apps":
                written_apps = loaded.get("cleanup", {}).get("apps", {})
                if not isinstance(written_apps, dict):
                    raise SystemExit(f"could not write {setting} to {path}")
                matched = [v for k, v in written_apps.items() if k.strip().lower() == key.lower()]
                if value is None:
                    if matched:
                        raise SystemExit(f"could not remove {setting} from {path}")
                elif matched != [value]:
                    raise SystemExit(f"could not write {setting} to {path}")
                expected_cleanup = expected_doc.setdefault("cleanup", {})
                if not isinstance(expected_cleanup, dict):
                    raise SystemExit(f"could not write {setting} to {path}")
                expected_apps = expected_cleanup.get("apps")
                if not isinstance(expected_apps, dict):
                    expected_apps = {}
                    expected_cleanup["apps"] = expected_apps
                for existing in [k for k in expected_apps if k.strip().lower() == key.lower()]:
                    del expected_apps[existing]
                if value is not None:
                    expected_apps[key] = value
                elif not expected_apps and "apps" not in loaded.get("cleanup", {}):
                    expected_cleanup.pop("apps", None)
            else:
                written = loaded.get(section, {}).get(key)
                if written != value:
                    raise SystemExit(f"could not write {setting} to {path}")
                expected_section = expected_doc.setdefault(section, {})
                if not isinstance(expected_section, dict):
                    raise SystemExit(f"could not write {setting} to {path}")
                expected_section[key] = value
        if loaded != expected_doc:
            names = ", ".join(setting for setting, _ in pairs)
            raise SystemExit(f"could not write {names} to {path} without changing other settings")
        _config_parent(path)
        _replace_private(path, text)
    return cfg


def _replace_private(path: Path, text: str) -> None:
    """Write a file for this user only, whole or not at all: whoever reads it meanwhile gets the old one."""
    fd, temp = tempfile.mkstemp(dir=path.parent)  # made with mode 0600
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(text)
        os.replace(temp, path)
    except BaseException:
        os.unlink(temp)
        raise


# Quote-aware TOML table key segment and assignment line patterns.
_HEADER_SEGMENT = re.compile(
    r"""\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|([A-Za-z0-9_-]+))\s*"""
)
_ASSIGNMENT_LINE = re.compile(
    r"""^(\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|([A-Za-z0-9_-]+))\s*=\s*)("(?:[^"\\]|\\.)*"|'[^']*'|[^\s#]+)(.*)$"""
)


def _parse_section_header(line: str) -> tuple[str, ...] | None:
    """Return the tuple of key segments for a `[table]` header, `()` for any other
    table header (`[[array]]` or unrecognised header) so active sections always end
    at every table boundary, or `None` when `line` is not a table header."""
    stripped = line.lstrip()
    if not stripped.startswith("["):
        return None
    if stripped.startswith("[["):
        return ()
    # Find the closing `]` outside quotes so bracketed text in trailing comments
    # (e.g. `[cleanup] # See [cleanup.apps]`) never blends into the table path.
    i, n = 1, len(stripped)
    in_quote: str | None = None
    close_idx = -1
    while i < n:
        ch = stripped[i]
        if in_quote is not None:
            if in_quote == '"' and ch == "\\":
                i += 2
                continue
            if ch == in_quote:
                in_quote = None
            i += 1
            continue
        if ch in ('"', "'"):
            in_quote = ch
        elif ch == "]":
            close_idx = i
            break
        elif ch == "#":
            break
        i += 1
    if close_idx < 0:
        return ()
    trailing = stripped[close_idx + 1 :].lstrip()
    if trailing and not trailing.startswith("#"):
        return ()
    body = stripped[1:close_idx]
    parts: list[str] = []
    pos = 0
    while True:
        seg = _HEADER_SEGMENT.match(body, pos)
        if not seg:
            return ()
        if seg.group(1) is not None:
            try:
                parts.append(json.loads(f'"{seg.group(1)}"'))
            except json.JSONDecodeError:
                return ()
        elif seg.group(2) is not None:
            parts.append(seg.group(2))
        else:
            parts.append(seg.group(3))
        pos = seg.end()
        if pos == len(body):
            return tuple(parts)
        if body[pos] != ".":
            return ()
        pos += 1


def _assignment_key(match: re.Match) -> str:
    if match.group(2) is not None:
        return json.loads(f'"{match.group(2)}"')
    if match.group(3) is not None:
        return match.group(3)
    return match.group(4)


def _keys_match(found: str, target: str, ignore_case: bool) -> bool:
    return found.strip().lower() == target.strip().lower() if ignore_case else found == target


def _advance_multiline(line: str, delim: str | None) -> str | None:
    """Track TOML multiline string delimiters (`\"\"\"` / `'''`) across lines so text
    inside multiline strings is never parsed as a table header or assignment."""
    i, n = 0, len(line)
    in_single: str | None = None
    while i < n:
        if delim is not None:
            if delim == '"""' and line[i] == "\\":
                i += 2
                continue
            if line.startswith(delim, i):
                delim = None
                i += 3
                continue
            i += 1
            continue
        if in_single is not None:
            if in_single == '"' and line[i] == "\\":
                i += 2
                continue
            if line[i] == in_single:
                in_single = None
            i += 1
            continue
        ch = line[i]
        if ch == "#":
            break
        if line.startswith('"""', i):
            delim = '"""'
            i += 3
            continue
        if line.startswith("'''", i):
            delim = "'''"
            i += 3
            continue
        if ch in ('"', "'"):
            in_single = ch
        i += 1
    return delim


def _delete_line(text: str, section: str, key: str, *, ignore_case: bool = False) -> str:
    """Remove `key` from `[section]`, keeping comments and other entries intact."""
    target_section = tuple(section.split("."))
    lines = text.splitlines()
    out: list[str] = []
    current: tuple[str, ...] | None = None
    multiline: str | None = None
    for line in lines:
        if multiline is not None:
            out.append(line)
            multiline = _advance_multiline(line, multiline)
            continue
        if (header := _parse_section_header(line)) is not None:
            current = header
            out.append(line)
            continue
        next_multiline = _advance_multiline(line, None)
        if next_multiline is None and current == target_section and (match := _ASSIGNMENT_LINE.match(line)):
            if _keys_match(_assignment_key(match), key, ignore_case):
                continue
        out.append(line)
        multiline = next_multiline
    return "\n".join(out) + "\n"


def _set_line(
    text: str, section: str, key: str, literal: str, *, ignore_case: bool = False
) -> str:
    """Replace `key`'s value in `[section]`, keeping its trailing comment; add the
    key at the end of the section, or the section at the end of the file."""
    target_section = tuple(section.split("."))
    lines = text.splitlines()
    formatted_key = _toml_key(key)
    current: tuple[str, ...] | None = None
    last_in_section: int | None = None
    multiline: str | None = None
    replaced = False
    out: list[str] = []
    for line in lines:
        if multiline is not None:
            out.append(line)
            multiline = _advance_multiline(line, multiline)
            if current == target_section:
                last_in_section = len(out) - 1
            continue
        if (header := _parse_section_header(line)) is not None:
            current = header
            out.append(line)
            if current == target_section:
                last_in_section = len(out) - 1
            continue
        next_multiline = _advance_multiline(line, None)
        if (
            next_multiline is None
            and current == target_section
            and (match := _ASSIGNMENT_LINE.match(line))
            and _keys_match(_assignment_key(match), key, ignore_case)
        ):
            if not replaced:
                if ignore_case:
                    indent = line[: len(line) - len(line.lstrip())]
                    out.append(f"{indent}{formatted_key} = {literal}{match.group(6)}")
                else:
                    out.append(f"{match.group(1)}{literal}{match.group(6)}")
                replaced = True
                continue
            if ignore_case:
                # Deduplicate differently-cased keys inside `[cleanup.apps]`.
                continue
        out.append(line)
        multiline = next_multiline
        if current == target_section and line.strip():
            last_in_section = len(out) - 1
    if replaced:
        return "\n".join(out) + "\n"
    if last_in_section is None:
        out += ([""] if out and out[-1].strip() else []) + [
            f"[{section}]",
            f"{formatted_key} = {literal}",
        ]
    else:
        out.insert(last_in_section + 1, f"{formatted_key} = {literal}")
    return "\n".join(out) + "\n"


# --- history: one big table, one row per dictation or file transcription ----
# The tuple is the whole schema. A new column is appended here and added to an
# existing database on its next open; booleans are 0/1; `extra` holds, as JSON,
# whatever a writer sent that has no column yet.
HISTORY_COLUMNS: tuple[tuple[str, str], ...] = (
    ("ts", "TEXT NOT NULL"),  # UTC, ISO 8601
    ("trigger", "TEXT"),  # hold | latched | file
    ("source", "TEXT"),  # the audio file, for `v2t transcribe`
    ("device", "TEXT"),  # input device the recording came from
    ("sample_rate", "INTEGER"),
    ("audio_s", "REAL"),
    ("rms", "REAL"),  # level over the whole recording, full scale = 1
    ("peak", "REAL"),
    ("zero_frac", "REAL"),  # share of exactly-zero samples (a dead input)
    ("loud_frac", "REAL"),  # share of 100 ms frames with speech-level sound
    ("level_warning", "TEXT"),  # what the user was warned about, if anything
    ("backend", "TEXT"),
    ("model", "TEXT"),
    ("streamed", "INTEGER"),
    ("stt_s", "REAL"),
    ("cleanup_engine", "TEXT"),
    ("cleanup_model", "TEXT"),
    ("mode", "TEXT"),
    ("app", "TEXT"),  # frontmost app dictated into (#233)
    ("processing_mode", "TEXT"),  # none | cleanup (per-app resolved mode, #233)
    ("cleanup_chunks", "INTEGER"),
    ("cleanup_guarded", "INTEGER"),  # chunks pasted raw: length changed too much
    ("cleanup_limited", "INTEGER"),  # chunks pasted raw: hit the token limit
    ("cleanup_s", "REAL"),
    ("replacements", "INTEGER"),  # dictionary replacements that fired
    ("paste_s", "REAL"),
    ("raw", "TEXT"),
    ("clean", "TEXT"),
    ("outcome", "TEXT"),  # pasted | printed | recovered (after a crash) | error: <reason>
    ("host", "TEXT"),
    ("version", "TEXT"),
    ("extra", "TEXT"),  # JSON
)
HISTORY_BOOLS = frozenset({"streamed"})


def _history_db() -> sqlite3.Connection:
    """The history database, created (and the old JSONL imported) on first use."""
    path = history_path()
    _private_dir(path.parent)
    con = sqlite3.connect(path)
    path.chmod(0o600)  # journal files inherit the database's mode
    con.row_factory = sqlite3.Row
    con.execute(
        "CREATE TABLE IF NOT EXISTS transcriptions (id INTEGER PRIMARY KEY, "
        + ", ".join(f"{name} {kind}" for name, kind in HISTORY_COLUMNS)
        + ")"
    )
    con.execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")
    present = {row["name"] for row in con.execute("PRAGMA table_info(transcriptions)")}
    for name, kind in HISTORY_COLUMNS:
        if name not in present:  # a column added since this database was made
            kind = kind.replace(" NOT NULL", "")
            con.execute(f"ALTER TABLE transcriptions ADD COLUMN {name} {kind}")
    con.commit()
    _import_legacy_history(con)
    return con


def _import_legacy_history(con: sqlite3.Connection) -> int:
    """Rows the pre-database JSONL has gained since the last open. The file is left alone.

    `meta.legacy_offset` is how many bytes of it are in the database. A v2t
    from before the database keeps appending to the file until it is
    restarted, so every open imports the complete lines past the offset. The
    rows and the new offset land in one write transaction: a crash midway
    leaves nothing behind and the next open imports again, and a second
    process opening at the same time waits for the lock and finds the offset.
    """
    path = legacy_history_path()
    marker = "SELECT value FROM meta WHERE key = 'legacy_offset'"
    row = con.execute(marker).fetchone()
    done = int(row[0]) if row else 0
    if not path.exists() or path.stat().st_size <= done:
        return 0
    con.execute("BEGIN IMMEDIATE")
    try:
        row = con.execute(marker).fetchone()
        done = int(row[0]) if row else 0
        with path.open("rb") as f:
            f.seek(done)
            data = f.read()
        complete = data.rfind(b"\n") + 1  # a line still being written waits
        count = 0
        for line in data[:complete].decode("utf-8", "replace").splitlines():
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(record, dict) or not record.get("ts"):
                continue
            record.setdefault("trigger", "file" if record.get("source") else "hold")
            record.setdefault(
                "outcome", "printed" if record.get("source") else "pasted"
            )
            _insert_history(con, record)
            count += 1
        con.execute(
            "INSERT OR REPLACE INTO meta (key, value) VALUES ('legacy_offset', ?)",
            (str(done + complete),),
        )
        con.execute("COMMIT")
    except BaseException:
        con.execute("ROLLBACK")
        raise
    return count


def _insert_history(con: sqlite3.Connection, record: dict) -> int:
    known = [name for name, _kind in HISTORY_COLUMNS]
    row = {name: record[name] for name in known if name in record}
    extra = {k: v for k, v in record.items() if k not in known and k != "id"}
    if extra:
        row["extra"] = json.dumps(extra, ensure_ascii=False)
    for name in HISTORY_BOOLS:
        if row.get(name) is not None:
            row[name] = int(bool(row[name]))
    names = list(row)
    cursor = con.execute(
        f"INSERT INTO transcriptions ({', '.join(names)}) "
        f"VALUES ({', '.join('?' * len(names))})",
        [row[name] for name in names],
    )
    return int(cursor.lastrowid)


def append_history(record: dict) -> int:
    """Add one row and return its SQLite id. `ts`, `host` and `version` are filled in when absent.

    Storage trouble surfaces as OSError, like the file it replaced.
    """
    from . import __version__

    record = {
        "ts": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "host": socket.gethostname(),
        "version": __version__,
        **record,
    }
    try:
        con = _history_db()
        try:
            row_id = _insert_history(con, record)
            con.commit()
            return row_id
        finally:
            con.close()
    except sqlite3.Error as error:
        raise OSError(f"history database: {error}") from error


def ordered_replacements(replacements: list[tuple[str, str]]) -> list[tuple[str, str]]:
    """The replacements in the order they apply: one per heard side (the first line,
    ignoring case), longest heard side first, then alphabetically, so "new york => NYC"
    runs before "york => Yorkshire". The iPhone app uses the same rule
    (`PersonalDictionary.applyReplacements`): iCloud sync gives each device the same
    entries but not the same line order, so file order would differ between devices."""
    seen: set[str] = set()
    rules = []
    for heard, written in replacements:
        if heard.lower() not in seen:
            seen.add(heard.lower())
            rules.append((heard, written))
    return sorted(rules, key=lambda rule: (-len(rule[0]), rule[0].lower()))


def replacements_fired(text: str, replacements: list[tuple[str, str]]) -> list[str]:
    """The `heard => written` entries that change `text`, in the order they apply."""
    fired = []
    for heard, written in ordered_replacements(replacements):
        rewritten = apply_replacements(text, [(heard, written)])
        if rewritten != text:
            fired.append(f"{heard} => {written}")
        text = rewritten
    return fired


def dictionary_path() -> Path:
    return home() / "dictionary.txt"


DICTIONARY_HEADER = """\
# v2t dictionary — one entry per line. Two kinds:
#   Term                 a name, product or jargon the recogniser gets wrong;
#                        the cleanup model is told to spell it exactly like this
#   heard => written     an exact replacement applied after cleanup (case-insensitive)
# Lines starting with # are ignored. `v2t dictionary import-wispr` merges Wispr Flow's.
"""


@contextlib.contextmanager
def dictionary_lock():
    """Held around a read-modify-write of dictionary.txt (`v2t dictionary add`,
    `import-wispr`). The menu app's iCloud sync takes the same lock around its own
    read, merge and write (v2t/native/DictionarySync.swift), so neither writes over
    entries the other added meanwhile; a deletion that never happened would then
    reach the iPhone. A hand edit takes no lock: the sync checks the file is
    unchanged before it writes."""
    path = dictionary_path().with_name("dictionary.lock")
    _config_parent(path)
    with path.open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def dictionary_mtime() -> float:
    """Modification time of dictionary.txt, or 0 when absent (cheap change check)."""
    try:
        return dictionary_path().stat().st_mtime
    except OSError:
        return 0.0


def read_dictionary() -> tuple[list[str], list[tuple[str, str]]]:
    """(terms, replacements) from dictionary.txt; missing file means both empty."""
    path = dictionary_path()
    if not path.exists():
        return [], []
    terms: list[str] = []
    replacements: list[tuple[str, str]] = []
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if "=>" in line:
            heard, _, written = line.partition("=>")
            if heard.strip() and written.strip():
                replacements.append((heard.strip(), written.strip()))
        else:
            terms.append(line)
    return terms, replacements


def write_dictionary(terms: list[str], replacements: list[tuple[str, str]]) -> Path:
    """Rewrite dictionary.txt privately: terms first, then replacements, deduped."""
    path = dictionary_path()
    _config_parent(path)
    seen: set[str] = set()
    lines = [DICTIONARY_HEADER]
    if path.exists():  # keep the user's own comments; the header is re-emitted
        header_lines = set(DICTIONARY_HEADER.splitlines())
        for line in path.read_text().splitlines():
            if line.lstrip().startswith("#") and line not in header_lines:
                lines.append(line)
    for term in terms:
        if term.lower() not in seen:
            seen.add(term.lower())
            lines.append(term)
    for heard, written in replacements:
        key = f"{heard.lower()} => {written.lower()}"
        if key not in seen:
            seen.add(key)
            lines.append(f"{heard} => {written}")
    _replace_private(path.resolve(), "\n".join(lines) + "\n")
    return path


# Spelled-out acronyms: two or more single capital letters separated by spaces, dots,
# hyphens or dot-and-space ("C L I", "F.A.Q.", "C-L-I", "A. I."), with an optional
# plural or possessive s on the last ("F A Qs", "C L I's"). Speech models write them
# in about one dictation in sixteen (12 of 208 with Parakeet v3 on Core ML, 23 with
# Bark 3.0 Pro, #81), and cleanup cannot join them: its guard keeps words as spoken.
# A run that ends inside a word ("C L I'm") is left whole rather than joined short of
# that word ("CL I'm"): without a full stop or an s to end it, no letter may follow it.
_SPELLED = re.compile(
    r"(?<![\w.'’-])([A-Z](?:(?:\. |[ .-])[A-Z])+)"
    r"(?:(s['’]?|['’]s)(?![\w'’-])|(\.)(?![\w'’-])"
    r"|(?![\w'’-])(?!(?:\. |[ .-])[A-Z](?![a-z])))"
)
# verbs that follow "I" the pronoun but not an acronym ("the C L I I think"), even in
# a question ("does the C L I mean"), so not do, have, want or the modals
_AFTER_PRONOUN = frozenset("think guess mean feel believe wonder remember am".split())


def join_spelled_acronyms(text: str, *, sentence_stops: bool = True) -> str:
    """"C L I" -> "CLI", "F.A.Q." -> "FAQ", "F A Qs" -> "FAQs": runs of single
    capital letters written as one word, before the replacements, so a
    `heard => written` line can still restyle the result ("US => U.S.").

    Left alone: runs of "I" only ("I I think"); an "I" that starts a clause ("the
    C L I I think" or "C L I I can" -> "CLI I") or a sentence ("I S S H in" -> "I SSH in"); and letters spaced with full stops
    unless one ends them ("A. I." joins, "option B. C was" does not), though dotted
    letters before such a gap still join ("the F.A.Q. I think" -> "the FAQ. I think").
    A dotted acronym joins without its last full stop before a lowercase word or a
    comma, and with it at the end of the text or a quote; before a capital or a digit
    ("the U.S. Congress", "the F.A.Q. Then") that stop may end a sentence or not, so
    the acronym stays as written. A replacement's heard side (`sentence_stops` false)
    always drops it.
    """

    def join(match: re.Match) -> str:
        run, plural, dot = match.group(1), match.group(2) or "", match.group(3) or ""
        letters = re.findall(r"[A-Z]", run)
        rest = text[match.end() :]
        if set(letters) == {"I"}:
            return match.group()
        start = text[: match.start()].rstrip()
        if sentence_stops and run.startswith("I ") and len(letters) > 2 and (not start or start[-1] in ".!?"):
            # "I S S H into the server": a sentence's own I, then the acronym
            return "I " + join_spelled_acronyms(match.group()[2:], sentence_stops=sentence_stops)
        if not (plural or dot):
            if ". " in run:  # perhaps a sentence ending, then a one-letter word
                cut = run.rfind(". ") + 1
                if ". " in run[:cut]:
                    return match.group()
                return join_spelled_acronyms(run[:cut], sentence_stops=sentence_stops) + run[cut:]
            following = re.match(r"\s+([\w'’]+)", rest)
            if run.endswith(" I") and (
                run.endswith(" I I")
                or (following and following.group(1).lower() in _AFTER_PRONOUN)
            ):
                return join_spelled_acronyms(run[:-2], sentence_stops=sentence_stops) + " I"
        if dot and "." in run and not plural:  # the acronym's own full stop
            if not sentence_stops or re.match(r"\s*[a-z,;:]", rest):
                dot = ""  # mid-sentence: "the U.S. office" -> "the US office"
            elif rest.strip() and not re.match(r"[\"”)\]]", rest):
                return match.group()  # "the U.S. Congress" or "the F.A.Q. Then": unclear

        return "".join(letters) + plural + dot

    return _SPELLED.sub(join, text)


def apply_replacements(text: str, replacements: list[tuple[str, str]]) -> str:
    """Whole-word, case-insensitive `heard => written` substitutions.

    The text comes with its spelled-out acronyms joined, so a heard side written
    that way also matches joined: "A B testing => A/B testing" matches "AB testing"
    as well as "a b testing", and "U.S. => United States" matches "US". They apply in
    `ordered_replacements` order, each to the text the ones before it left.
    """
    import re

    for heard, written in ordered_replacements(replacements):
        pattern = re.escape(heard)
        # one-letter words capitalised, so "a b testing" is heard as "AB testing" too
        letters = re.sub(r"(?<![\w'’])[a-z](?![\w'’])", lambda m: m.group().upper(), heard)
        joined = join_spelled_acronyms(letters, sentence_stops=False)
        if joined != letters:
            pattern = f"(?:{re.escape(joined)}|{pattern})"
        text = re.sub(
            rf"(?<!\w){pattern}(?!\w)",
            lambda _match, written=written: written,  # literal: no \1 or \g<> parsing
            text,
            flags=re.IGNORECASE,
        )
    return text


def read_history() -> list[dict]:
    """Every row, oldest first, without its empty columns."""
    if not history_path().exists() and not legacy_history_path().exists():
        return []
    con = _history_db()
    try:
        rows = con.execute("SELECT * FROM transcriptions ORDER BY id").fetchall()
    finally:
        con.close()
    records = []
    for row in rows:
        record = {key: row[key] for key in row.keys() if row[key] is not None}
        for name in HISTORY_BOOLS:
            if name in record:
                record[name] = bool(record[name])
        if "extra" in record:
            record = {**json.loads(record.pop("extra")), **record}
        records.append(record)
    return records


if __name__ == "__main__":
    # ponytail: one runnable check for the trust-boundary logic (paths + merge + io).
    import tempfile

    with tempfile.TemporaryDirectory() as d:
        os.environ["V2T_HOME"] = d
        os.environ.pop("XDG_CONFIG_HOME", None)
        os.environ.pop("V2T_CONFIG", None)

        assert home() == Path(d), "V2T_HOME must win"
        assert load().backend == "parakeet-coreml", "default backend"
        assert load({"mode": "casual"}).mode == "casual", "override wins"
        assert load({"mode": None}).mode == "casual", "None override ignored"

        p = write_default()
        assert p.exists() and "qwen3" in p.read_text(), "template written"
        before = p.read_text()
        write_default()
        assert p.read_text() == before, "never clobbers existing config"
        # config.toml round-trips through the loader
        assert load().cleanup_engine == "mlx", "toml parsed"

        legacy_history_path().parent.mkdir(parents=True, exist_ok=True)
        legacy_history_path().write_text(
            '{"ts": "2026-01-01T00:00:00+00:00", "raw": "old", "clean": "Old."}\n'
            "not json\n"
        )
        append_history({"raw": "héllo", "clean": "Hello.", "streamed": True})
        rows = read_history()
        assert [r["clean"] for r in rows] == ["Old.", "Hello."], "import, then append"
        assert rows[0]["trigger"] == "hold" and rows[1]["streamed"] is True
        assert rows[1]["ts"].endswith("+00:00") and rows[1]["version"], "filled in"
        assert read_history() == rows, "nothing new in the file: nothing imported"

        os.environ.pop("V2T_HOME")
        os.environ["XDG_CONFIG_HOME"] = d
        assert home() == Path(d) / "v2t", "XDG fallback"

    print("config.py: all checks passed")
