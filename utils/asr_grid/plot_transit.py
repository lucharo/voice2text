# /// script
# requires-python = ">=3.11"
# dependencies = ["matplotlib", "numpy", "kaldialign>=0.12", "num2words", "regex"]
# ///
"""WER against signal-to-noise ratio on the transit-noise sets (#279), as a chart and a table.

    uv run --script utils/asr_grid/plot_transit.py    # -> ~/.v2t/eval/grid/<date>-transit.png

Left: every system on the 150 clips at each SNR, raw audio (filled markers, solid lines) and
after DeepFilterNet 3 (hollow markers, dashed lines), with 95% intervals from resampling clips.
Right: the default model (Parakeet v3) per noise recording. Scored with the grid's own
normaliser and alignment, on the clips every drawn system finished at that SNR. Prints the
Markdown table the README carries.
"""

from __future__ import annotations

import sys
from datetime import date
from pathlib import Path

import matplotlib.pyplot as plt

sys.path.insert(0, str(Path(__file__).parent))
import grid  # noqa: E402

SNRS = [("clean", "transit-clean"), ("20", "transit-20db"), ("10", "transit-10db"),
        ("5", "transit-5db"), ("0", "transit-0db"), ("-5", "transit-minus5db"),
        ("-10", "transit-minus10db")]
DENOISED = "-dfn"
# system -> (label, marker); drawn in this order, smallest model first
SYSTEMS = {
    "cohere-transcribe-2-nano": ("Cohere Transcribe 2 Nano", "s"),
    "parakeet-v3-coreml": ("Parakeet v3, Core ML (default)", "o"),
    "bark-3.0-pro": ("Bark 3.0 Pro", "^"),
}
DEFAULT = "parakeet-v3-coreml"
KINDS = {"metro": ("inside a metro train", "o"), "station": ("metro station", "s"),
         "traffic": ("street traffic", "^"), "bus": ("inside a bus", "D")}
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


def main() -> None:
    noise_of = {c["id"]: c.get("noise") for c in grid.read_jsonl(grid.SETS / "transit-0db.jsonl")}
    fig, (ax, bx) = plt.subplots(1, 2, figsize=(15, 6.4), dpi=200, gridspec_kw={"width_ratios": [1.35, 1]})
    table = ["| System | " + " | ".join(f"{s} dB" if s != "clean" else s for s, _ in SNRS) + " |",
             "|---|" + "--:|" * len(SNRS)]
    for system, (label, marker) in SYSTEMS.items():
        for denoised in (False, True):
            xs, ys, los, his = [], [], [], []
            for i, (_, name) in enumerate(SNRS):
                cell = clip_errors(system, name + (DENOISED if denoised else ""))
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
            ax.annotate(f"{name}  {ys[-1]:.1f}%", (xs[-1], ys[-1]), xytext=(10, 0), textcoords="offset points",
                        va="center", fontsize=9.5, color=INK)
            table.append(f"| {name} | " + " | ".join(
                f"{ys[xs.index(i)]:.1f}%" if i in xs else "–" for i in range(len(SNRS))) + " |")
    # right: the default model per noise recording
    for kind, (label, marker) in KINDS.items():
        xs, ys = [], []
        for i, (_, name) in enumerate(SNRS[1:], 1):
            cell = clip_errors(DEFAULT, name)
            if cell is None:
                continue
            units = [v for cid, v in cell.items() if noise_of.get(cid) == kind]
            if units:
                xs.append(i), ys.append(pooled(units)[0] * 100)
        if xs:
            bx.plot(xs, ys, color=INK, lw=1.5, marker=marker, ms=8)
            bx.annotate(f"{label}  {ys[-1]:.1f}%", (xs[-1], ys[-1]), xytext=(10, 0), textcoords="offset points",
                        va="center", fontsize=9.5, color=INK)
    for a, title in ((ax, "WER by signal-to-noise ratio, 150 LibriSpeech clips mixed with transit and street noise"),
                     (bx, "Parakeet v3 (default) by noise recording, raw audio")):
        a.set_xticks(range(len(SNRS)), [s if s == "clean" else f"{s} dB" for s, _ in SNRS])
        a.set_xlim(-0.3, len(SNRS) + 0.9)
        a.set_xlabel("speech louder than the noise by (dB) → louder noise to the right", color=MUTED)
        a.set_ylabel("word error rate (%)", color=INK)
        a.set_ylim(bottom=0)
        a.grid(axis="y", color=GRID)
        a.spines[["top", "right"]].set_visible(False)
        a.set_title(title, loc="left", fontsize=11, color=INK)
    ax.text(0.0, -0.17, "filled marker, solid line: raw audio · hollow marker, dashed line: after DeepFilterNet 3 · "
            "bars: 95% interval from resampling clips", transform=ax.transAxes, fontsize=9, color=MUTED)
    bx.text(0.0, -0.17, "37–38 clips per recording (DEMAND TMETRO, PSTATION, STRAFFIC, TBUS)",
            transform=bx.transAxes, fontsize=9, color=MUTED)
    fig.tight_layout()
    out = grid.GRID / f"{date.today().isoformat()}-transit.png"
    fig.savefig(out, facecolor="white")
    print("\n".join(table))
    print(f"\n-> {out}")


if __name__ == "__main__":
    main()
