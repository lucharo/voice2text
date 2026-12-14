"""Prints the keyboard debug log's in-keyboard dictation lines (`local-dictation*`, #243) from one phone run.

    python3 ios/tools/kb_local_dictation.py <folder with keyboard*.jsonl> <run start, UTC ISO 8601>

The log copied off the phone keeps earlier runs too, and its `t` is milliseconds on the phone's boot clock, so lines
are kept by the wall time of the keyboard's last `appear` before them: only those after the run began.
"""

import json
import sys
from pathlib import Path


def lines_since(folder: Path, started: str) -> list[dict]:
    # keyboard.1.jsonl holds the older events, keyboard.jsonl the newer: read in that order
    files = sorted(folder.glob("keyboard*.jsonl"), key=lambda p: (p.name == "keyboard.jsonl", p.name))
    out, wall = [], ""
    for f in files:
        for line in f.read_text(errors="ignore").splitlines():
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if r.get("e") == "appear":
                wall = r.get("wall", wall)
            # ISO 8601 UTC strings of one shape compare in time order
            elif str(r.get("e", "")).startswith("local-dictation") and wall >= started:
                out.append(r)
    return out


if __name__ == "__main__":
    for r in lines_since(Path(sys.argv[1]), sys.argv[2]):
        print(json.dumps(r))
