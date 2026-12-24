"""v2t command line.

v2t                 run push-to-talk (default)
v2t transcribe      transcribe existing audio files (no microphone)
v2t serve           the model on 127.0.0.1 over OpenAI's transcription API
v2t setup           guided first-run config (pick models, detect Ollama)
    v2t history         show or search past transcriptions
    v2t dictionary      names and jargon to spell right (add / import-wispr / apply)
    v2t config          show resolved config + paths   (--init to write a template)
    v2t status          live state line (off / starting / idle / recording / …)
    v2t stop            stop a running v2t
    v2t menubar         install/open the optional native menu-bar app
    v2t service         start the menu app automatically at login
    v2t agents          install or inspect v2t skills for coding agents
    v2t update          is a newer v2t out, and the commands that upgrade it
"""

from __future__ import annotations

import argparse
import json
import os
import signal
import subprocess
import sys
import threading
import time
from contextlib import contextmanager
from pathlib import Path

from . import config


def cmd_run(argv: list[str]) -> int:
    p = argparse.ArgumentParser(prog="v2t", description="push-to-talk voice-to-text")
    p.add_argument("--config", help="path to a config.toml")
    p.add_argument(
        "--backend",
        choices=["parakeet", "parakeet-coreml", "whisper", "qwen3-asr"],
        help="override transcription backend",
    )
    p.add_argument("--model", help="override STT model")
    p.add_argument(
        "--cleanup-engine", choices=["mlx", "ollama", "apple"], help="override cleanup engine"
    )
    p.add_argument("--cleanup-model", help="override cleanup model")
    p.add_argument(
        "--no-cleanup",
        action="store_true",
        help="paste raw transcription, skip LLM cleanup",
    )
    cleanup_mode = p.add_mutually_exclusive_group()
    cleanup_mode.add_argument(
        "--casual",
        action="store_true",
        help="light cleanup (punctuation + fillers only) — the default",
    )
    cleanup_mode.add_argument(
        "--strict",
        action="store_true",
        help="full cleanup (restructures, removes false starts)",
    )
    p.add_argument(
        "--pause-music",
        action="store_true",
        help="pause media while recording (needs nowplaying-cli)",
    )
    a = p.parse_args(argv)

    if a.config:
        os.environ["V2T_CONFIG"] = a.config
    overrides = {
        "backend": a.backend,
        "stt_model": a.model,
        "cleanup_engine": a.cleanup_engine,
        "cleanup_model": a.cleanup_model,
        "cleanup_enabled": False if a.no_cleanup else None,
        "mode": "casual" if a.casual else ("strict" if a.strict else None),
        "pause_music": True if a.pause_music else None,
    }
    cfg = config.load(overrides)

    from . import LOADING_STARTED, __version__, app  # lazy: needs audio + MLX, unlike the commands above

    # the engine's first line: which v2t this is, and how long its code took to load,
    # which is long when the install left no bytecode (#207)
    app.logger.info(
        f"v2t {__version__} starting (pid {os.getpid()}, {sys.executable}): "
        f"loading its code took {time.perf_counter() - LOADING_STARTED:.1f}s"
    )
    if cfg.pause_music and not _which("nowplaying-cli"):
        from loguru import logger

        logger.warning(
            "nowplaying-cli not found (brew install nowplaying-cli) — music pause disabled."
        )
        cfg.pause_music = False
    if os.environ.get("V2T_LAUNCH_CONTEXT") != "menubar":
        if app.check_and_request_permissions():
            _restart_after_microphone_grant()
    voice = app.VoiceToText(cfg)
    voice.reloadable = all(value is None for value in overrides.values())
    voice.run()
    return 0


def _restart_after_microphone_grant() -> None:
    """Replace this process so audio initialises with the grant that just landed.

    Guarded by V2T_RESTARTED so a grant that still fails cannot loop.
    """
    if os.environ.get("V2T_RESTARTED"):
        return
    from loguru import logger

    logger.info("Microphone permission granted; restarting v2t so audio can use it...")
    env = dict(os.environ, V2T_RESTARTED="1")
    # sys.orig_argv keeps the real interpreter invocation (console script or -m v2t).
    os.execve(sys.executable, list(sys.orig_argv), env)


