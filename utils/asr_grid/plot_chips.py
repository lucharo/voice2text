"""Chart for the docs' engines page: Neural Engine against GPU, for speech and for cleanup.

    python3 utils/asr_grid/plot_chips.py     # -> docs/public/images/chips-{light,dark}.svg

Recorded numbers only, both pairs from an M4 Pro:
- speech, Parakeet v3, median wait over 450 clips, 15 Oct 2026: 0.054 s through Core ML on the Neural Engine
  against 0.091 s for MLX 8-bit on the GPU (internal/faq-evidence.md, "Does v2t use the Neural Engine?", #56)
- cleanup, Qwen2.5 0.5B at 4 bits with one 805-token prompt, median over 30 transcripts, 13 Dec 2026: 775.63 ms
  through Core ML on the Neural Engine (context 1024, prompt state kept) against 112.26 ms for MLX on the GPU
  with drafting off (#92, "Full Core ML lever sweep", table 4A)

The two pairs are different runs, so each panel has its own scale. The site has its own light and dark
button, which an SVG in an <img> cannot follow, hence one file for each. Hatching marks the GPU, so
colour carries nothing. Text is sized to be read at phone width.
"""

from pathlib import Path

OUT = Path(__file__).parents[2] / "docs/public/images"
PANELS = (
    ("Speech: the Neural Engine is quicker", (("Neural Engine", 54), ("GPU", 91))),
    ("Cleanup: the GPU is quicker", (("Neural Engine", 776), ("GPU", 112))),
)
THEMES = {
    "light": {"ink": "#19191c", "text": "#44444b", "bar": "#44444b", "bg": "#ffffff"},
    "dark": {"ink": "#f1f1f2", "text": "#c2c2c7", "bar": "#c2c2c7", "bg": "#0e0e0f"},
}
W, LEFT, BAR_MAX = 360, 108, 178  # the longest bar leaves room for its label
TOP, PANEL, ROW, BAR = 20, 118, 38, 26


def draw(c: dict[str, str]) -> str:
    height = TOP + PANEL * len(PANELS) - 16
    out = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {height}" width="{W * 1.4:.0f}" '
        f'height="{height * 1.4:.0f}" font-family="system-ui,-apple-system,Segoe UI,sans-serif">',
        '<defs><pattern id="hatch" width="7" height="7" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">'
        f'<rect width="7" height="7" fill="{c["bg"]}"/><rect width="2.5" height="7" fill="{c["bar"]}"/></pattern></defs>',
        f'<rect width="{W}" height="{height}" fill="{c["bg"]}"/>',
    ]
    for i, (title, bars) in enumerate(PANELS):
        top = TOP + i * PANEL
        out.append(f'<text x="0" y="{top}" font-size="15" font-weight="600" fill="{c["ink"]}">{title}</text>')
        longest = max(ms for _, ms in bars)
        for j, (chip, ms) in enumerate(bars):
            y, width = top + 14 + j * ROW, ms / longest * BAR_MAX
            middle = y + BAR / 2 + 5
            fill = "url(#hatch)" if chip == "GPU" else c["bar"]
            out.append(f'<text x="0" y="{middle}" font-size="14" fill="{c["text"]}">{chip}</text>')
            out.append(
                f'<rect x="{LEFT}" y="{y}" width="{width:.1f}" height="{BAR}" fill="{fill}" '
                f'stroke="{c["bar"]}" stroke-width="1.5"/>'
            )
            out.append(
                f'<text x="{LEFT + width + 8:.1f}" y="{middle}" font-size="14" font-weight="600" '
                f'fill="{c["ink"]}">{ms} ms</text>'
            )
    return "\n".join([*out, "</svg>"]) + "\n"


for name, colours in THEMES.items():
    (OUT / f"chips-{name}.svg").write_text(draw(colours))
