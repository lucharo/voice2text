# /// script
# requires-python = ">=3.11"
# dependencies = ["matplotlib", "numpy", "kaldialign>=0.12", "num2words", "regex"]
# ///
"""WER against signal-to-noise ratio on the transit-noise sets (#279), as a chart and a table.

    uv run --script utils/asr_grid/plot_transit.py    # -> ~/.v2t/eval/grid/<date>-transit.png

Left: every system on the 150 clips mixed with DEMAND's transit and street noise at each SNR, raw
audio (filled markers, solid lines) and after DeepFilterNet 3 (hollow markers, dashed lines),
with 95% intervals from resampling clips. Middle: the same clips mixed with real London
Underground recordings (`tube-*`), raw audio. Right: the default model (Parakeet v3) per kind of
noise. Scored with the grid's own normaliser and alignment; a cell is drawn once every clip has
a result. Prints the Markdown tables the README carries.
"""

from __future__ import annotations

import sys
from datetime import date
from pathlib import Path

import matplotlib.pyplot as plt

sys.path.insert(0, str(Path(__file__).parent))
import grid

LEVELS = ["clean", "20", "10", "5", "0", "-5", "-10"]
DENOISED = "-dfn"


def set_name(level: str, family: str) -> str:
    """fetch_transit's set names; both families share `transit-clean`."""
    if level == "clean":
        return "transit-clean"
    return f"{family}-{level}db" if not level.startswith("-") else f"{family}-minus{level[1:]}db"



# system -> (label, marker); drawn in this order, smallest model first
SYSTEMS = {
    "cohere-transcribe-2-nano": ("Cohere Transcribe 2 Nano", "s"),
    "parakeet-v3-coreml": ("Parakeet v3, Core ML (default)", "o"),
    "bark-3.0-pro": ("Bark 3.0 Pro", "^"),
    "wispr-flow-api": ("Wispr Flow (cloud)", "P"),
}
DEFAULT = "parakeet-v3-coreml"
# (family, noise kind) -> (label, marker, line style)
KINDS = {("transit", "metro"): ("DEMAND: inside a metro train", "o", "-"),
         ("transit", "station"): ("DEMAND: metro station", "s", "-"),
         ("transit", "traffic"): ("DEMAND: street traffic", "^", "-"),
         ("transit", "bus"): ("DEMAND: inside a bus", "D", "-"),
         ("tube", "train"): ("Tube: on board", "o", ":"),
         ("tube", "platform"): ("Tube: platform", "s", ":")}
INK, MUTED, GRID = "#1d2026", "#6b7280", "#e8eaed"


def clip_errors(system: str, set_name: str) -> dict[str, tuple[int, int]] | None:
    """clip id -> (errors, reference words) for one finished cell, or None."""
    path = grid.RESULTS / set_name / f"{system}.jsonl"
    rows = {r["id"]: r for r in grid.read_jsonl(path)}
    clips = {c["id"]: c for c in grid.read_jsonl(grid.SETS / f"{set_name}.jsonl")}
    if not clips or set(clips) - set(rows):
        return None  # not run, or not finished
    out = {}
    for cid, clip in clips.items():
        ref = grid.normalise(clip["text"], "en")
        hyp = grid.normalise(grid.final_text(system, rows[cid]), "en")
        out[cid] = (grid.edits(ref, hyp), len(ref))
    return out


def pooled(units: list[tuple[int, int]]) -> tuple[float, float, float]:
    lo, hi = grid.interval(units)
    return sum(e for e, _ in units) / sum(w for _, w in units), lo, hi


labels: dict = {}  # axes -> [(x, y, text)], placed once every line is drawn


def place_labels(gap: float) -> None:
    """Each line's end label beside its last point, nudged apart so none overlap."""
    for ax, items in labels.items():
        items.sort(key=lambda t: t[1])
        placed = []
        for _x, y, _text in items:
            placed.append(max(y, placed[-1] + gap) if placed else y)
        for (x, y, text), ty in zip(items, placed):
            ax.annotate(text, (x, y), xytext=(x + 0.25, ty), textcoords="data", va="center", fontsize=9.5,
                        color=INK, arrowprops={"arrowstyle": "-", "color": MUTED, "lw": 0.6} if ty - y > 0.5 else None)