@contextmanager
def _step(label: str):
    """A step that says what it is doing while it does it (design tenet: be communicative).

    Live elapsed seconds on an interactive stderr, one plain line when piped.
    """
    start = time.perf_counter()
    done = threading.Event()

    def tick():
        while not done.wait(0.1):
            sys.stderr.write(f"\r  {label}… {time.perf_counter() - start:5.1f}s\033[K")
            sys.stderr.flush()

    ticker = threading.Thread(target=tick, daemon=True) if sys.stderr.isatty() else None
    if ticker:
        ticker.start()
    else:
        print(f"  {label}…", file=sys.stderr)
    try:
        yield
    finally:
        done.set()
        elapsed = time.perf_counter() - start
        if ticker:
            ticker.join()
            sys.stderr.write(f"\r  {label} {elapsed:5.1f}s\033[K\n")
            sys.stderr.flush()
        else:  # piped: no live line, so close the step with its timing
            print(f"  {label} {elapsed:5.1f}s", file=sys.stderr)


def _audio_seconds(path: Path) -> float:
    """Clip length via ffprobe (ships with the ffmpeg both backends decode with); 0 if unknown."""
    try:
        probe = subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-show_entries",
                "format=duration",
                "-of",
                "csv=p=0",
                str(path),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        return float(probe.stdout.strip())
    except (FileNotFoundError, ValueError):
        return 0.0


def _clock(seconds: float) -> str:
    return f"{int(seconds) // 60}:{int(seconds) % 60:02d}"


def _transcribe_files(cfg, paths: list[Path], clean: bool) -> int:
    from . import backends

    stt_label = backends.short_model(
        cfg.stt_model or backends.STT[cfg.backend].default_model
    )
    cleanup_label = backends.short_model(
        backends.cleanup_model_id(cfg.cleanup_engine, cfg.cleanup_model)
    )
    banner = f"v2t transcribe · {stt_label}"
    if clean:
        banner += f" + {cleanup_label} ({cfg.mode})"
    print(
        f"{banner} · {len(paths)} file{'s' if len(paths) > 1 else ''}", file=sys.stderr
    )

    vocabulary, replacements = config.read_dictionary()
    with _step(f"loading {stt_label}"):
        stt = backends.make_stt(cfg.backend, cfg.stt_model)
        backends.favour_dictionary(stt, cfg.favour_dictionary, vocabulary, replacements)
    cleaner = None
    if clean:
        with _step(f"loading {cleanup_label}"):
            cleaner = backends.make_cleanup(
                cfg.cleanup_engine, cfg.cleanup_model, cfg.ollama_url
            )
            cleaner.vocabulary = tuple(vocabulary)

    chunks = []
    for index, path in enumerate(paths, 1):
        seconds = _audio_seconds(path)
        prefix = f"[{index}/{len(paths)}] " if len(paths) > 1 else ""
        length = f"  ({_clock(seconds)})" if seconds else ""
        print(f"{prefix}{path.name}{length}", file=sys.stderr)

        started = time.perf_counter()
        with _step("transcribing"):
            raw = stt.transcribe(str(path))
        stt_s = time.perf_counter() - started
        text, cleanup_s = raw, 0.0
        if cleaner is not None and raw:
            started = time.perf_counter()
            with _step("cleaning up"):
                try:
                    text = cleaner.cleanup(raw, cfg.mode)[0] or raw
                except Exception as error:  # a transcript in hand beats a failed run
                    print(
                        f"  cleanup failed ({error}) — keeping the raw text",
                        file=sys.stderr,
                    )
            cleanup_s = time.perf_counter() - started
        text = config.join_spelled_acronyms(text)
        fired = config.replacements_fired(text, replacements)
        text = config.apply_replacements(text, replacements)
        elapsed = stt_s + cleanup_s
        speed = f" · {seconds / elapsed:.0f}× realtime" if seconds and elapsed else ""
        print(
            f"  ✓ {len(text.split())} words in {elapsed:.1f}s{speed}", file=sys.stderr
        )
        chunks.append(f"# {path.name}\n{text}" if len(paths) > 1 else text)

        if cfg.save_history:
            try:
                config.append_history(
                    {
                        "trigger": "file",
                        "source": str(path),
                        "audio_s": round(seconds, 2),
                        "backend": cfg.backend,
                        "model": cfg.stt_model
                        or backends.STT[cfg.backend].default_model,
                        "cleanup_engine": cfg.cleanup_engine if cleaner else None,
                        "cleanup_model": cleaner.model_id if cleaner else None,
                        "mode": cfg.mode,
                        "stt_s": round(stt_s, 3),
                        "cleanup_s": round(cleanup_s, 3),
                        "replacements": len(fired),
                        "raw": raw,
                        "clean": text,
                        "outcome": "printed",
                    }
                )
            except OSError as error:
                print(f"  could not save history: {error}", file=sys.stderr)

    out = "\n\n".join(chunks).strip()
    print(out)
    if sys.stdout.isatty() and _which("pbcopy"):
        copied = subprocess.run(["pbcopy"], input=out, text=True, check=False)
        if copied.returncode == 0:
            print(f"✓ copied to clipboard ({len(out.split())} words)", file=sys.stderr)
        else:
            print("  clipboard copy failed (pbcopy)", file=sys.stderr)
    return 0


