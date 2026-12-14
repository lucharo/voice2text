# /// script
# requires-python = ">=3.11"
# dependencies = ["matplotlib", "numpy", "adjustText", "kaldialign>=0.12", "num2words", "regex"]
# ///
"""Where each speech and cleanup model stands, before and after the 13-14 Dec 2026 Core ML
changes (#321, #332, #336, #341), on one Mac. Three charts:

    uv run --script utils/asr_grid/plot_frontier.py      # -> docs/public/images/*-2026-12.png

1. Speech: word errors against the wait after you let go (median), on the 300 English
   short clips (ls-clean + ls-other; three systems are English only, so the Spanish set
   would split the chart). Parakeet v3 on Core ML is the `race` of 14 Dec (tag RACE_TAG):
   v2t at BEFORE against today's main, clip by clip in one process. Bark 3.0 Pro's after
   point is an estimate: its October cell times #341's ratio of median waits measured on
   an M1 Pro (BARK_RATIO), with the same word errors (#341 found them unchanged). Every
   other point is that system's October 2026 cell on this Mac, which this week did not touch.
2. Speech: the same word errors against the disk the model takes.
3. Cleanup: Voice Arena's share of drafts a reader would leave untouched (#254, #262) against
   time per dictation (#129, M1 Pro), with Qwen3.5 0.8B and 2B re-timed on this Mac,
   interleaved (cleanup_race.py), and words kept beside it as the safety check.

WER is pooled over the 300 clips with the grid's scorer (Open ASR Leaderboard
normalisation, `grid.edits`) and a 95% interval from resampling clips (`grid.interval`).
"""

from __future__ import annotations

import json
import statistics
import sys
from pathlib import Path

import matplotlib.pyplot as plt
from adjustText import adjust_text

sys.path.insert(0, str(Path(__file__).parent))
import grid  # noqa: E402

SETS = ("ls-clean", "ls-other")
BEFORE = "668fb2f9661cc84091b9b046d56df5a33b460bd0"  # origin/main, 13 Dec 2026 morning
RACE_TAG = "pareto-1214"
OUT = grid.REPO / "docs/public/images"
CLEANUP_RACE = grid.EVAL / "pareto-2026-12-14/cleanup-race.jsonl"
# #341 (issuecomment-7681864551): Bark 3.0 Pro median wait 186.53 -> 92.80 ms on an M1 Pro
BARK_RATIO = 92.80 / 186.53

# system -> (label, GB on disk, offered by v2t). Disk: the published weights (plot_pareto.py,
# read 2026-10-14), or what v2t keeps after its compile for the Core ML models.
SYSTEMS = {
    "parakeet-v3-coreml": ("Parakeet v3, Core ML (default)", 0.633, True),
    "parakeet-v3-8bit": ("Parakeet v3, MLX", 2.508, True),
    "parakeet-unified-en": ("Parakeet Unified", 2.474, True),
    "qwen3-asr-1.7b-8bit": ("Qwen3-ASR 1.7B", 2.463, True),
    "whisper-turbo": ("Whisper large-v3 turbo", 1.614, True),
    "bark-3.0-pro-coreml": ("Bark 3.0 Pro", 1.23, True),
    "parakeet-ultra": ("Parakeet Ultra", 1.254, False),
    "parakeet-v3-fluidaudio": ("Parakeet v3, iPhone's decoder", 0.633, False),
    "nemotron-3.5-stream": ("Nemotron 3.5 streaming", 1.276, False),
    "nemotron-unified": ("Nemotron Unified", 1.223, False),
    "nemotron-unified-int8": ("Nemotron Unified 8-bit", 0.627, False),
    "nemotron-unified-stream-1.12": ("Nemotron Unified streaming", 1.212, False),
    "voxtral-rt-4bit": ("Voxtral Mini 4B realtime", 3.134, False),
    "qwen3-asr-1.7b": ("Qwen3-ASR 1.7B full size", 4.076, False),
    "cohere-transcribe": ("Cohere Transcribe 2B", 4.132, False),
    "parakeet-redux": ("Parakeet Redux", 0.178, False),
    "phonon-2": ("Phonon-2", 0.164, False),
}
# Bark 3.0 Pro after #341: the 1,197 MB encoder becomes 600 MB
BARK_AFTER_GB = 1.23 - (1.197 - 0.600)

