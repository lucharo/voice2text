# /// script
# requires-python = ">=3.11"
# dependencies = ["matplotlib", "numpy", "kaldialign>=0.12", "num2words", "regex", "soundfile"]
# ///
"""Dictation leaderboard: speech-to-text setups on Voice Arena's 151 public Dictation Bench clips.

Maintainer-only. Three kinds of setup, each drawn with its own marker shape:

- ASR alone: a grid system's raw transcript.
- ASR + cleanup: that transcript through v2t's casual cleanup (cleanup_hillclimb.py's `casual`
  variant, the shipped prompt, on a small Qwen3.5).
- Built-in clean mode: a model that cleans while it transcribes (Cohere Transcribe 2's
  `transcript_mode="clean"`, Underdog Bark 3.0 Clean).

Each setup is scored by Voice Arena's AMEND judge (voicearena.py): ZER, the share of drafts that
need no edit, and AMEND, character edits over characters, with bootstrap intervals; and placed
on two Pareto fronts, against the wait after release (the ASR's decode plus the cleanup) and
against the weights on disk.

    python grid.py prepare && python grid.py run --system <s> --set voicearena    # on Max
    python leaderboard.py csv --system <s>                    # VA/data-asr-<s>.csv from the grid
    python cleanup_hillclimb.py run --variant casual --model 0.8b --set va@<s>
    python cleanup_hillclimb.py va-csv --set va@<s> --run casual@0.8b     # data-asr-<s>+casual@0.8b.csv
    uv run voicearena.py judge --data data-asr-<s>+casual@0.8b.csv      # paid: ask first
    uv run leaderboard.py board                               # table and figure, judged arms only
    uv run leaderboard.py board --proxy                       # free stand-in score for every arm

`--proxy` scores a draft as needing no edit when it matches the intended text after the Open ASR
Leaderboard's normalisation (case, punctuation, numbers as digits), as `cleanup_hillclimb.py
score` does: free, stricter than the judge, and it cannot credit a correction kept whole.
"""

from __future__ import annotations

import argparse
import csv
import json
import statistics
import sys
from collections import Counter
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import voicearena as va  # noqa: E402

GRID_SET = "voicearena"
# grid system -> (label, GB of weights as published, kind). Sizes: the model's weight files on
# Hugging Face (plot_pareto.py's for the systems it has; Cohere Transcribe 2's model.safetensors
# 4.295 GB and Bark 3.0 Clean's model.bark 0.179 GB, read 2026-12-11)
ASR = {
    "parakeet-v3-coreml": ("Parakeet v3 Core ML (v2t default)", 0.633, "asr"),
    "cohere-transcribe-2-nano": ("Cohere Transcribe 2 Nano", 0.914, "asr"),
    "cohere-transcribe-2": ("Cohere Transcribe 2", 4.295, "asr"),
    "whisper-turbo": ("Whisper large-v3 turbo", 1.614, "asr"),
    "cohere-transcribe-2-nano-clean": ("Cohere Transcribe 2 Nano, clean mode", 0.914, "clean"),
    "cohere-transcribe-2-clean": ("Cohere Transcribe 2, clean mode", 4.295, "clean"),
    "bark-3.0-clean": ("Underdog Bark 3.0 Clean", 0.179, "clean"),
}
# cleanup run (cleanup_hillclimb.py <variant>@<model>) -> (label, GB of weights)
CLEANUP = {
    "casual@0.8b": ("Qwen3.5 0.8B cleanup", 0.625),  # v2t's default cleanup model
    "casual@2b": ("Qwen3.5 2B cleanup", 1.722),
}
# the name each speech model goes by on the Pareto panels, beside its own point
SHORT = {
    "parakeet-v3-coreml": "Parakeet v3 (v2t default)",
    "cohere-transcribe-2-nano": "Cohere 2 Nano",
    "cohere-transcribe-2": "Cohere 2",
    "whisper-turbo": "Whisper turbo",
    "cohere-transcribe-2-nano-clean": "Cohere 2 Nano, clean",
    "cohere-transcribe-2-clean": "Cohere 2, clean",
    "bark-3.0-clean": "Bark 3.0 Clean",
}
# a cleanup run's marker fill (its shape is the ASR + cleanup square): light for the small model
FILL = {"casual@0.8b": "white", "casual@2b": "#9aa5b1"}
KINDS = {  # kind -> (legend, marker)
    "asr": ("ASR alone", "o"),
    "hybrid": ("ASR + cleanup", "s"),
    "clean": ("ASR with built-in clean mode", "^"),
}