def cmd_transcribe(argv: list[str]) -> int:
    """Transcribe files on disk with the same local models — no microphone, no cloud."""
    p = argparse.ArgumentParser(
        prog="v2t transcribe",
        description="transcribe audio files to text, fully on-device",
    )
    p.add_argument(
        "files",
        nargs="+",
        metavar="AUDIO",
        help="audio/video files (anything ffmpeg reads)",
    )
    p.add_argument("--config", help="path to a config.toml")
    p.add_argument(
        "--backend",
        choices=["parakeet", "parakeet-coreml", "whisper", "qwen3-asr"],
        help="override transcription backend",
    )
    p.add_argument("--model", help="override STT model")
    p.add_argument(
        "--clean",
        action="store_true",
        help="run the LLM cleanup pass (off by default — files transcribe verbatim)",
    )
    cleanup_mode = p.add_mutually_exclusive_group()
    cleanup_mode.add_argument(
        "--casual",
        action="store_true",
        help="cleanup, punctuation + fillers only (implies --clean)",
    )
    cleanup_mode.add_argument(
        "--strict",
        action="store_true",
        help="cleanup that also restructures (implies --clean)",
    )
    a = p.parse_args(argv)

    if a.config:
        os.environ["V2T_CONFIG"] = a.config
    clean = a.clean or a.casual or a.strict
    cfg = config.load(
        {
            "backend": a.backend,
            "stt_model": a.model,
            "cleanup_enabled": clean,
            "mode": "casual" if a.casual else ("strict" if a.strict else None),
        }
    )

    paths = [Path(f).expanduser() for f in a.files]
    if missing := [str(path) for path in paths if not path.is_file()]:
        raise SystemExit(f"v2t transcribe: no such file: {', '.join(missing)}")

    try:
        return _transcribe_files(cfg, paths, clean)
    except KeyboardInterrupt:
        print("\ninterrupted", file=sys.stderr)
        return 130


def _history_header(record: dict) -> str:
    """One line of metadata: local time, audio length, step timings, source file, and a
    microphone rate the audio was resampled from or an input it switched to."""
    from datetime import datetime

    try:
        when = (
            datetime.fromisoformat(record["ts"]).astimezone().strftime("%Y-%m-%d %H:%M")
        )
    except (KeyError, TypeError, ValueError):
        when = "unknown time"
    parts = [when]
    if audio := record.get("audio_s"):
        parts.append(f"{_clock(audio)} audio")
    if stt := record.get("stt_s"):
        parts.append(f"stt {stt:.1f}s")
    if cleanup := record.get("cleanup_s"):
        parts.append(f"clean {cleanup:.1f}s")
    if source := record.get("source"):
        parts.append(Path(source).name)
    if record.get("rate_mismatch") and (rate := record.get("measured_rate")):
        # the stream delivered at another rate than it was opened at (#241)
        parts.append(f"mic sent {rate / 1000:g} kHz, resampled")
    if switched := record.get("input_switched_to"):
        parts.append(f"switched to {switched}")
    if isinstance(row_id := record.get("id"), int) and (
        kept := config.recording_for_id(row_id, record.get("ts"))
    ):
        parts.append(kept.name)
    return " · ".join(parts)