# #129, issuecomment-7680067130 (M1 Pro, 16 GB, busy): words kept, Earnings22 formatted WER,
# median seconds per clip
CLEANUP = {
    "Qwen3.5-0.8B": ("Qwen3.5 0.8B (default)", 99.39, 28.24, 0.170),
    "Qwen3.5-2B": ("Qwen3.5 2B", 99.45, 27.08, 0.326),
    "Qwen3.5-4B": ("Qwen3.5 4B", 98.99, 26.90, 0.719),
    "apple": ("Apple's on-device model", 99.21, 25.65, 1.193),
}
RAW_FORMATTED_WER = 25.44
# Voice Arena (151 public dictation clips, AMEND judge): share of drafts a reader would leave
# untouched, with the 95% interval of the gain over no cleanup added to no cleanup's share.
# 0.8B and 2B: PR #254 (#253), Mac MLX builds, no cleanup 47.7%. 4B: PR #262, llama.cpp on a
# Linux CPU, judged in a separate run where no cleanup scored 48.3%. Apple's model: not measured.
VOICE_ARENA_RAW = 47.7
VOICE_ARENA_RAW_262 = 48.3
VOICE_ARENA = {  # model -> (untouched %, low, high, source)
    "Qwen3.5-0.8B": (50.3, 47.7 - 0.7, 47.7 + 6.0, "mac"),
    "Qwen3.5-2B": (52.3, 47.7 + 1.3, 47.7 + 8.6, "mac"),
    "Qwen3.5-4B": (53.6, 48.3 + 0.7, 48.3 + 10.6, "linux-cpu"),
}

INK, MUTED, GRIDC = "#1d2026", "#6b7280", "#e8eaed"
OFFERED, CANDIDATE = "#1f5f99", "#7a8494"


def score(system: str, path: Path) -> dict:
    """Pooled WER over SETS, its 95% interval and the median wait, from one cell per set."""
    units, waits = [], []
    for set_name in SETS:
        clips = grid.read_jsonl(grid.SETS / f"{set_name}.jsonl")
        rows = {r["id"]: r for r in grid.read_jsonl(grid.RESULTS / set_name / path.name)}
        missing = [c["id"] for c in clips if c["id"] not in rows]
        if missing:
            raise SystemExit(f"{set_name}/{path.name}: {len(missing)} clips missing")
        for clip in clips:
            row = rows[clip["id"]]
            ref = grid.normalise(clip["text"], "en")
            hyp = grid.normalise(grid.final_text(system, row), "en")
            units.append((grid.edits(ref, hyp), len(ref)))
            waits.append(grid.wait_s(system, row))
    errors, words = sum(e for e, _ in units), sum(w for _, w in units)
    lo, hi = grid.interval(units)
    return {"wer": 100 * errors / words, "lo": 100 * lo, "hi": 100 * hi, "wait": statistics.median(waits)}


def race_loads() -> list[float]:
    loads = []
    for set_name in SETS:
        log = json.loads((grid.GRID / "races" / f"{RACE_TAG}-{set_name}.json").read_text())
        loads += [log["start"]["load5"], log["end"]["load5"]]
    return loads


def points() -> dict[str, dict]:
    pts = {}
    for system, (label, gb, offered) in SYSTEMS.items():
        if system == "parakeet-v3-coreml":
            before = score(f"{system}@{BEFORE}", Path(f"{system}@{BEFORE}.jsonl.{RACE_TAG}"))
            after = score(system, Path(f"{system}.jsonl.{RACE_TAG}"))
            pts[system] = dict(label=label, gb=gb, offered=offered, **after,
                               before={**before, "gb": gb}, estimated=False)
        elif system == "bark-3.0-pro-coreml":
            before = score(system, Path(f"{system}.jsonl"))
            after = {**before, "wait": before["wait"] * BARK_RATIO}
            pts[system] = dict(label=label, gb=BARK_AFTER_GB, offered=offered, **after,
                               before={**before, "gb": gb}, estimated=True)
        else:
            pts[system] = dict(label=label, gb=gb, offered=offered,
                               **score(system, Path(f"{system}.jsonl")))
    for system, p in pts.items():
        b = p.get("before")
        extra = f"  (before: {b['wer']:.2f}%, {b['wait'] * 1000:.0f} ms, {b['gb']:.2f} GB)" if b else ""
        print(f"{p['label']:34} WER {p['wer']:.2f}% [{p['lo']:.2f}, {p['hi']:.2f}]  "
              f"wait {p['wait'] * 1000:.0f} ms  {p['gb']:.2f} GB{extra}")
    return pts


