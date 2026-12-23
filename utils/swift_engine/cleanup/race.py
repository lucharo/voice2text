"""The Swift cleanup against Python's on the same texts: same words or not, and the time each took.

    PYTHON utils/swift_engine/cleanup/race.py --swift v2t-engine-cleanup --cleanup QWEN_FOLDER --mode casual \\
        [--vocabulary TERMS.txt] --out ROWS.jsonl TEXTS.jsonl

PYTHON is an installed v2t's own interpreter, which then runs the Python side. TEXTS holds {"id", "text"} lines. Each
text goes through both engines in turn and through the first one again, the order of the two swapped every text; the
second reading of the same engine is how far apart two readings are on this Mac. ROWS holds the texts: keep it private.
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
import subprocess
import time
from pathlib import Path


class Swift:
    def __init__(self, args: argparse.Namespace):
        from v2t.coreml import model_folder

        command = [args.swift, "--serve", "--models", str(model_folder()), "--cleanup", args.cleanup, "--mode", args.mode]
        command += ["--vocabulary", args.vocabulary] if args.vocabulary else []
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def clean(self, text: str) -> dict:
        self.process.stdin.write(json.dumps({"text": text}) + "\n")
        self.process.stdin.flush()
        for line in self.process.stdout:
            if line.startswith("@@ "):
                answer = json.loads(line[3:])
                if "error" in answer:
                    raise SystemExit(answer["error"])
                return {"clean": answer["clean"], "clean_s": answer["clean_s"], "stats": answer["stats"]}
        raise SystemExit(f"the Swift tool stopped: exit {self.process.wait()}")


class Python:
    def __init__(self, args: argparse.Namespace):
        from v2t.backends import MLXCleanup

        self.cleaner, self.mode = MLXCleanup(args.cleanup), args.mode
        terms = Path(args.vocabulary).read_text().splitlines() if args.vocabulary else []
        self.cleaner.vocabulary = tuple(t for t in terms if t)

    def clean(self, text: str) -> dict:
        began = time.perf_counter()
        clean = self.cleaner.cleanup(text, self.mode)[0]
        return {"clean": clean, "clean_s": time.perf_counter() - began, "stats": self.cleaner.last_stats}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--swift", required=True)
    parser.add_argument("--cleanup", required=True)
    parser.add_argument("--mode", choices=["casual", "strict"], default="casual")
    parser.add_argument("--vocabulary")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--limit", type=int)
    parser.add_argument("texts", type=Path)
    args = parser.parse_args()
    texts = [json.loads(line) for line in args.texts.read_text().splitlines()][: args.limit]
    if len(texts) < 2:
        parser.error("two texts at least: each engine reads one of them twice")

    engines = {"python": Python(args), "swift": Swift(args)}
    for engine in engines.values():
        engine.clean(texts[0]["text"])  # the shared prompt's cache, built once per start
    rows = []
    with open(args.out, "w", opener=lambda path, flags: os.open(path, flags, 0o600)) as out:
        os.fchmod(out.fileno(), 0o600)  # an existing file keeps its own mode
        for n, text in enumerate(texts):
            order = ["python", "swift"] if n % 2 == 0 else ["swift", "python"]
            row = {name: engines[name].clean(text["text"]) for name in order}
            again = engines[order[0]].clean(text["text"])
            row |= {"id": text["id"], "words": len(text["text"].split()), "first": order[0], "again": again}
            rows.append(row)
            out.write(json.dumps(row) + "\n")

    def median_ratio(pairs) -> float:
        return round(statistics.median(a["clean_s"] / b["clean_s"] for a, b in pairs), 3)

    print(json.dumps({
        "texts": len(rows), "words": sum(r["words"] for r in rows), "mode": args.mode,
        "same_clean": sum(r["python"]["clean"] == r["swift"]["clean"] for r in rows),
        "same_stats": sum(r["python"]["stats"] == r["swift"]["stats"] for r in rows),
        "same_twice": sum(r["again"]["clean"] == r[r["first"]]["clean"] for r in rows),
        "changed_by_python": sum(r["python"]["clean"] != t["text"] for r, t in zip(rows, texts)),
        "clean_s": {name: round(statistics.median(r[name]["clean_s"] for r in rows), 3) for name in engines},
        "swift_to_python": median_ratio((r["swift"], r["python"]) for r in rows),
        "again_to_first": {
            name: median_ratio((r["again"], r[name]) for r in rows if r["first"] == name) for name in engines
        },
        "load": [round(x) for x in os.getloadavg()],
    }))


if __name__ == "__main__":
    main()