def cmd_history(argv: list[str]) -> int:
    """Read the transcription history back without opening the database by hand."""
    import json

    p = argparse.ArgumentParser(
        prog="v2t history", description="show or search past transcriptions"
    )
    p.add_argument(
        "term", nargs="?", help="only entries whose raw or clean text contains this"
    )
    p.add_argument(
        "-n",
        "--last",
        type=int,
        default=10,
        metavar="N",
        help="how many recent entries to show (default 10; 0 = all)",
    )
    p.add_argument("--raw", action="store_true", help="also show the raw transcription")
    p.add_argument(
        "--json", action="store_true", help="print the matching rows as JSON lines"
    )
    a = p.parse_args(argv)

    records = config.read_history()
    if a.term:
        needle = a.term.lower()
        records = [
            r
            for r in records
            if needle in f"{r.get('raw', '')}\n{r.get('clean', '')}".lower()
        ]
    if a.last > 0:
        records = records[-a.last :]
    if not records:
        what = (
            f"no transcriptions match {a.term!r}" if a.term else "no transcriptions yet"
        )
        print(f"{what} ({config.history_path()})", file=sys.stderr)
        return 1
    if a.json:
        for record in records:
            print(json.dumps(record, ensure_ascii=False))
        return 0
    for index, record in enumerate(records):
        if index:
            print()
        print(_history_header(record))
        if a.raw:
            print(f"  raw:   {record.get('raw', '')}")
            print(f"  clean: {record.get('clean', '')}")
        else:
            print(f"  {record.get('clean', '')}")
    return 0


WISPR_FLOW_DB = Path.home() / "Library/Application Support/Wispr Flow/flow.sqlite"


def import_wispr_dictionary(db: Path) -> tuple[list[str], list[tuple[str, str]]]:
    """Live entries from Wispr Flow's local `Dictionary` table, read-only."""
    import sqlite3

    if not db.exists():
        raise SystemExit(f"Wispr Flow database not found: {db}")
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    try:
        rows = con.execute(
            "select phrase, replacement from Dictionary "
            "where isDeleted = 0 order by frequencyUsed desc, phrase"
        ).fetchall()
    finally:
        con.close()
    terms, replacements = [], []
    for phrase, replacement in rows:
        phrase = (phrase or "").strip()
        replacement = (replacement or "").strip()
        if not phrase:
            continue
        if replacement and replacement != phrase:
            replacements.append((phrase, replacement))
        else:
            terms.append(phrase)
    return terms, replacements


def cmd_dictionary(argv: list[str]) -> int:
    """Names and jargon the recogniser gets wrong: shown to the cleanup model,
    plus exact `heard => written` replacements applied after it."""
    p = argparse.ArgumentParser(
        prog="v2t dictionary", description="manage ~/.v2t/dictionary.txt"
    )
    sub = p.add_subparsers(dest="action")
    sub.add_parser("show", help="list terms and replacements (default)")
    add = sub.add_parser("add", help="add a term, or `heard => written`")
    add.add_argument("entry", nargs="+")
    wispr = sub.add_parser(
        "import-wispr", help="merge Wispr Flow's dictionary from its local database"
    )
    wispr.add_argument("--db", type=Path, default=WISPR_FLOW_DB)
    check = sub.add_parser(
        "apply",
        help="run the replacements over a transcript (file or stdin) and say which fired",
    )
    check.add_argument(
        "file", nargs="?", type=Path, help="text file; stdin when omitted"
    )
    a = p.parse_args(argv)

    terms, replacements = config.read_dictionary()
    if a.action == "apply":
        if a.file is not None:
            a.file = a.file.expanduser()
            if not a.file.is_file():
                print(f"no such file: {a.file}", file=sys.stderr)
                return 1
        text = a.file.read_text() if a.file else sys.stdin.read()
        text = config.join_spelled_acronyms(text)  # as after cleanup, before replacements
        fired = config.replacements_fired(text, replacements)
        text = config.apply_replacements(text, replacements)
        sys.stdout.write(text)
        print(
            f"{len(fired)} of {len(replacements)} replacements fired"
            + (": " + ", ".join(fired) if fired else ""),
            file=sys.stderr,
        )
        return 0
    if a.action == "add":
        entry = " ".join(a.entry).strip()
        # read again under the lock the menu app's iCloud sync also takes, so an
        # entry it downloads meanwhile is kept
        with config.dictionary_lock():
            terms, replacements = config.read_dictionary()
            if "=>" in entry:
                heard, _, written = entry.partition("=>")
                replacements.append((heard.strip(), written.strip()))
            else:
                terms.append(entry)
            path = config.write_dictionary(terms, replacements)
        print(f"added to {path}")
        return 0
    if a.action == "import-wispr":
        new_terms, new_replacements = import_wispr_dictionary(a.db.expanduser())
        with config.dictionary_lock():
            terms, replacements = config.read_dictionary()
            before = len(terms) + len(replacements)
            path = config.write_dictionary(
                terms + new_terms, replacements + new_replacements
            )
            terms, replacements = config.read_dictionary()
        print(
            f"imported {len(terms) + len(replacements) - before} new entries from Wispr Flow "
            f"({len(terms)} terms, {len(replacements)} replacements in {path})"
        )
        return 0
    if not terms and not replacements:
        print(
            f"empty — add with `v2t dictionary add <term>` or edit {config.dictionary_path()}",
            file=sys.stderr,
        )
        return 1
    for term in terms:
        print(term)
    for heard, written in replacements:
        print(f"{heard} => {written}")
    return 0