def front(pts: list[tuple[float, float, str]]) -> list[tuple[float, float, str]]:
    """Lower-left Pareto front of (x, wer, name)."""
    best, out = float("inf"), []
    for x, wer, name in sorted(pts):
        if wer < best:
            out.append((x, wer, name))
            best = wer
    return out


def style(ax) -> None:
    ax.set_xscale("log")
    ax.grid(color=GRIDC, lw=0.8)
    ax.set_axisbelow(True)
    ax.spines[["top", "right"]].set_visible(False)
    ax.tick_params(colors=INK)
    ax.xaxis.set_minor_formatter(plt.NullFormatter())
    ax.get_xaxis().set_major_formatter(plt.FuncFormatter(lambda v, _: f"{v:g}"))


def speech_chart(pts: dict[str, dict], key: str, path: Path, loads: list[float],
                 oct_check: tuple[float, float]) -> None:
    scale = 1000 if key == "wait" else 1
    fig, ax = plt.subplots(figsize=(13, 8.2), dpi=220)
    style(ax)
    moved = {s: p for s, p in pts.items() if "before" in p}
    # the two fronts: every point at its before / after position
    for when, ls, lw in (("before", (0, (4, 3)), 1.2), ("after", "-", 1.6)):
        coords = []
        for s, p in pts.items():
            q = p["before"] if (when == "before" and s in moved) else p
            coords.append((q[key] * scale, q["wer"], s))
        f = front(coords)
        ax.plot([x for x, _, _ in f], [w for _, w, _ in f], ls=ls, lw=lw, color=MUTED,
                alpha=0.6 if when == "before" else 0.9, zorder=1)
    texts = []
    for s, p in pts.items():
        colour = OFFERED if p["offered"] else CANDIDATE
        marker = "o" if p["offered"] else "s"
        x = p[key] * scale
        ax.errorbar(x, p["wer"], yerr=[[p["wer"] - p["lo"]], [p["hi"] - p["wer"]]], fmt="none",
                    ecolor=colour, elinewidth=1, alpha=0.45, zorder=2)
        ax.scatter(x, p["wer"], s=90 if p["offered"] else 70, marker=marker, color=colour,
                   edgecolor="white", linewidth=0.8, zorder=4)
        def fmt(v: float) -> str:
            return f"{v:.0f} ms" if key == "wait" else f"{v:.2f} GB"

        label = f"{p['label']}\n{p['wer']:.2f}%, {fmt(x)}"
        estimated = p.get("estimated") and key == "wait"  # Bark's disk change is measured (#341)
        at = (x, p["wer"])
        if s in moved:
            b = p["before"]
            bx = b[key] * scale
            ax.errorbar(bx, b["wer"], yerr=[[b["wer"] - b["lo"]], [b["hi"] - b["wer"]]], fmt="none",
                        ecolor=colour, elinewidth=1, alpha=0.3, zorder=2)
            ax.scatter(bx, b["wer"], s=90, marker=marker, facecolor="white", edgecolor=colour,
                       linewidth=1.6, zorder=4)
            if abs(bx - x) / x > 0.01:
                # the shaft as a line (dashed when estimated), then a small head at the after point
                ax.plot([bx * 0.97, x * 1.06], [b["wer"], p["wer"]], color=colour, lw=1.6, zorder=3,
                        ls=(0, (3, 2)) if estimated else "-")
                ax.annotate("", xy=(x * 1.03, p["wer"]), xytext=(x * 1.09, p["wer"]), zorder=3,
                            arrowprops=dict(arrowstyle="-|>,head_length=0.6,head_width=0.3",
                                            color=colour, lw=1.6, shrinkA=0, shrinkB=0))
                label = f"{p['label']}\n{p['wer']:.2f}%, {fmt(bx)} → {fmt(x)}"
                if estimated:
                    label += "\n(after: estimated from M1 Pro ratio)"
                if key == "gb":
                    at = (bx, b["wer"] + 0.3)
            else:
                label += " (same before and after)"
                if key == "gb":
                    at = (x * 0.8, p["wer"] - 0.5)
        texts.append(ax.text(*at, label, fontsize=8.5, color=INK,
                             fontweight="bold" if p["offered"] else "normal"))
    adjust_text(texts, ax=ax, expand=(1.25, 1.5), force_text=(0.4, 0.6),
                arrowprops=dict(arrowstyle="-", color="#b8bec7", lw=0.6))
    if key == "wait":
        ax.set_xticks([20, 50, 100, 200, 500, 1000])
        ax.set_xlabel("Wait after you let go of the key, median (milliseconds, log scale)", color=INK)
        d = pts["parakeet-v3-coreml"]
        title = (f"Speech: the default's wait fell from {d['before']['wait'] * 1000:.0f} to "
                 f"{d['wait'] * 1000:.0f} ms; the most accurate models wait about 6 times as long")
    else:
        ax.set_xticks([0.2, 0.5, 1, 2, 4])
        ax.set_xlabel("Disk the model takes (GB, log scale)", color=INK)
        title = "Speech: accuracy against disk; Bark 3.0 Pro now takes half the space"
    ax.set_ylabel("Words wrong (WER, %), lower is better", color=INK)
    ax.set_title(title, loc="left", fontweight="bold", color=INK, fontsize=13)
    handles = [
        plt.Line2D([], [], ls="", marker="o", ms=9, color=OFFERED, label="in v2t's model menu"),
        plt.Line2D([], [], ls="", marker="s", ms=8, color=CANDIDATE, label="tested, not offered"),
        plt.Line2D([], [], ls="", marker="o", ms=9, mfc="white", mec=OFFERED, mew=1.6,
                   label="before 13 Dec (hollow) → after (filled)"),
        plt.Line2D([], [], ls=(0, (3, 2)), color=OFFERED, lw=1.6, label="arrow: estimated, not measured here"),
        plt.Line2D([], [], ls="-", color=INK, lw=2, alpha=0.8, label="best trade-offs now"),
        plt.Line2D([], [], ls=(0, (4, 3)), color=INK, lw=1.4, alpha=0.55, label="best trade-offs before"),
        plt.Line2D([], [], ls="", marker="|", ms=12, color=MUTED, label="bar: 95% range of the WER"),
    ]
    if key != "wait":  # nothing on the disk chart is estimated
        handles = [h for h in handles if "estimated" not in h.get_label()]
    ax.legend(handles=handles, loc="upper right", frameon=False, fontsize=9, labelcolor=INK)
    lo, hi = min(loads), max(loads)
    bark = (
        "Bark 3.0 Pro: its October cell on this Mac; after = that wait × 0.50, the before/after ratio #341 "
        "measured on an M1 Pro (word errors unchanged).\n"
        if key == "wait" else
        "Disk: the published weights, or what v2t keeps after compiling a Core ML model; Bark 3.0 Pro's "
        "encoder went from 1,197 to 600 MB (#341), word errors unchanged.\n"
    )
    note = (
        "Apple M4 Pro, 14 cores, 48 GB. 300 English clips of 2 to 35 s (LibriSpeech test clean and other, "
        "150 each), scored the Open ASR Leaderboard's way.\n"
        f"Parakeet v3 Core ML: v2t at 668fb2f (13 Dec) and at today's main, raced clip by clip in one process "
        f"on 14 Dec, 5-minute load average {lo:.0f} to {hi:.0f} (14 cores).\n"
        + bark
        + "Every other point: that system's October 2026 run on this Mac; this week's changes did not touch them. "
        + (f"The before arm ({oct_check[0]:.0f} ms) matched Parakeet's own October run ({oct_check[1]:.0f} ms), so "
           "October waits sit on the same scale." if key == "wait" else "")
        + "\nOverlapping bars are ties. Sources: utils/asr_grid/plot_frontier.py."
    )
    fig.text(0.01, 0.01, note, fontsize=8, color=MUTED, ha="left", va="bottom")
    fig.tight_layout(rect=(0, 0.11, 1, 1))
    fig.savefig(path)
    plt.close(fig)
    print(path)