def read_csv(path: Path) -> list[dict]:
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def cmd_csv(a) -> None:
    """data-asr-<system>.csv: Voice Arena's clips with the grid system's transcript as the raw
    draft (and as the cleaned one until a cleanup run replaces it), its wait as stt_s."""
    import grid

    rows = {r["id"]: r for r in grid.read_jsonl(grid.RESULTS / GRID_SET / f"{a.system}.jsonl")}
    meta = read_csv(va.ROOT / "meta.csv")
    missing = [m["id"] for m in meta if m["id"] not in rows]
    if missing:
        sys.exit(f"{a.system}: {len(missing)} clips not transcribed yet ({', '.join(missing[:3])}…)")
    out = []
    for m in meta:
        r = rows[m["id"]]
        text = grid.final_text(a.system, r)
        out.append({"id": m["id"], "domain": m["domain"], "spoken_text": m["spoken_text"],
                    "intended_text": m["intended_text"], "v2t_raw": text, "v2t_clean": text,
                    "backend": "grid", "model": a.system, "cleanup_model": "", "version": "",
                    "stt_s": round(grid.wait_s(a.system, r), 4), "cleanup_s": 0})
    path = va.ROOT / f"data-asr-{a.system}.csv"
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(out[0]))
        w.writeheader()
        w.writerows(out)
    print(f"wrote {path} ({len(out)} rows)")


def _norm(text: str) -> list[str]:
    from oasr import normalise

    return normalise(text, "en")


def proxy_summary(rows: list[dict]) -> dict:
    """voicearena.summarise's shape from the free stand-in: a draft needs no edit when it matches
    the intended text after normalisation; AMEND's place holds word edits over intended words."""
    from oasr import edits

    out = {}
    for c in va.COLS:
        refs = [_norm(r["intended_text"]) for r in rows]
        hyps = [_norm(r[c]) for r in rows]
        ok = [h == ref for h, ref in zip(hyps, refs)]
        errs = [edits(ref, h, "en") for ref, h in zip(refs, hyps)]
        words = [len(ref) for ref in refs]
        n = len(rows)

        def zer(idx):
            return sum(ok[i] for i in idx) / len(idx)

        def wer(idx):
            return sum(errs[i] for i in idx) / max(1, sum(words[i] for i in idx))

        out[c] = {"rows": n, "failed": 0, "ZER": zer(range(n)), "ZER_ci": va.bootstrap(zer, n),
                  "AMEND": wer(range(n)), "AMEND_ci": va.bootstrap(wer, n)}
    return out


def judged_drafts_match(rows: list[dict], scored: Path, col: str) -> bool:
    """True when `scored` judged exactly these drafts: the same clips, intended texts and `col`
    text as the current data csv. A rerun that rewrote the data csv leaves the old scores behind,
    and those must not be ranked against the new run's drafts and timings."""
    judged = {r["id"]: r for r in read_csv(scored)}
    if set(judged) != {r["id"] for r in rows}:
        return False
    return all(judged[r["id"]]["intended_text"] == r["intended_text"] and judged[r["id"]][col] == r[col]
               for r in rows)


def judge_of(scored: Path) -> tuple[str, str]:
    """(model, effort) that judged `scored`, from the sidecar voicearena.py judge writes beside it.
    Scores from before the sidecar (13 Dec 2026 and earlier) were all judged with the defaults."""
    side = scored.with_name(scored.name + ".judge.json")
    if not side.exists():
        return va.MODEL, "max"
    j = json.loads(side.read_text())
    return j["model"], j["effort"]


def judge_label(pts: list[dict]) -> str:
    """The figure's judge line, from the scores it shows."""
    model, effort = next((p["judge"] for p in pts if p.get("judge")), (va.MODEL, "max"))
    name = {"claude-opus-5-5": "Claude Opus 5.5"}.get(model, model)
    return f"Voice Arena's AMEND judge ({name}, {effort} effort)"