def cmd_config(argv: list[str]) -> int:
    p = argparse.ArgumentParser(prog="v2t config")
    p.add_argument(
        "--init", action="store_true", help="write a commented config.toml if absent"
    )
    p.add_argument("--path", action="store_true", help="print paths only")
    p.add_argument(
        "--json", action="store_true",
        help="paths, settings and the model pickers as JSON (the menu app reads this)",
    )
    p.add_argument(
        "set", nargs="*", metavar="set SECTION.KEY VALUE",
        help="change settings in config.toml, e.g. `v2t config set cleanup.mode strict`; "
        "several KEY VALUE pairs are written together",
    )
    a = p.parse_args(argv)

    if a.set:
        if len(a.set) < 3 or len(a.set) % 2 == 0 or a.set[0] != "set":
            p.error("usage: v2t config set SECTION.KEY VALUE [SECTION.KEY VALUE ...]")
        pairs = list(zip(a.set[1::2], a.set[2::2]))
        cfg = config.set_values(pairs)
        if not cfg.keeps_audio:  # now, whether or not an engine runs
            try:
                config.delete_recordings()
            except OSError as error:
                raise SystemExit(f"Saved, but the kept recordings could not be deleted: {error}") from None
        if not a.json:
            eff = config.settings(cfg)
            for setting, _ in pairs:
                if setting.startswith("cleanup.apps."):
                    app_key = setting[len("cleanup.apps.") :].strip()
                    hit = config.app_mode_override(cfg.app_modes, app_name=app_key, bundle_id=app_key)
                    shown = repr(hit[1]) if hit is not None else "default"
                    print(f"{setting} = {shown}  ({config.config_path()})")
                else:
                    print(f"{setting} = {eff[setting]!r}  ({config.config_path()})")
            return 0
    if a.json:
        from . import models

        cfg = cfg if a.set else config.load()
        print(json.dumps({
            "home": str(config.home()),
            "config": str(config.config_path()),
            "settings": config.settings(cfg),
            "models": models.pickers(cfg),
            "processing": config.processing_metadata(),
        }))
        return 0
    if a.init:
        print(f"wrote {config.write_default()}")
        return 0
    print(f"home:    {config.home()}")
    print(
        f"config:  {config.config_path()}{'' if config.config_path().exists() else '  (using defaults; v2t config --init to create)'}"
    )
    print(f"history: {config.history_path()}")
    print(
        f"audio:   {config.recordings_dir()}  "
        f"(recent recordings + {config.last_audio_path().name}, if keep_last_audio)"
    )
    if not a.path:
        from dataclasses import asdict

        print("\n[effective config]")
        for k, v in asdict(config.load()).items():
            print(f"  {k} = {v!r}")
    return 0


_SETUP_TOML = """\
# Written by `v2t setup`. Run `v2t config` to see every option, or edit freely.

[transcription]
backend = "{backend}"
model = ""

[cleanup]
enabled = {enabled}
engine = "{engine}"
model = ""
mode = "casual"
"""


def _ask(prompt: str, options: list[tuple[str, str]], default: int = 0) -> str:
    """Numbered single-choice prompt. options = [(value, label)]; returns the value."""
    print(prompt)
    for i, (_v, label) in enumerate(options):
        print(f"  {i + 1}) {label}{'  (default)' if i == default else ''}")
    raw = input(f"  choice [{default + 1}]: ").strip()
    idx = int(raw) - 1 if raw.isdigit() and 1 <= int(raw) <= len(options) else default
    return options[idx][0]


