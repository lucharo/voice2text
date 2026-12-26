"""Qwen3.5 0.8B and 2B (4-bit MLX, v2t's shipped prompt and guards, default mode) timed
interleaved in one process on the Parakeet v3 transcripts #129 used (ls-clean, ls-other,
ami-sdm, earnings22, 150 each), order rotated per transcript, for plot_frontier.py's
cleanup chart. Run it with V2T_HOME pointed at an empty folder, so the defaults apply:

    V2T_HOME=$(mktemp -d) .venv/bin/python utils/asr_grid/cleanup_race.py
"""

import json
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
os.environ.setdefault("HF_HUB_OFFLINE", "1")
import cleanup_bench as cb  # noqa: E402
import grid  # noqa: E402

sys.path.insert(0, str(grid.REPO))
import bench  # noqa: E402
from v2t import backends, config  # noqa: E402

OUT = grid.EVAL / "pareto-2026-12-14/cleanup-race.jsonl"
mode = config.load().mode
arms = {m: backends.make_cleanup("mlx", f"mlx-community/{m}-4bit") for m in ("Qwen3.5-0.8B", "Qwen3.5-2B")}
for c in arms.values():
    bench._init_cleanup_model(c, None)
    c.cleanup("so um I think we should meet on Tuesday", mode)
OUT.parent.mkdir(parents=True, exist_ok=True)
out = OUT.open("w")
start = {"load1": os.getloadavg()[0]}
k = 0
names = list(arms)
for set_name in cb.SETS:
    clips = {c["id"]: c for c in grid.read_jsonl(grid.SETS / f"{set_name}.jsonl")}
    for r in grid.read_jsonl(grid.RESULTS / set_name / "parakeet-v3.jsonl"):
        if r["id"] not in clips:
            continue
        raw = grid.final_text("parakeet-v3", r)
        if not raw.strip():
            continue
        order = names[k % 2 :] + names[: k % 2]
        k += 1
        for m in order:
            t = time.perf_counter()
            clean = arms[m].cleanup(raw, mode)[0] or raw
            s = time.perf_counter() - t
            out.write(json.dumps({"set": set_name, "id": r["id"], "model": m, "raw": raw, "clean": clean,
                                  "ref": clips[r["id"]]["text"], "seconds": round(s, 4),
                                  "load1": round(os.getloadavg()[0], 1)}) + "\n")
        out.flush()
print("start", start, "end load1", os.getloadavg()[0], "mode", mode, "rows", k)