def arms(proxy: bool) -> list[dict]:
    """Every setup with a score: each ASR alone, and each ASR with each cleanup run exported for
    it. A judged arm needs its scored-asr-<s>+<run>.csv (or scored-asr-<s>.csv for the ASR alone);
    a proxy arm only its data csv. A judged arm with any unscored draft is left out, so every
    setup on the board is scored on all the clips, and so is one whose drafts changed after they
    were judged."""
    out = []

    def current(rows: list[dict], scored: Path, col: str, name: str) -> bool:
        if proxy or judged_drafts_match(rows, scored, col):
            return True
        print(f"left out {name}: its drafts changed since {scored.name} judged them; rerun the judge",
              file=sys.stderr)
        return False

    def complete(score: dict, name: str) -> bool:
        if score["failed"] or score["ZER"] is None:
            print(f"left out {name}: {score['failed']} of {score['rows'] + score['failed']} drafts unscored; "
                  "rerun the judge to fill them", file=sys.stderr)
            return False
        return True

    # every scored candidate first; the board's one judge is chosen over all of them, then each speech
    # model keeps its first raw arm from that judge (a cleanup export's, else its own csv's)
    raws: dict[str, list[dict]] = {}
    hybrids: dict[str, list[dict]] = {}
    for system, (label, gb, kind) in ASR.items():
        alone = va.ROOT / f"data-asr-{system}.csv"
        alone_rows = read_csv(alone) if alone.exists() else None
        drafts = {r["id"]: (r["intended_text"], r["v2t_raw"]) for r in alone_rows} if alone_rows else None
        # the speech model's own timings, which a rerun with the same text still updates
        alone_stt = {r["id"]: float(r["stt_s"]) for r in alone_rows} if alone_rows else None
        for run, (clabel, cgb) in CLEANUP.items():
            data = va.ROOT / f"data-asr-{system}+{run}.csv"
            scored = va.ROOT / f"scored-asr-{system}+{run}.csv"
            if not data.exists() or (not proxy and not scored.exists()):
                continue
            rows = read_csv(data)
            if drafts is not None and {r["id"]: (r["intended_text"], r["v2t_raw"]) for r in rows} != drafts:
                # the speech model was run again after this cleanup export: its drafts are stale
                print(f"left out {label} + {clabel}: {data.name} was made from older {label} drafts "
                      f"than {alone.name}; rerun the cleanup and export it again", file=sys.stderr)
                continue
            s = proxy_summary(rows) if proxy else va.summarise(scored)
            stt = [alone_stt[r["id"]] if alone_stt else float(r["stt_s"]) for r in rows]
            both = [t + float(r["cleanup_s"] or 0) for t, r in zip(stt, rows)]
            if complete(s["v2t_raw"], label) and current(rows, scored, "v2t_raw", label):
                raws.setdefault(system, []).append(dict(
                    system=system, run=None, label=label, kind=kind, gb=gb, wait=statistics.median(stt),
                    judge=None if proxy else judge_of(scored), **s["v2t_raw"]))
            if complete(s["v2t_clean"], f"{label} + {clabel}") and current(
                rows, scored, "v2t_clean", f"{label} + {clabel}"
            ):
                hybrids.setdefault(system, []).append(dict(
                    system=system, run=run, label=f"{label} + {clabel}", kind="hybrid", gb=gb + cgb,
                    wait=statistics.median(both), base=label, judge=None if proxy else judge_of(scored),
                    **s["v2t_clean"]))
        # the ASR alone, from its own data csv
        data, scored = va.ROOT / f"data-asr-{system}.csv", va.ROOT / f"scored-asr-{system}.csv"
        if data.exists() and (proxy or scored.exists()):
            rows = read_csv(data)
            s = (proxy_summary(rows) if proxy else va.summarise(scored))["v2t_raw"]
            if complete(s, label) and current(rows, scored, "v2t_raw", label):
                raws.setdefault(system, []).append(dict(
                    system=system, run=None, label=label, kind=kind, gb=gb,
                    wait=statistics.median(float(r["stt_s"]) for r in rows),
                    judge=None if proxy else judge_of(scored), **s))
    # one judge for the whole board, so two judges' scores are never ranked against each other
    judges = Counter(a["judge"] for group in (*raws.values(), *hybrids.values()) for a in group if a["judge"])
    keep = judges.most_common(1)[0][0] if judges else None

    def same_judge(a: dict) -> bool:
        if a["judge"] in (None, keep):
            return True
        print(f"left out {a['label']} ({a['run'] or 'alone'}): judged by {a['judge'][0]} at "
              f"{a['judge'][1]} effort, not {keep[0]} at {keep[1]} like the rest", file=sys.stderr)
        return False

    for system in ASR:
        raw = next((a for a in raws.get(system, []) if same_judge(a)), None)
        out += [raw] if raw else []
        out += [a for a in hybrids.get(system, []) if same_judge(a)]
    return out