def _yesno(prompt: str, default: bool = True) -> bool:
    raw = input(f"{prompt} [{'Y/n' if default else 'y/N'}]: ").strip().lower()
    return default if not raw else raw.startswith("y")


def cmd_setup(argv: list[str]) -> int:
    argparse.ArgumentParser(
        prog="v2t setup",
        description="guided config: pick models, detect Ollama, write config.toml",
    ).parse_args(argv)
    try:
        return _setup()
    except EOFError:  # no terminal and no piped answers (an agent, CI)
        print(
            "\nv2t setup needs answers on standard input; run it in a terminal, "
            "or `v2t config --init` writes the defaults without asking.",
            file=sys.stderr,
        )
        return 1


def _setup() -> int:
    from shutil import which

    path = config.config_path()
    print(f"v2t setup → {path}\n")
    if path.exists() and not _yesno(f"{path} exists. Overwrite?", default=False):
        print("keeping existing config.")
        return 0

    backend = _ask(
        "Transcription model:",
        [
            ("parakeet-coreml", "Parakeet on the Neural Engine — fast, light, multilingual (recommended)"),
            ("parakeet", "Parakeet on MLX — the same model on the GPU"),
            ("whisper", "Whisper — best for rare languages / accents"),
            ("qwen3-asr", "Qwen3-ASR — most accurate on long and noisy dictations, slower, 2.5 GB"),
        ],
    )
    engine = "mlx"
    cleanup_enabled = _yesno(
        "\nAdd an LLM cleanup pass (punctuation, fillers)?", default=True
    )
    if cleanup_enabled:
        if which("ollama"):
            engine = _ask(
                "\nOllama detected. Cleanup engine:",
                [
                    ("mlx", "mlx-lm — in-process, no daemon (recommended)"),
                    ("ollama", "Ollama — reuse what you already run"),
                ],
            )
        else:
            print("\nNo Ollama found — using in-process mlx-lm for cleanup.")

    config.write_config(
        _SETUP_TOML.format(
            backend=backend, enabled=str(cleanup_enabled).lower(), engine=engine
        ),
        path,
    )
    print(f"\nwrote {path}")
    if cleanup_enabled and engine == "ollama":
        print("next: ollama pull qwen3:4b-instruct-2507-q4_K_M")
    package = {"whisper": "'voice2text[whisper]'", "qwen3-asr": "'voice2text[qwen]'"}.get(
        backend, "voice2text"
    )
    print(f"run:  v2t   (install with: uv tool install --python 3.13 --compile-bytecode {package})")
    return 0


def cmd_status(argv: list[str]) -> int:
    """Runtime state, models, mode, any launch error, and the last dictation's warning."""
    from . import backends

    s = config.read_status()
    warning = ""
    if s:
        state, stt, cleanup, mode, error, warning = (
            s["state"],
            s["stt"],
            s["cleanup"],
            s["mode"],
            s.get("error", ""),
            s.get("warning", ""),
        )
    else:
        cfg = config.load()
        error = config.read_last_error()
        state = "launch-error" if error else "off"
        stt = backends.short_model(
            cfg.stt_model or backends.STT[cfg.backend].default_model
        )
        cleanup = (
            backends.short_model(
                backends.cleanup_model_id(cfg.cleanup_engine, cfg.cleanup_model)
            )
            if cfg.cleanup_enabled
            else "off"
        )
        mode = cfg.mode
    fields = [
        " ".join(str(value).replace("|", "/").split())
        for value in (
            state,
            stt,
            cleanup,
            mode,
            error,
            warning,
        )
    ]
    print("\t".join(fields))
    return 0


def cmd_stop(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="v2t stop")
    parser.add_argument(
        "--force", action="store_true", help="stop immediately instead of waiting"
    )
    args = parser.parse_args(argv)
    pid = config.running_pid()
    if pid is None:
        config.clear_status()
        print("not running")
        return 1
    os.kill(pid, signal.SIGKILL if args.force else signal.SIGTERM)
    action = "force-stopped" if args.force else "stopping"
    print(f"{action} v2t (pid {pid})")
    return 0