def system_lines(ax, family: str, variants: tuple[bool, ...]) -> list[str]:
    """Each system's WER per level on one family, drawn on `ax`; returns Markdown table rows."""
    rows = []
    for system, (label, marker) in SYSTEMS.items():
        for denoised in variants:
            xs, ys, los, his = [], [], [], []
            for i, level in enumerate(LEVELS):
                cell = clip_errors(system, set_name(level, family) + (DENOISED if denoised else ""))
                if cell is None:
                    continue
                wer, lo, hi = pooled(list(cell.values()))
                xs.append(i), ys.append(wer * 100), los.append(wer * 100 - lo * 100), his.append(hi * 100 - wer * 100)
            if not xs:
                continue
            ax.errorbar(xs, ys, yerr=[los, his], color=INK, lw=1.6, ls="--" if denoised else "-",
                        marker=marker, ms=8, mfc="white" if denoised else INK, mec=INK, capsize=3,
                        alpha=0.75 if denoised else 1)
            name = f"{label}{' + denoiser' if denoised else ''}"
            labels.setdefault(ax, []).append((xs[-1], ys[-1], f"{name}  {ys[-1]:.1f}%"))
            rows.append(f"| {name} | " + " | ".join(
                f"{ys[xs.index(i)]:.1f}%" if i in xs else "–" for i in range(len(LEVELS))) + " |")
    return rows


def main() -> None:
    noise_of = {family: {c["id"]: (c.get("noise") or "").split(":")[0]
                         for c in grid.read_jsonl(grid.SETS / f"{set_name('0', family)}.jsonl")}
                for family in ("transit", "tube")}
    # one y scale, so the panels compare at a glance
    fig, (ax, tx, bx) = plt.subplots(1, 3, figsize=(22, 6.8), dpi=200, sharey=True,
                                     gridspec_kw={"width_ratios": [1.3, 1.1, 1]})
    header = ["| System | " + " | ".join(f"{s} dB" if s != "clean" else s for s in LEVELS) + " |",
              "|---|" + "--:|" * len(LEVELS)]
    tables = {"DEMAND transit and street noise": header + system_lines(ax, "transit", (False, True)),
              "London Underground recordings": header + system_lines(tx, "tube", (False,))}
    # right: the default model per kind of noise
    for (family, kind), (label, marker, style) in KINDS.items():
        xs, ys = [], []
        for i, level in enumerate(LEVELS[1:], 1):
            cell = clip_errors(DEFAULT, set_name(level, family))
            if cell is None:
                continue
            units = [v for cid, v in cell.items() if noise_of[family].get(cid) == kind]
            if units:
                xs.append(i), ys.append(pooled(units)[0] * 100)
        if xs:
            bx.plot(xs, ys, color=INK, lw=1.5, ls=style, marker=marker, ms=8, mfc="white" if family == "tube" else INK)
            labels.setdefault(bx, []).append((xs[-1], ys[-1], f"{label}  {ys[-1]:.1f}%"))
    place_labels(gap=1.9)
    for a, title in ((ax, "DEMAND transit and street noise, every system"),
                     (tx, "Real London Underground recordings, every system"),
                     (bx, "Parakeet v3 (default) by kind of noise, raw audio")):
        a.set_xticks(range(len(LEVELS)), [s if s == "clean" else f"{s} dB" for s in LEVELS])
        a.set_xlim(-0.3, len(LEVELS) + 1.6)
        a.set_xlabel("speech louder than the noise by (dB) → louder noise to the right", color=MUTED)
        a.set_ylabel("word error rate (%)", color=INK)
        a.tick_params(labelleft=True)
        a.set_ylim(bottom=0)
        a.grid(axis="y", color=GRID)
        a.spines[["top", "right"]].set_visible(False)
        a.set_title(title, loc="left", fontsize=11, color=INK)
    ax.text(0.0, -0.17, "filled marker, solid line: raw audio · hollow marker, dashed line: after DeepFilterNet 3 · "
            "bars: 95% interval from resampling clips", transform=ax.transAxes, fontsize=9, color=MUTED)
    tx.text(0.0, -0.17, "12 Freesound recordings (CC0 / CC BY): 8 on board, 4 on platforms · same 150 clips · "
            "bars: 95% interval", transform=tx.transAxes, fontsize=9, color=MUTED)
    bx.text(0.0, -0.17, "solid, filled: DEMAND, 37–38 clips each · dotted, hollow: Tube, 75 clips each",
            transform=bx.transAxes, fontsize=9, color=MUTED)
    fig.suptitle("Word error rate as noise gets louder: 150 LibriSpeech clips mixed with recorded noise",
                 x=0.01, ha="left", fontsize=13, color=INK)
    fig.tight_layout()
    out = grid.GRID / f"{date.today().isoformat()}-transit.png"
    fig.savefig(out, facecolor="white")
    for title, rows in tables.items():
        print(f"\n{title}\n\n" + "\n".join(rows))
    print(f"\n-> {out}")


if __name__ == "__main__":
    main()
