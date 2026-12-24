"""From process start to the first text, and the memory it took: the Swift engine against Python's.

    PYTHON utils/swift_engine/cold.py --swift .build/release/v2t-engine --rounds 8 CLIP.wav

PYTHON is an installed v2t's own interpreter, which then runs the Python side, twice over: `python` as it ships, and
`python_given_files`, handed the two model paths as the Swift tool is and pinning no memory, so what is left between it
and Swift is the language and its libraries. The shipped one looks the models up first. Each round starts every engine
once, the order rotated, so a loaded Mac slows all; ratios are the finding, not seconds. Python's side is the speech
engine alone: the real one also imports the app around it. `--cleanup FOLDER` cleans the text too, with `--swift` the
tool that can.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import statistics
import subprocess
import sys
import time

PYTHON_ENGINE = """\
import json, sys, wave
from pathlib import Path
import numpy as np
clip, cleanup, models, short = [*sys.argv[1:], "", ""][:4]
if models:
    from v2t import coreml_windows, priority
    coreml_windows.ensure_short_encoder = lambda folder: Path(short) if short else None
    priority.PinnedFiles.pin = lambda paths: priority.PinnedFiles()
from v2t.backends import ParakeetCoreMLSTT
with wave.open(clip) as file:
    assert (file.getframerate(), file.getnchannels(), file.getsampwidth()) == (16000, 1, 2)
    audio = np.frombuffer(file.readframes(file.getnframes()), np.int16).astype(np.float32) / 32768
engine = ParakeetCoreMLSTT(models)
text = engine.decode(audio)
if cleanup:
    from v2t.backends import MLXCleanup
    text = MLXCleanup(cleanup).cleanup(text, "casual")[0]
print(json.dumps({"text": text, "short_windows": len(engine.coreml._short_encs)}), flush=True)
"""


def start(command: list[str]) -> dict:
    """Run `command` to its end: its first line, the seconds to it, and the process's peak memory in GB."""
    began = time.perf_counter()
    process = subprocess.Popen(
        ["/usr/bin/time", "-l", *command], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )
    line = process.stdout.readline()
    seconds = time.perf_counter() - began
    errors = process.communicate()[1]
    if process.returncode:
        raise SystemExit(errors)
    peak = int(re.search(r"(\d+)\s+peak memory footprint", errors)[1])
    return {**json.loads(line), "first_text_s": seconds, "peak_gb": peak / 1e9}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--swift", required=True)
    parser.add_argument("--rounds", type=int, default=8)
    parser.add_argument("--cleanup", default="")
    parser.add_argument("clip")
    args = parser.parse_args()

    from v2t.coreml import model_folder
    from v2t.coreml_windows import SHORT_WINDOWS, ensure_short_encoder

    folder = model_folder()
    short = ensure_short_encoder(folder)
    python = [sys.executable, "-c", PYTHON_ENGINE, args.clip, args.cleanup]
    engines = {
        "python": python,
        "python_given_files": [*python, str(folder), str(short or "")],
        "swift": [
            args.swift, "--models", str(folder), *(["--short", str(short.parents[2])] if short else []),
            *(["--cleanup", args.cleanup] if args.cleanup else []), args.clip,
        ],
    }

    def launch(name: str) -> dict:
        row = start(engines[name])
        if row["short_windows"] != (len(SHORT_WINDOWS) if short else 0):
            raise SystemExit(f"{name} did not load the same shorter encoder windows as the others")
        return row

    for name in engines:
        launch(name)  # Core ML keeps what it prepares for a new process path; no start-up anyone sees twice
    runs: dict[str, list[dict]] = {name: [] for name in engines}
    names = list(engines)
    for n in range(args.rounds):
        for name in names[n % len(names):] + names[: n % len(names)]:
            runs[name].append(launch(name))

    def median(rows: list[dict], field: str) -> float:
        return round(statistics.median(r[field] for r in rows), 3)

    def ratio(name: str) -> dict:
        ratios = [s["first_text_s"] / p["first_text_s"] for p, s in zip(runs[name], runs["swift"])]
        return {"median": round(statistics.median(ratios), 3), "low": round(min(ratios), 3), "high": round(max(ratios), 3)}

    print(json.dumps({
        **{name: {f: median(rows, f) for f in ("first_text_s", "peak_gb")} for name, rows in runs.items()},
        "swift_to_python": ratio("python"), "swift_to_python_given_files": ratio("python_given_files"),
        "same_text": len({r.get("clean", r["text"]) for rows in runs.values() for r in rows}) == 1,
        "rounds": args.rounds, "load": [round(x) for x in os.getloadavg()],
    }))


if __name__ == "__main__":
    main()
