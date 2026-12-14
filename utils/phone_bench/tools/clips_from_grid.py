#!/usr/bin/env python3
"""Rebuild Res/clips (the speech set's 450 WAVs and manifest.tsv) from the ASR grid's sample sets.

    tools/clips_from_grid.py [--out Res/clips] [--sets ~/.v2t/eval/grid/sets]

Each clip in res-manifest.json is `clips/<set>__<id>.wav`; its source is the `path` of that id in
`<sets>/<set>.jsonl` (ls-clean, ls-other, fleurs-es, listed in that order). macOS's afconvert
writes it as 16-bit 16 kHz WAV, which reproduces the 2026-10-27 files byte for byte; every file is then checked against
res-manifest.json, so a mismatch is reported rather than staged silently. Needs macOS (afconvert).
"""
import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
MANIFEST = HERE / "res-manifest.json"


def sha256(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", type=Path, default=HERE / "Res/clips")
    ap.add_argument("--sets", type=Path, default=Path.home() / ".v2t/eval/grid/sets")
    a = ap.parse_args(argv)
    want = json.loads(MANIFEST.read_text())
    names = {k.removeprefix("clips/") for k in want if k.startswith("clips/") and k.endswith(".wav")}
    total = len(names) + 1  # and manifest.tsv
    a.out.mkdir(parents=True, exist_ok=True)
    tsv, bad = [], []
    # manifest.tsv lists the sets in this order, each in its grid file's order
    for set_name in ("ls-clean", "ls-other", "fleurs-es"):
        for row in map(json.loads, (a.sets / f"{set_name}.jsonl").read_text().splitlines()):
            name = f"{set_name}__{row['id']}.wav"
            if name not in names:
                continue
            names.discard(name)
            dst = a.out / name
            subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", row["path"], str(dst)], check=True)
            if sha256(dst) != want[f"clips/{name}"]:
                bad.append(name)
            tsv.append(f"{set_name}/{row['id']}\t{name}\t{row['duration_s']}")
    bad += sorted(f"{n} (not in the grid sets)" for n in names)
    (a.out / "manifest.tsv").write_text("\n".join(tsv) + "\n")
    if sha256(a.out / "manifest.tsv") != want["clips/manifest.tsv"]:
        bad.append("manifest.tsv")
    for name in bad:
        print(f"differs from res-manifest.json: {name}")
    print(f"{total - len(bad)}/{total} clip files match res-manifest.json")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
