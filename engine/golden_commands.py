"""What Python's v2t command prints and writes for made-up files, for the Swift one's tests to match (V2TCommandsTests).

    uv run --no-project --python 3.12 --with 'numpy<2.4' python engine/golden_commands.py

writes Tests/V2TCommandsTests/golden.json; tests/test_swift_engine.py fails when it no longer says what Python does.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import sqlite3
import sys
import tempfile
import time
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
GOLDEN = HERE / "Tests/V2TCommandsTests/golden.json"
sys.path.insert(0, str(HERE.parent))

from v2t import agents, cli  # noqa: E402

ROWS = [
    {"ts": "2026-02-01T09:05:00+00:00", "raw": "send the uh report", "clean": "Send the report.", "audio_s": 75.4, "stt_s": 0.25, "cleanup_s": 1.36},
    {"ts": "2026-07-01T23:59:59+00:00", "raw": "Zürich", "clean": "ZÜRICH.", "source": "/tmp/a memo.opus", "audio_s": 3600, "stt_s": 0},
    {
        "ts": "2026-07-02T10:00:00+00:00", "raw": "two\nlines", "clean": "Two\nlines", "rate_mismatch": True, "measured_rate": 44100.0,
        "input_switched_to": "Studio Display",
    },
    {"ts": "whenever", "raw": "", "outcome": "empty", "streamed": False},
    {"ts": "2026-07-03T10:00:00+00:00", "clean": "The last."},
]
HISTORY = {".v2t/history/transcriptions.jsonl": "".join(json.dumps(row) + "\n" for row in ROWS)}
WISPR = [
    ("Mutagen", None, 0, 5), (" Orsolya ", "", 0, 9), ("teh", "the", 0, 7), ("same", "same", 0, 1), ("gone", None, 1, 8), ("  ", "x", 0, 3),
    ("Kestrel", None, 0, 5),
]
WORDS = {".v2t/dictionary.txt": "# mine\nOrsolya\nnew york => NYC\nteh => the\n"}
CLAUDE = ".claude/CLAUDE.md"
LINE = agents.LINE

# (files under the user's folder, [(arguments, standard input)])
CASES = [
    (HISTORY, [
        (["history"], ""), (["history", "--last", "1"], ""), (["history", "-n", "2", "--raw"], ""), (["history", "zürich"], ""),
        (["history", "REPORT", "--last", "0", "--json"], ""), (["history", "--json"], ""), (["history", "nothing like it"], ""),
    ]),
    # its audio is there for the second row and for the third of an older history
    ({
        **HISTORY, ".v2t/run/recordings/2026-07-01T23-59-59Z-2.wav": "", ".v2t/run/recordings/2025-07-02T10-00-00Z-3.wav": "",
        ".v2t/run/recordings/2026-07-03T10-00-00Z.wav": "",
    }, [(["history"], "")]),
    ({}, [(["history"], ""), (["history", "word"], ""), (["dictionary"], ""), (["dictionary", "show"], ""), (["status"], ""), (["stop"], "")]),
    (WORDS, [
        (["dictionary"], ""), (["dictionary", "add", "Kestrel", "Bay"], ""), (["dictionary", "add", " my sequel =>  MySQL "], ""),
        (["dictionary", "add", "orsolya"], ""), (["dictionary", "show"], ""),
        (["dictionary", "apply"], "Teh New York C L I\n"), (["dictionary", "apply"], "nothing"),
        (["dictionary", "import-wispr", "--db", "{home}/flow.sqlite"], ""), (["dictionary"], ""),
        (["dictionary", "import-wispr", "--db", "{home}/none.sqlite"], ""), (["dictionary", "apply", "{home}/none.txt"], ""),
    ]),
    ({**WORDS, "said.txt": "in new york\n"}, [(["dictionary", "apply", "{home}/said.txt"], "")]),
    ({}, [
        (["config", "--path"], ""), (["config", "--json"], ""), (["config", "--init"], ""), (["config", "--path"], ""),
        (["config", "--json", "--", "set", "cleanup.mode", "strict", "cleanup.apps.Slack", "none"], ""), (["config", "--init"], ""),
        (["config", "--json"], ""), (["status"], ""), (["config", "--json", "--", "set", "cleanup.enabled", "false"], ""), (["status"], ""),
    ]),
    ({".v2t/config.toml": '[cleanup]\nmode = "loose"\n'}, [(["config", "--path"], ""), (["config", "--init"], "")]),  # one that does not load
    ({".v2t/run/last-error": "no|microphone\n", ".v2t/run/status.json": '{"pid": 4194304, "state": "idle"}'}, [(["status"], ""), (["stop"], "")]),
    ({CLAUDE: "Be brief."}, [
        (["agents"], ""), (["agents", "--json"], ""), (["agents", "install", "skills", "claude"], ""), (["agents", "install", "line", "claude"], ""),
        (["agents", "install", "line", "claude"], ""), (["agents", "--json"], ""), (["agents", "install", "skills", "codex", "--json"], ""),
        (["agents", "--json", "install", "line", "codex"], ""), (["agents", "remove", "skills", "claude"], ""),
        (["agents", "remove", "line", "claude"], ""), (["agents", "remove", "line", "codex"], ""), (["agents", "remove", "line", "pi"], ""),
        (["agents", "remove", "skills", "pi", "--json"], ""),
    ]),
    ({".claude/skills/v2t-dictionary/SKILL.md": "an old one", ".claude/skills/v2t-transcribe": "a file"}, [
        (["agents", "--json"], ""), (["agents", "install", "skills", "claude"], ""), (["agents", "--json"], ""),
    ]),
    *[({CLAUDE: text}, [(["agents", "install", "line", "claude"], ""), (["agents", "remove", "line", "claude"], "")]) for text in (
        "", "\n", "Be brief.\n", "Be brief.\n\n", "Be brief.\r\n\r\n", "\n\nBe brief.\n<!-- voice2text privacy -->",
    )],
    # one the user has moved, or pasted twice
    ({CLAUDE: f"One.\n\n{LINE}\nTwo.\n\n- {LINE.replace(agents.MARKER, agents.MARKER_WITH_BLANK)}\nThree."}, [
        (["agents", "install", "line", "claude"], ""), (["agents", "remove", "line", "claude"], ""),
    ]),
]
KEPT = [".v2t/dictionary.txt", ".v2t/config.toml", CLAUDE, ".codex/AGENTS.md"]


def command(home: Path, args: list[str], given: str) -> dict:
    out, err = io.StringIO(newline=""), io.StringIO(newline="")
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), mock.patch("sys.stdin", io.StringIO(given, newline="")):
        try:
            status = cli.main([arg.replace("{home}", str(home)) for arg in args])
        except SystemExit as end:
            print(end, file=sys.stderr)
            status = 1
    said = {"out": out.getvalue().replace(str(home), "{home}"), "err": err.getvalue().replace(str(home), "{home}")}
    if "--json" in args and status == 0:
        said["out"] = [json.loads(line) for line in said["out"].splitlines()]
        for line in said["out"]:
            line.pop("models", None)  # what the Swift engine offers is its own
    files = {name: (home / name).read_bytes().decode() for name in KEPT if (home / name).exists()}
    return {"args": args, "in": given, **said, "status": status, "files": files}


def case(files: dict[str, str], commands: list[tuple[list[str], str]]) -> dict:
    with tempfile.TemporaryDirectory() as folder, mock.patch.dict(os.environ, {"HOME": folder, "TZ": "Asia/Kolkata"}):
        for name in ("V2T_HOME", "V2T_CONFIG", "XDG_CONFIG_HOME"):
            os.environ.pop(name, None)
        time.tzset()
        home = Path(folder)
        for name, text in files.items():
            (home / name).parent.mkdir(parents=True, exist_ok=True)
            (home / name).write_bytes(text.encode())
        with contextlib.closing(sqlite3.connect(home / "flow.sqlite")) as flow, flow:
            flow.execute("CREATE TABLE Dictionary (phrase TEXT, replacement TEXT, isDeleted INTEGER, frequencyUsed INTEGER)")
            flow.executemany("INSERT INTO Dictionary VALUES (?, ?, ?, ?)", WISPR)
        said = [command(home, *one) for one in commands]
    time.tzset()
    return {"files": files, "commands": said}


def golden() -> dict:
    return {"wispr": WISPR, "cases": [case(*one) for one in CASES]}


if __name__ == "__main__":
    GOLDEN.write_text(json.dumps(golden(), indent=1, ensure_ascii=False) + "\n")
