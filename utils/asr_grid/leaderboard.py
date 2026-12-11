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


def arms(proxy: bool) -> list[dict]:
    """Every setup with a score: each ASR alone, and each ASR with each cleanup run exported for
    it. A judged arm needs its scored-asr-<s>+<run>.csv; a proxy arm only its data csv."""
    out = []
    for system, (label, gb, kind) in ASR.items():
        raw_done = False
        for run, (clabel, cgb) in CLEANUP.items():
            data = va.ROOT / f"data-asr-{system}+{run}.csv"
            scored = va.ROOT / f"scored-asr-{system}+{run}.csv"
            if not data.exists() or (not proxy and not scored.exists()):
                continue
            rows = read_csv(data)
            s = proxy_summary(rows) if proxy else va.summarise(scored)
            stt = [float(r["stt_s"]) for r in rows]
            both = [float(r["stt_s"]) + float(r["cleanup_s"] or 0) for r in rows]
            if not raw_done:
                out.append(dict(system=system, run=None, label=label, kind=kind, gb=gb,
                                wait=statistics.median(stt), **s["v2t_raw"]))
                raw_done = True
            out.append(dict(system=system, run=run, label=f"{label} + {clabel}", kind="hybrid",
                            gb=gb + cgb, wait=statistics.median(both), base=label, **s["v2t_clean"]))
        if not raw_done and proxy and (va.ROOT / f"data-asr-{system}.csv").exists():
            rows = read_csv(va.ROOT / f"data-asr-{system}.csv")
            out.append(dict(system=system, run=None, label=label, kind=kind, gb=gb,
                            wait=statistics.median(float(r["stt_s"]) for r in rows),
                            **proxy_summary(rows)["v2t_raw"]))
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
    """Three panels sharing one numbering (rank by score): the ranked board with 95% intervals,
    then quality against wait and against disk, each with its Pareto front, and a numbered key."""
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    ink, grey = "#1d2026", "#6b7280"
    plt.rcParams.update({"font.size": 10, "text.color": ink, "axes.labelcolor": ink})
    ranked = sorted(pts, key=lambda p: (-p["ZER"], p["AMEND"]))  # a tie in ZER goes to fewer edits
    num = {id(p): i for i, p in enumerate(ranked, 1)}
    fig = plt.figure(figsize=(24, 8.6), dpi=200)
    gs = fig.add_gridspec(1, 4, width_ratios=[0.75, 1, 1, 1.05], wspace=0.25)
    axes = [fig.add_subplot(gs[0, i]) for i in range(3)]
    ylabel = "Drafts matching the intended text (stand-in), %" if proxy else "Drafts needing no edit (ZER), %"

    def mark(ax, x, y, p, size):
        ax.scatter(x, y, marker=KINDS[p["kind"]][1], s=size, color="white" if p["kind"] == "hybrid" else ink,
                   edgecolor=ink, linewidth=1.5, zorder=3)

    ax = axes[0]
    for y, p in enumerate(reversed(ranked)):
        lo, hi = (100 * x for x in p["ZER_ci"])
        ax.plot([lo, hi], [y, y], color=grey, lw=1.4)
        mark(ax, 100 * p["ZER"], y, p, 60)
        ax.annotate(f"{100 * p['ZER']:.1f}", (hi, y), xytext=(5, 0), textcoords="offset points", va="center",
                    fontsize=8.5, color=grey)
    ax.set_yticks(range(len(ranked)), [str(num[id(p)]) for p in reversed(ranked)], fontsize=9)
    ax.set_ylabel("Setup (number in the key)")
    ax.set_xlabel(f"{ylabel},\nwith its 95% interval")
    ax.set_title("Leaderboard", loc="left", fontweight="bold")
    zs = [100 * p["ZER"] for p in pts]
    for ax, key, xlabel in ((axes[1], "wait", "Wait after release, median (s, log scale):\nspeech model, plus cleanup"),
                            (axes[2], "gb", "Weights on disk (GB, log scale):\nspeech model, plus cleanup model")):
        f = front(pts, key)
        ax.plot([p[key] for p in f], [100 * p["ZER"] for p in f], ls="--", color=ink, lw=1.2, zorder=1)
        by_label = {p["label"]: p for p in pts}
        for p in pts:
            lo, hi = (100 * x for x in p["ZER_ci"])
            ax.plot([p[key]] * 2, [lo, hi], color=grey, lw=0.8, alpha=0.35, zorder=0)
            if p.get("base") in by_label:  # arrow from the raw transcript to the same speech model after cleanup
                b = by_label[p["base"]]
                ax.annotate("", (p[key], 100 * p["ZER"]), (b[key], 100 * b["ZER"]),
                            arrowprops=dict(arrowstyle="-|>", color=grey, lw=0.9, shrinkA=6, shrinkB=6,
                                            connectionstyle="arc3,rad=0.15"), zorder=2)
        for p in pts:
            mark(ax, p[key], 100 * p["ZER"], p, 110 if p in f else 60)
        ax.set_xscale("log")
        lo_x, hi_x = min(p[key] for p in pts), max(p[key] for p in pts)
        ax.set_xlim(lo_x / 1.35, hi_x * 1.35)
        ax.set_ylim(min(zs) - 3, max(zs) + 3)
        ticks = [t for t in (0.1, 0.2, 0.3, 0.5, 1, 2, 3, 5, 10) if lo_x / 1.35 <= t <= hi_x * 1.35]
        ax.set_xticks(ticks)
        ax.xaxis.set_major_formatter(plt.FuncFormatter(lambda v, _: f"{v:g}"))
        ax.xaxis.set_minor_formatter(plt.NullFormatter())
        ax.set_xlabel(xlabel)
        ax.set_ylabel(ylabel + ", higher is better")
        ax.grid(color="#e8eaed")
        fig.canvas.draw()
        # number labels: each goes where it covers no earlier label and sits nearer its own marker
        # than any other, with a hairline to it, so a crowded pair cannot be read swapped
        pt = fig.dpi / 72
        xy = {id(p): ax.transData.transform((p[key], 100 * p["ZER"])) for p in pts}
        placed = []
        for p in sorted(pts, key=lambda p: p not in f):
            x, y = xy[id(p)]
            others = [v for k, v in xy.items() if k != id(p)]
            options = [(dx, dy) for r in (11, 18, 26) for dx, dy in
                       ((r, -r), (r, r), (-r, r), (-r, -r), (0, r + 4), (0, -r - 4), (r + 6, 0), (-r - 6, 0))]
            for dx, dy in options:
                cx, cy = x + (dx + (5 if dx > 0 else -5 if dx < 0 else 0)) * pt, y + dy * pt
                own = (cx - x) ** 2 + (cy - y) ** 2
                if all(abs(cx - qx) > 14 * pt or abs(cy - qy) > 10 * pt for qx, qy in placed) and \
                        all((cx - ox) ** 2 + (cy - oy) ** 2 > 2 * own for ox, oy in others):  # 1.4x nearer its own
                    break
            placed.append((cx, cy))
            ax.annotate(str(num[id(p)]), (p[key], 100 * p["ZER"]), xytext=(dx, dy), textcoords="offset points",
                        fontsize=8.5, fontweight="bold" if p in f else "normal", va="center",
                        ha="left" if dx > 0 else "right" if dx < 0 else "center",
                        arrowprops=dict(arrowstyle="-", color=ink, lw=0.7, shrinkA=0, shrinkB=4))
    axes[1].set_title("Quality against speed", loc="left", fontweight="bold")
    axes[2].set_title("Quality against storage", loc="left", fontweight="bold")
    for ax in axes:
        ax.spines[["top", "right"]].set_visible(False)
    keyax = fig.add_subplot(gs[0, 3])
    keyax.axis("off")
    keyax.set_title("Key (rank by score; a tie goes to fewer edits)", loc="left", fontweight="bold")
    for i, p in enumerate(ranked):
        keyax.text(0, 1 - i / max(len(ranked), 18), f"{num[id(p)]:>2}  {p['label']}", transform=keyax.transAxes,
                   va="top", fontsize=8, family="monospace")
    handles = [plt.Line2D([], [], ls="", marker=m, ms=9, color="white" if k == "hybrid" else ink, mec=ink,
                          label=name) for k, (name, m) in KINDS.items()]
    handles += [plt.Line2D([], [], ls="--", color=ink, label="Pareto front (bold numbers lie on it)"),
                plt.Line2D([], [], color=grey, marker=">", ms=5, label="speech model alone → with cleanup"),
                plt.Line2D([], [], color=grey, alpha=0.5, lw=1, label="95% interval (vertical line)")]
    fig.legend(handles=handles, loc="lower center", ncol=6, frameon=False)
    judge = ("free stand-in: normalised match with the intended text" if proxy
             else "Voice Arena's AMEND judge (Claude Opus 5.5, max effort)")
    fig.suptitle(f"Dictation setups on Voice Arena's 151 public Dictation Bench clips · {judge} · "
                 f"Max (M1 Max, 64 GB) · {date.today().isoformat()}", x=0.01, ha="left", fontsize=11, color=grey)
    fig.subplots_adjust(left=0.04, right=0.99, top=0.9, bottom=0.17)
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