def front(pts: list[dict], key: str) -> list[dict]:
    """Upper-left Pareto front on (key, ZER): no other setup is both cheaper and better."""
    best, out = -1.0, []
    for p in sorted(pts, key=lambda p: (p[key], -p["ZER"])):
        if p["ZER"] > best:
            out.append(p)
            best = p["ZER"]
    return out


def table(pts: list[dict], proxy: bool) -> str:
    score = "Matches intended (stand-in)" if proxy else "ZER (95% CI)"
    edit = "Word edits (stand-in)" if proxy else "AMEND (95% CI)"
    lines = [f"| Setup | Kind | {score} | {edit} | Wait, median | Weights |", "|---|---|--:|--:|--:|--:|"]
    for p in sorted(pts, key=lambda p: (-p["ZER"], p["AMEND"])):
        z, (zl, zh) = 100 * p["ZER"], (100 * x for x in p["ZER_ci"])
        e, (el, eh) = 100 * p["AMEND"], (100 * x for x in p["AMEND_ci"])
        lines.append(f"| {p['label']} | {KINDS[p['kind']][0]} | {z:.1f}% ({zl:.1f} to {zh:.1f}) | "
                     f"{e:.2f}% ({el:.2f} to {eh:.2f}) | {p['wait']:.2f} s | {p['gb']:.2f} GB |")
    return "\n".join(lines)