def cleanup_chart(path: Path) -> None:
    rows = grid.read_jsonl(CLEANUP_RACE)
    here = {}
    for model in ("Qwen3.5-0.8B", "Qwen3.5-2B"):
        here[model] = statistics.median(r["seconds"] for r in rows if r["model"] == model)
    loads = [r["load1"] for r in rows]
    pairs: dict[tuple[str, str], dict[str, float]] = {}
    for r in rows:
        pairs.setdefault((r["set"], r["id"]), {})[r["model"]] = r["seconds"]
    ratio = statistics.median(v["Qwen3.5-2B"] / v["Qwen3.5-0.8B"] for v in pairs.values() if len(v) == 2)
    fig, (ax, side) = plt.subplots(1, 2, figsize=(14, 7), dpi=220, gridspec_kw={"width_ratios": (2.6, 1)})
    style(ax)
    raw = VOICE_ARENA_RAW
    ax.axhline(raw, ls=(0, (4, 3)), lw=1.2, color=MUTED, zorder=1)
    ax.text(0.052, raw + 0.15, f"No cleanup (text as transcribed): {raw:.1f}%", fontsize=9, color=MUTED, va="bottom")
    texts, front_pts = [], []
    for key, (untouched, lo, hi, source) in VOICE_ARENA.items():
        label, _, _, secs = CLEANUP[key]
        other_run = source != "mac"
        ax.errorbar(secs, untouched, yerr=[[untouched - lo], [hi - untouched]], fmt="none", ecolor=OFFERED,
                    elinewidth=1, alpha=0.45, zorder=2)
        ax.scatter(secs, untouched, s=110, marker="s" if other_run else "o", color=OFFERED, edgecolor="white",
                   zorder=4)
        text = f"{label}\n{untouched:.1f}% untouched, {secs:.2f} s"
        if other_run:
            text += "\n(separate run, #262)"
        texts.append(ax.text(secs, untouched, text, fontsize=9, color=INK,
                             fontweight="bold" if "default" in label else "normal"))
        front_pts.append((secs, -untouched, key))
        if key in here:
            ax.scatter(here[key], untouched, s=110, marker="o", facecolor="white", edgecolor=OFFERED,
                       linewidth=1.6, zorder=4)
            ax.plot([here[key], secs], [untouched, untouched], ls=(0, (1, 2)), color=OFFERED, lw=1.2, zorder=2)
            texts.append(ax.text(here[key], untouched, f"on this Mac: {here[key]:.2f} s", fontsize=8.5,
                                 color=MUTED))
    f = front(front_pts)  # upper-left front: more untouched drafts, less time
    ax.plot([x for x, _, _ in f], [-w for _, w, _ in f], color=MUTED, lw=1.6, zorder=1)
    adjust_text(texts, ax=ax, expand=(1.2, 1.6), arrowprops=dict(arrowstyle="-", color="#b8bec7", lw=0.6))
    ax.set_xticks([0.05, 0.1, 0.2, 0.5, 1])
    ax.set_xlim(0.05, 1.3)
    ax.set_ylim(46, 60)
    ax.set_xlabel("Cleanup time per dictation, median (seconds, log scale)", color=INK)
    ax.set_ylabel("Drafts a reader would leave untouched (%), higher is better", color=INK)
    ax.set_title("Cleanup: bigger models leave a few more drafts ready to send, and take 1.7 to 4 times as long",
                 loc="left", fontweight="bold", color=INK, fontsize=13)
    handles = [
        plt.Line2D([], [], ls="", marker="o", ms=9, color=OFFERED, label="Mac build, judged in #254"),
        plt.Line2D([], [], ls="", marker="s", ms=9, color=OFFERED, label="Linux CPU build, judged in a separate run (#262)"),
        plt.Line2D([], [], ls="", marker="o", ms=9, mfc="white", mec=OFFERED, mew=1.6,
                   label="same model re-timed on this M4 Pro, interleaved"),
        plt.Line2D([], [], ls="-", color=MUTED, lw=1.6, label="best trade-offs"),
        plt.Line2D([], [], ls="", marker="|", ms=12, color=OFFERED, alpha=0.5,
                   label="bar: 95% range of the gain over no cleanup"),
    ]
    ax.legend(handles=handles, loc="upper left", frameon=False, fontsize=9, labelcolor=INK)
    # the safety check: how much of what was said each model keeps
    names = list(CLEANUP)
    side.set_title("Safety check: words kept (%)", loc="left", fontweight="bold", color=INK, fontsize=11)
    for i, key in enumerate(names):
        label, kept, _, _ = CLEANUP[key]
        side.scatter(kept, i, s=90, marker="D" if key == "apple" else "o", color=OFFERED, zorder=3)
        side.text(kept + 0.06, i, f"{kept:.2f}%", fontsize=9, color=INK, va="center")
    side.set_yticks(range(len(names)), [CLEANUP[k][0] for k in names], color=INK, fontsize=9)
    side.invert_yaxis()
    side.set_xlim(98.5, 100)
    side.set_ylim(len(names) - 0.4, -0.8)
    side.grid(color=GRIDC, lw=0.8, axis="x")
    side.spines[["top", "right", "left"]].set_visible(False)
    side.tick_params(axis="y", length=0)
    side.set_xlabel("words kept (%)", color=INK)
    e22 = ", ".join(f"{CLEANUP[k][0].split(' (')[0]} {CLEANUP[k][2]:.2f}%" for k in names)
    note = (
        "Untouched drafts: Voice Arena's 151 public dictation clips, judged by its AMEND judge (Claude Opus 5.5). "
        f"Qwen3.5 0.8B and 2B: #253/#254, Mac MLX builds, no cleanup {raw:.1f}%.\n"
        f"Qwen3.5 4B: #262, llama.cpp on a Linux CPU, judged in a separate run where no cleanup scored "
        f"{VOICE_ARENA_RAW_262:.1f}%. Apple's model: not measured on this test (it cannot run on this Mac).\n"
        "Times and words kept: #129 (16 GB M1 Pro, busy, separate batches, 600 Parakeet v3 transcripts). "
        f"This Mac (M4 Pro, 48 GB): 0.8B and 2B alternating per transcript on the same 600, 1-minute load "
        f"{min(loads):.0f} to {max(loads):.0f}; 2B took {ratio:.2f}× as long.\n"
        "Differences from a word-for-word transcript (Earnings22, removing fillers counts against it): "
        f"no cleanup {RAW_FORMATTED_WER:.2f}%, {e22} (#129). Sources: utils/asr_grid/plot_frontier.py."
    )
    fig.text(0.01, 0.01, note, fontsize=8, color=MUTED, ha="left", va="bottom")
    fig.tight_layout(rect=(0, 0.12, 1, 1))
    fig.savefig(path)
    plt.close(fig)
    print(path, {k: round(v, 3) for k, v in here.items()}, f"ratio {ratio:.2f}")


def main() -> None:
    plt.rcParams.update({"font.size": 10, "font.sans-serif": ["Arial", "DejaVu Sans"]})
    pts = points()
    loads = race_loads()
    # today's before arm against the same code path's October cell: is October's scale today's?
    october = score("parakeet-v3-coreml", Path("parakeet-v3-coreml.jsonl"))
    oct_check = (pts["parakeet-v3-coreml"]["before"]["wait"] * 1000, october["wait"] * 1000)
    speech_chart(pts, "wait", OUT / "speech-frontier-wait-2026-12.png", loads, oct_check)
    speech_chart(pts, "gb", OUT / "speech-frontier-disk-2026-12.png", loads, oct_check)
    cleanup_chart(OUT / "cleanup-frontier-2026-12.png")


if __name__ == "__main__":
    main()