def cmd_menubar(argv: list[str]) -> int:
    from . import menubar

    parser = argparse.ArgumentParser(
        prog="v2t menubar",
        description="install or open the optional menu-bar app; "
        "build compiles a portable bundle for the release script",
    )
    parser.add_argument(
        "action", nargs="?", choices=["install", "open", "build"], default="install"
    )
    parser.add_argument(
        "path",
        nargs="?",
        help="build only: the directory (or .app path) to write Voice2Text.app to",
    )
    parser.add_argument(
        "--identity",
        help="build only: codesign identity (default: the best one in the keychain)",
    )
    parser.add_argument(
        "--provisioning-profile",
        type=Path,
        help="build only: a provisioning profile granting iCloud, so the dictionary syncs "
        "with the iPhone (the release script passes the Developer ID one)",
    )
    parser.add_argument(
        "--engine",
        type=lambda path: Path(path).expanduser(),
        help="a folder with the built Swift engine, which the app's menu can then switch to",
    )
    args = parser.parse_args(argv)
    if args.action == "install":
        path = menubar.install(args.engine)
        print(f"installed {path}")
        menubar.open_app(path)
    elif args.action == "build":
        if not args.path:
            parser.error("build needs a destination: v2t menubar build DIR")
        destination = Path(args.path).expanduser()
        if destination.suffix != ".app":
            destination = destination / menubar.APP_NAME
        destination.parent.mkdir(parents=True, exist_ok=True)
        path = menubar.build(
            destination,
            bake_paths=False,
            identity=args.identity,
            profile=args.provisioning_profile.expanduser() if args.provisioning_profile else None,
            engine=args.engine,
        )
        print(f"built {path}")
    else:
        menubar.open_app()
    return 0


def cmd_service(argv: list[str]) -> int:
    from . import service

    parser = argparse.ArgumentParser(prog="v2t service")
    parser.add_argument(
        "action", choices=["install", "start", "stop", "status", "uninstall"]
    )
    args = parser.parse_args(argv)
    if args.action == "status":
        print(service.status())
        return 0
    try:
        if args.action == "install":
            path = service.install()
            print(f"installed for login {path}")
            print(f"menu app: {service.menubar.app_path()}")
            return 0
        getattr(service, args.action)()
    except RuntimeError as error:
        raise SystemExit(f"service {args.action} failed: {error}") from error
    print(f"service {args.action} complete")
    return 0


def _format_agents_status(result: dict) -> str:
    lines = [
        f"Shipped skills: {', '.join(result['skills'])}",
        f"Instruction line: {result['line']}",
    ]
    for harness in result["harnesses"]:
        availability = "present" if harness["present"] else "not present"
        lines.extend(
            [
                f"{harness['name']} ({harness['id']}): {availability}",
                f"  skills dir: {harness['skills_dir']}",
                f"  instructions: {harness['instructions']}",
                f"  note line: {'present' if harness['line_present'] else 'missing'}",
            ]
        )
        for skill in harness["skills"]:
            lines.append(f"  {skill['name']}: {skill['state']}")
    return "\n".join(lines)


def cmd_agents(argv: list[str]) -> int:
    from . import agents

    parser = argparse.ArgumentParser(
        prog="v2t agents",
        description="inspect or install the v2t agent skills and instruction note",
    )
    parser.add_argument("--json", action="store_true", help="as JSON (the menu app reads this)")
    subparsers = parser.add_subparsers(dest="action")
    for action in ("install", "remove"):
        sub = subparsers.add_parser(action)
        sub.add_argument("target", choices=["skills", "line"])
        sub.add_argument("harness")
        # SUPPRESS: unset here leaves the top-level --json (`v2t agents --json install …`) as given
        sub.add_argument("--json", action="store_true", default=argparse.SUPPRESS, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)

    if args.action is None:
        result = agents.status()
        if args.json:
            print(json.dumps(result))
        else:
            print(_format_agents_status(result))
        return 0

    harness = agents._lookup_harness(args.harness)
    if args.action == "install":
        if args.target == "skills":
            agents.install_skills(args.harness)
            where = harness.skills_dir
        else:
            agents.add_line(args.harness)
            where = harness.instructions
    else:
        if args.target == "skills":
            agents.remove_skills(args.harness)
            where = harness.skills_dir
        else:
            agents.remove_line(args.harness)
            where = harness.instructions

    result = agents.status()
    if args.json:
        print(json.dumps(result))
    else:
        verb = {"install": "installed", "remove": "removed"}[args.action]
        print(f"{verb} {args.target} for {harness.name} at {where}")
    return 0