def draw(pts: list[dict], out: Path, proxy: bool) -> None:
    """The ranked board with 95% intervals, then quality against wait and against disk. On the two
    Pareto panels each speech model is named once, at its own point, with an arrow to each of its
    cleanup runs: the marker's shape is the kind of setup, its fill the cleanup model."""
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    ink, grey = "#1d2026", "#6b7280"
    plt.rcParams.update({"font.size": 10, "text.color": ink, "axes.labelcolor": ink})
    ranked = sorted(pts, key=lambda p: (-p["ZER"], p["AMEND"]))  # a tie in ZER goes to fewer edits
    fig = plt.figure(figsize=(22, 9), dpi=200)
    gs = fig.add_gridspec(1, 3, width_ratios=[1.05, 1, 1], wspace=0.22)
    axes = [fig.add_subplot(gs[0, i]) for i in range(3)]
    fig.subplots_adjust(left=0.15, right=0.99, top=0.91, bottom=0.2)  # before any label is placed
    ylabel = "Drafts matching the intended text (stand-in), %" if proxy else "Drafts needing no edit (ZER), %"

    def mark(ax, x, y, p, size):
        ax.scatter(x, y, marker=KINDS[p["kind"]][1], s=size, color=FILL.get(p["run"], ink), edgecolor=ink,
                   linewidth=1.4, zorder=3)

    ax = axes[0]
    for y, p in enumerate(reversed(ranked)):
        lo, hi = (100 * x for x in p["ZER_ci"])
        ax.plot([lo, hi], [y, y], color=grey, lw=1.4, marker="|", ms=6)
        mark(ax, 100 * p["ZER"], y, p, 55)
        ax.annotate(f"{100 * p['ZER']:.1f}", (hi, y), xytext=(5, 0), textcoords="offset points", va="center",
                    fontsize=8.5, color=grey)
    names = [SHORT.get(p["system"], p["label"]) + (f" + {CLEANUP[p['run']][0]}" if p["run"] else "")
             for p in reversed(ranked)]
    ax.set_yticks(range(len(ranked)), names, fontsize=8.5)
    ax.set_xlabel(f"{ylabel}, with its 95% interval\n(a tie goes to the setup with fewer edits)")
    ax.set_title("Leaderboard", loc="left", fontweight="bold")
    runs = [run for run in CLEANUP if any(p["run"] == run for p in pts)]
    for ax, key, xlabel in ((axes[1], "wait", "Wait after release, median (s, log scale):\nspeech model, plus cleanup"),
                            (axes[2], "gb", "Weights on disk (GB, log scale):\nspeech model, plus cleanup model")):
        f = front(pts, key)
        ax.plot([p[key] for p in f], [100 * p["ZER"] for p in f], ls="--", color=ink, lw=1.2, zorder=1)
        alone = {p["system"]: p for p in pts if p["run"] is None}
        for p in pts:
            lo, hi = (100 * x for x in p["ZER_ci"])
            # capped, so an interval never reads as a gridline
            ax.plot([p[key]] * 2, [lo, hi], color=grey, lw=0.8, alpha=0.45, marker="_", ms=6, zorder=0)
            if p["run"] and p["system"] in alone:  # arrow from the speech model alone to it with cleanup
                b = alone[p["system"]]
                # with two cleanup models, one model's two arrows bend opposite ways so they part
                rad = 0 if len(runs) == 1 else (0.25 if p["run"] == runs[0] else -0.25)
                ax.annotate("", (p[key], 100 * p["ZER"]), (b[key], 100 * b["ZER"]),
                            arrowprops=dict(arrowstyle="-|>", color=grey, lw=1.0, shrinkA=5, shrinkB=6,
                                            ls=":" if b["kind"] == "clean" else "-",
                                            connectionstyle=f"arc3,rad={rad}"),
                            zorder=2)
        for p in pts:
            mark(ax, p[key], 100 * p["ZER"], p, 95 if p in f else 55)
        ax.set_xscale("log")
        lo_x, hi_x = min(p[key] for p in pts), max(p[key] for p in pts)
        ax.set_xlim(lo_x / 3.2, hi_x * 1.4)  # room on the left for the names
        ax.set_ylim(min(100 * p["ZER_ci"][0] for p in pts) - 2, max(100 * p["ZER_ci"][1] for p in pts) + 2)
        ticks = [t for t in (0.05, 0.1, 0.2, 0.3, 0.5, 1, 2, 3, 5, 10) if lo_x / 3.2 <= t <= hi_x * 1.4]
        ax.set_xticks(ticks)
        ax.xaxis.set_major_formatter(plt.FuncFormatter(lambda v, _: f"{v:g}"))
        ax.xaxis.set_minor_formatter(plt.NullFormatter())
        ax.set_xlabel(xlabel)
        ax.set_ylabel(ylabel + ", higher is better")
        ax.grid(axis="y", color="#e8eaed")
        # each name goes beside its own point where its box clears every marker and earlier name
        fig.canvas.draw()
        renderer = fig.canvas.get_renderer()
        r = 7 * fig.dpi / 72
        dots = [ax.transData.transform((p[key], 100 * p["ZER"])) for p in pts]
        boxes = []
        # the front and each arrow, sampled every 3 px, so no name sits on a line
        segs = [(f[i], f[i + 1]) for i in range(len(f) - 1)] + [(alone[p["system"]], p) for p in pts
                                                                  if p["run"] and p["system"] in alone]
        for p in pts:  # each interval as a segment too
            segs.append((dict(p, ZER=p["ZER_ci"][0]), dict(p, ZER=p["ZER_ci"][1])))
        lines = []  # each line as its sampled points
        for a, b in segs:
            (x0, y0), (x1, y1) = (ax.transData.transform((q[key], 100 * q["ZER"])) for q in (a, b))
            n = max(2, int(((x1 - x0) ** 2 + (y1 - y0) ** 2) ** 0.5 / 3))
            lines.append([(x0 + (x1 - x0) * t / n, y0 + (y1 - y0) * t / n) for t in range(n + 1)])

        def clash(bb, own, ambiguous_ok=False):
            """How badly a name's box collides: leaving the axes, then other names and markers, then lines,
            then sitting nearer another marker than its own."""
            def gap(x, y):  # from the box's nearest edge to a point
                return ((max(bb.x0 - x, 0, x - bb.x1)) ** 2 + (max(bb.y0 - y, 0, y - bb.y1)) ** 2) ** 0.5
            mine = gap(*own)
            out = not (ax.bbox.x0 + r < bb.x0 and bb.x1 < ax.bbox.x1 - r and ax.bbox.y0 < bb.y0 and bb.y1 < ax.bbox.y1)
            return (1000 * out + 100 * sum(bb.overlaps(b) for b in boxes)
                    + 40 * sum(bb.x0 - r < x < bb.x1 + r and bb.y0 - r < y < bb.y1 + r for x, y in dots)
                    + 30 * sum(any(bb.x0 - 3 < x < bb.x1 + 3 and bb.y0 - 3 < y < bb.y1 + 3 for x, y in line)
                               for line in lines)
                    + 20 * (not ambiguous_ok and any(gap(x, y) < mine for x, y in dots)))

        near = [(dx * k, dy) for k in (1, 2) for dx, dy in ((-9, 0), (9, 0), (-9, -11), (-9, 11), (9, -11), (9, 11),
                                                            (-9, -22), (-9, 22), (9, -22), (9, 22))]
        # farther out, tied to the point by a hairline, so crowding never leaves a name ambiguous
        far = [(dx, dy) for dy in (-45, 45, -30, 30, -60, 60, 0) for dx in (-45, 45, -25, 25)]
        for p in sorted(alone.values(), key=lambda p: -p["ZER"]):
            xy = (p[key], 100 * p["ZER"])
            best = None
            for dx, dy in near + far:  # the nearest clear place first; else the least crowded
                leader = (dx, dy) in far
                t = ax.annotate(SHORT.get(p["system"], p["label"]), xy, xytext=(dx, dy), textcoords="offset points",
                                ha="right" if dx < 0 else "left", va="center", fontsize=9,
                                arrowprops=dict(arrowstyle="-", color=grey, lw=0.6, shrinkA=1, shrinkB=6)
                                if leader else None)
                # the text's own box: an Annotation's extent also spans its hairline
                t.update_positions(renderer)
                bb = matplotlib.text.Text.get_window_extent(t, renderer).expanded(1.05, 1.15)
                c = clash(bb, ax.transData.transform(xy), ambiguous_ok=leader) + 5 * leader
                if best is None or c < best[0]:
                    if best:
                        best[1].remove()
                    best = (c, t, bb)
                else:
                    t.remove()
                if c == 0:
                    break
            boxes.append(best[2])
    axes[1].set_title("Quality against speed", loc="left", fontweight="bold")
    axes[2].set_title("Quality against storage", loc="left", fontweight="bold")
    for ax in axes:
        ax.spines[["top", "right"]].set_visible(False)
    handles = [plt.Line2D([], [], ls="", marker="o", ms=9, color=ink, label="ASR alone"),
               plt.Line2D([], [], ls="", marker="^", ms=9, color=ink, label="ASR with built-in clean mode")]
    handles += [plt.Line2D([], [], ls="", marker="s", ms=9, color=FILL[run], mec=ink,
                           label=f"ASR + {CLEANUP[run][0]}") for run in runs]
    handles += [plt.Line2D([], [], ls="--", color=ink, label="Pareto front (larger markers lie on it)"),
                plt.Line2D([], [], color=grey, marker=">", ms=5, label="speech model alone → with cleanup"),
                plt.Line2D([], [], color=grey, ls=":", marker=">", ms=5, label="clean mode → with cleanup"),
                plt.Line2D([], [], color=grey, alpha=0.6, lw=1, marker="_", ms=6, label="95% interval (capped line)")]
    fig.legend(handles=handles, loc="lower center", ncol=4, frameon=False)
    judge = "free stand-in: normalised match with the intended text" if proxy else judge_label(pts)
    fig.suptitle(f"Dictation setups on Voice Arena's 151 public Dictation Bench clips · {judge} · "
                 f"Max (M1 Max, 64 GB) · {date.today().isoformat()}", x=0.01, ha="left", fontsize=11, color=grey)
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out)
    print(f"wrote {out}")


def cmd_board(a) -> None:
    pts = arms(a.proxy)
    if not pts:
        sys.exit("no setups scored yet" + ("" if a.proxy else "; --proxy scores without the judge"))
    print(table(pts, a.proxy))
    (va.ROOT / ("board-proxy.json" if a.proxy else "board.json")).write_text(json.dumps(pts, indent=2))
    default = va.ROOT / "fig" / f"{date.today().isoformat()}-leaderboard{'-proxy' if a.proxy else ''}.png"
    draw(pts, Path(a.out) if a.out else default, a.proxy)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("csv")
    c.add_argument("--system", required=True)
    c.set_defaults(fn=cmd_csv)
    b = sub.add_parser("board")
    b.add_argument("--proxy", action="store_true", help="the free stand-in score, no judge")
    b.add_argument("--out")
    b.set_defaults(fn=cmd_board)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