def cmd_update(argv: list[str]) -> int:
    from . import update

    parser = argparse.ArgumentParser(
        prog="v2t update",
        description="say whether a newer v2t is out (asks PyPI at most once a day) "
        "and the commands that upgrade this install",
    )
    parser.add_argument("--json", action="store_true", help="as JSON (the menu app reads this)")
    parser.add_argument("--app", help="the menu app bundle asking, to find how it was installed")
    parser.add_argument("--app-version", help="that bundle's version")
    parser.add_argument("--stage-app", metavar="VERSION", help="download and verify Voice2Text-<VERSION>.zip for a direct install")
    parser.add_argument("--swap-app", metavar="VERSION", help="replace --bundle with the staged Voice2Text-<VERSION>.app and reopen it")
    parser.add_argument("--bundle", help="target Voice2Text.app path for --swap-app")
    args = parser.parse_args(argv)
    if args.stage_app:
        staged = update.stage_app(args.stage_app)
        print(staged)
        return 0
    if args.swap_app:
        if not args.bundle:
            raise SystemExit("--swap-app requires --bundle <path/to/Voice2Text.app>")
        replaced = update.swap_app(args.swap_app, Path(args.bundle))
        print(replaced)
        return 0
    app, app_version = (Path(args.app) if args.app else None), args.app_version
    if app is None:  # from a terminal: the installed menu app, if any
        app, app_version = update.installed_app()
    result = update.check(app, app_version)
    if args.json:
        print(json.dumps(result))
        return 0
    if not result["latest"]:
        print(f"v2t {result['engine_version']}; could not reach PyPI: {result['error']}")
        return 1
    have = f"engine {result['engine_version']}" + (
        f", menu app {result['app_version']}" if result["app_version"] else ""
    )
    import shlex

    engine_behind = update.newer(result["latest"], result["engine_version"])
    app_behind = update.newer(result["latest"], result["app_version"])
    # this engine's own interpreter, so the rebuild uses this install, not another v2t on PATH
    rebuild = shlex.join([sys.executable, "-m", "v2t", "menubar", "install"])
    if not (engine_behind or app_behind):
        print(f"v2t is up to date ({have})")
        return 0
    if not result["update"]:
        if engine_behind:
            how = {"uv-source": "update your checkout", "other": "upgrade it the way you installed it"}
            hint = how.get(result["engine_route"], "uv or brew was not found to upgrade it")
        elif result["app_route"] == "local":  # a current engine, a menu app built from an older one
            hint = f"quit Voice2Text and run: {rebuild}"
        else:
            hint = "brew was not found to upgrade the menu app"
        print(f"v2t {result['latest']} is out (you have {have}); {hint}")
        return 0
    print(f"v2t {result['latest']} is out (you have {have}). Run:")
    for command in result["commands"]:
        print("  " + shlex.join(command))
    if result["restart"] == "app":
        if result["app_route"] == "local":
            after = rebuild
        elif result["app_route"] == "direct" and app is not None:
            after = shlex.join([sys.executable, "-m", "v2t", "update", "--swap-app", result["latest"], "--bundle", str(app)])
        else:
            after = "open -a Voice2Text"
        print("then quit Voice2Text and run: " + after)
    return 0


def cmd_serve(argv: list[str]) -> int:
    from .serve import cmd_serve as serve

    return serve(argv)


def _which(name: str) -> bool:
    from shutil import which

    return which(name) is not None


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    table = {
        "transcribe": cmd_transcribe,
        "serve": cmd_serve,
        "setup": cmd_setup,
        "history": cmd_history,
        "dictionary": cmd_dictionary,
        "config": cmd_config,
        "status": cmd_status,
        "stop": cmd_stop,
        "service": cmd_service,
        "menubar": cmd_menubar,
        "agents": cmd_agents,
        "update": cmd_update,
    }
    if argv and argv[0] in table:
        return table[argv[0]](argv[1:])
    return cmd_run(argv[1:] if argv and argv[0] == "run" else argv)


if __name__ == "__main__":
    sys.exit(main())
