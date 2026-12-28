# /// script
# requires-python = ">=3.11"
# dependencies = [
#     "altair>=5.4",
#     "marimo",
#     "numpy; sys_platform != 'emscripten'",
#     "polars>=1.20; sys_platform != 'emscripten'",
#     "kaldialign>=0.12; sys_platform != 'emscripten'",
#     "num2words; sys_platform != 'emscripten'",
#     "regex; sys_platform != 'emscripten'",
# ]
# ///
"""Speech-to-text model intake: every model we have run in the ASR grid, on one screen.

    uvx marimo edit --sandbox utils/model_intake/intake.py
    uvx marimo run --sandbox utils/model_intake/intake.py      # read-only

Reads the grid's per-clip results under ~/.v2t/eval/grid (scored by grid.score_set,
exactly as the grid's own report scores them) and the registry in models.toml beside
this file. Scores are cached in ~/.v2t/eval/grid/.intake-cache, keyed on the results
files' sizes and mtimes, so a load after the first takes under a second.

When running in a browser (WASM export), when V2T_INTAKE_SNAPSHOT is set, or when no
local ~/.v2t/eval/grid checkout exists, it loads the portable public snapshot instead
(no personal dictations, no audio, no Python server required).
"""

import marimo

__generated_with = "0.26.1"
app = marimo.App(width="full", app_title="STT model intake")


@app.cell(hide_code=True)
def _(
    board,
    bullets,
    datetime,
    engines_page,
    gaps_note,
    GUTTER,
    html,
    INK,
    INK_2,
    LONDON,
    mo,
    overview_panels,
    overview_tiles,
    page,
    reported_page,
    rescore,
    score_meta,
    snapshot_mode,
    table_page,
    THEME_CSS,
    tile_row,
    tip,
    tradeoff_page,
    view,
    ZoneInfo,
):
    # The page: a header (title, measurement provenance, a hover help, the view and
    # optional rescore), the page tabs, then every page mounted, the inactive ones
    # hidden by visibility so a tab switch redraws nothing.
    _bullets = [
        ("WER", ("is words wrong per hundred reference words, lower is better. Short clips: the mean of "
                 "LibriSpeech clean, other and FLEURS Spanish (English-only models: the two English sets, drawn hollow).")),
    ]
    if not snapshot_mode:
        _bullets.append(
            ("Your dictations", ("have no ground truth: the number there is disagreement with the local consensus, the medoid "
                                 "of the local models' transcripts (mostly Parakeet variants). Wispr Flow is scored the same way."))
        )
    _bullets.extend([
        ("Scorer", ("Open ASR Leaderboard normalisation and compound-merging word alignment (utils/asr_grid/oasr), "
                    "matching Hugging Face's Open ASR Leaderboard.")),
        ("Datasets", ("8 public labelled sets: LibriSpeech clean, other and long; FLEURS Spanish; AMI far-field and "
                      "headset; Earnings22 original and cleaned (6 whole calls). Personal dictations and audio are excluded from the public export.")),
        ("Wait", "is the median seconds from releasing the hotkey to the final text, one M4 Pro, one model at a time."),
        ("Disk", "is the weight files the engine reads, as published."),
        ("Scope", "Mac speech-to-text models and engines only. iPhone transcription and cleanup benchmarks are separate."),
        ("Reported", "numbers come from models.toml, each with its source and the date it was read."),
    ])
    _items = "".join(f"<li><b style='color:{INK}'>{html.escape(b)}</b> {html.escape(r)}</li>" for b, r in _bullets)
    _help = (
        "<style>.si-help{position:relative;display:inline-block;outline:none}"
        ".si-help .pop{display:none;position:absolute;left:0;top:140%;z-index:60;width:440px;max-width:85vw;"
        "background:var(--si-pop);border:1px solid var(--si-border);border-radius:8px;"
        "box-shadow:0 6px 18px rgba(0,0,0,0.18);padding:10px 14px;font-size:12px;font-weight:400;line-height:1.45}"
        ".si-help:hover .pop,.si-help:focus-within .pop{display:block}"
        ".si-help .pop ul{margin:0;padding-left:16px}.si-help .pop li{margin:3px 0}</style>"
        f'<span class="si-help" tabindex="0" style="font-size:12px;color:{INK_2};cursor:help">'
        f'ⓘ How to read this<div class="pop" style="color:{INK_2}"><ul>{_items}</ul></div></span>'
    )
    if snapshot_mode:
        _from = score_meta.get("measured_from", "")
        _to = score_meta.get("measured_to", "")
        _date_span = f"{_from} to {_to}" if _from and _to and _from != _to else (_to or _from)
        _src = (
            f"Mac speech snapshot · measured {html.escape(_date_span)} · M4 Pro · "
            "8 public labelled sets · Open ASR Leaderboard scorer (iPhone & cleanup separate)"
        )
    else:
        _at = datetime.fromtimestamp(score_meta["scored_at"], ZoneInfo(LONDON)).strftime("%d %b %H:%M")
        _src = f"London time; results scored {_at}" + (" (from cache)" if score_meta["cached"] else f" in {score_meta['seconds']:.1f} s")
        if score_meta.get("incomplete"):
            _short = "; ".join(f"{s}: {', '.join(f'{k} {d}/{t}' for k, (d, t) in v.items())}" for s, v in score_meta["incomplete"].items())
            _src += f' · <span{tip(bullets("Unfinished cells shrink every row of their set to the clips all finished", _short))} style="color:var(--si-warn);cursor:help">unfinished cells</span>'

    _controls = f"{view}" if snapshot_mode else f"{view}{rescore}"
    _header = mo.Html(
        '<div style="display:flex;align-items:center;gap:14px;flex-wrap:wrap;border-bottom:1px solid var(--si-border);padding-bottom:6px">'
        f'<span style="font-size:20px;font-weight:600;color:{INK};white-space:nowrap">Mac speech-to-text model intake</span>'
        f'<span style="font-size:12px;color:{INK_2}">{_src}</span>'
        f"{_help}{gaps_note}"
        f'<div style="margin-left:auto;display:flex;align-items:center;gap:16px;flex-wrap:wrap">{_controls}</div>'
        "</div>"
    )
    _gap = f'<div style="height:{GUTTER}px"></div>'
    _overview = mo.Html(
        tile_row(overview_tiles)
        + _gap
        + board(
            "overview",
            overview_panels,
            wide=("minmax(0,1fr) minmax(0,1fr)", '"speed disk"'),
            mid=("minmax(0,1fr)", '"speed" "disk"'),
            narrow=("minmax(0,1fr)", '"speed" "disk"'),
        )
    )
    _pages = {
        "Overview": _overview, "Size × speed × accuracy": tradeoff_page, "Reported vs ours": reported_page,
        "Engines": engines_page, "Table": table_page,
    }
    _body = mo.Html(
        "<style>.si-pages{position:relative}"
        ".si-page.si-off{position:absolute;left:0;right:0;top:0;height:0;overflow:hidden;visibility:hidden;pointer-events:none}</style>"
        '<div class="si-pages">'
        + "".join(f'<div class="si-page{"" if name == page.value else " si-off"}">{body}</div>' for name, body in _pages.items())
        + "</div>"
    )
    mo.vstack([mo.Html(THEME_CSS), _header, page, _body], gap=0.6)
    return


@app.cell(hide_code=True)
def _():
    import base64
    import gzip
    import hashlib
    import html
    import json
    import math
    import os
    import statistics
    import sys
    import textwrap
    import time
    import tomllib
    from datetime import datetime
    from pathlib import Path
    from zoneinfo import ZoneInfo

    import altair as alt
    import marimo as mo

    return (
        Path,
        ZoneInfo,
        alt,
        base64,
        datetime,
        gzip,
        hashlib,
        html,
        json,
        math,
        mo,
        os,
        statistics,
        sys,
        textwrap,
        time,
        tomllib,
    )


@app.cell(hide_code=True)
def _(Path, base64, gzip, json, mo, os, sys, tomllib):
    # Populated in a staging copy by export_intake.py when building the single-file WASM export;
    # empty in the source notebook so local runs use ~/.v2t/eval/grid (or snapshot.json beside it).
    _BUNDLED_SNAPSHOT_GZ = ""

    CHUNKED = "+chunked"
    LONDON = "Europe/London"
    SHORT = ("ls-clean", "ls-other", "fleurs-es")
    NOISY = ("ami-sdm", "earnings22")  # utils/asr_grid/fetch_noisy.py
    ALL_VIEWS = {
        "Short English clips (LibriSpeech clean + other)": "short-en",
        "Short clips, labelled (mean of 3 sets)": "short",
        "Noisy clips, labelled (mean of AMI far-field and Earnings22)": "noisy",
        "AMI far-field (meetings on a room mic)": "ami-sdm",
        "AMI headset (the leaderboard's AMI-Cleaned)": "ami-ihm",
        "Earnings22 (phone-quality calls, original transcripts)": "earnings22",
        "Earnings22 cleaned (the leaderboard's, 6 whole calls)": "earnings22-aa",
        "LibriSpeech clean": "ls-clean",
        "LibriSpeech other": "ls-other",
        "FLEURS Spanish": "fleurs-es",
        "LibriSpeech long (2 to 12 min)": "ls-long",
        "Your dictations (agreement, not truth)": "wispr",
    }
    ENGINES = {
        "parakeet-mlx": "parakeet-mlx",
        "mlx-audio": "mlx-audio",
        "mlx-whisper": "mlx-whisper",
        "coreml": "Core ML",
        "fluidaudio": "FluidAudio (Core ML)",
        "fermion": "Fermion",
        "transformers": "transformers (PyTorch)",
        "nemo": "NeMo (CPU)",
        "cloud": "Cloud",
    }
    SHAPES = ["circle", "square", "diamond", "triangle-up", "cross", "triangle-down"]
    # v2t status: what it ships, what you can opt into, the rest. Palette blue, orange and a
    # neutral grey, never a red-green pair; the shape carries the engine.
    # A cloud reference (Wispr Flow) is aqua, the third slot of the same validated palette.
    STATUS = ["v2t default", "v2t opt-in", "not in v2t", "cloud reference"]
    STATUS_COLORS = ["#eb6834", "#2a78d6", "#898781", "#1baf7a"]

    _here = Path(mo.notebook_dir()) if mo.notebook_dir() is not None else Path(".")
    _env_snap = os.environ.get("V2T_INTAKE_SNAPSHOT", "").strip()
    _local_grid = Path.home() / ".v2t/eval/grid/results" if sys.platform != "emscripten" else Path("/nonexistent")
    _use_snapshot = bool(_BUNDLED_SNAPSHOT_GZ) or sys.platform == "emscripten" or bool(_env_snap) or not _local_grid.is_dir()

    snapshot_data = None
    grid = None
    if _use_snapshot:
        if _BUNDLED_SNAPSHOT_GZ:
            snapshot_data = json.loads(gzip.decompress(base64.b64decode(_BUNDLED_SNAPSHOT_GZ)).decode("utf-8"))
        elif _env_snap and _env_snap not in ("1", "true", "yes"):
            snapshot_data = json.loads(Path(_env_snap).read_text(encoding="utf-8"))
        else:
            snapshot_data = json.loads((_here / "snapshot.json").read_text(encoding="utf-8"))
        MODELS = snapshot_data["models"]
        SYSTEMS = snapshot_data["systems"]
        SOURCES = snapshot_data["sources"]
        ENGLISH_ONLY = set(snapshot_data.get("english_only", []))
        snapshot_mode = True
    else:
        _repo = _here.parents[1]
        _asr_grid = str(_repo / "utils" / "asr_grid")
        if _asr_grid not in sys.path:
            sys.path.insert(0, _asr_grid)
        import grid as _grid_mod

        grid = _grid_mod
        _reg = tomllib.loads((_here / "models.toml").read_text(encoding="utf-8"))
        MODELS, SYSTEMS, SOURCES = _reg["models"], _reg["systems"], _reg["sources"]
        ENGLISH_ONLY = set(grid.ENGLISH_ONLY)
        snapshot_mode = False

    # Expose only views whose underlying datasets exist in this mode (public snapshots omit wispr).
    if snapshot_mode:
        _avail_sets = {r["set"] for r in snapshot_data["rows"]}
        VIEWS = {
            label: key
            for label, key in ALL_VIEWS.items()
            if (key == "short-en" and {"ls-clean", "ls-other"} <= _avail_sets)
            or (key == "short" and set(SHORT) <= _avail_sets)
            or (key == "noisy" and set(NOISY) <= _avail_sets)
            or key in _avail_sets
        }
    else:
        VIEWS = dict(ALL_VIEWS)


    def status_of(system):
        if SYSTEMS[system]["engine"] == "cloud":
            return STATUS[3]
        return {"default": STATUS[0], "opt-in": STATUS[1]}.get(SYSTEMS[system].get("v2t"), STATUS[2])

    return (
        CHUNKED,
        ENGINES,
        ENGLISH_ONLY,
        LONDON,
        MODELS,
        NOISY,
        SHAPES,
        SHORT,
        SOURCES,
        STATUS,
        STATUS_COLORS,
        SYSTEMS,
        VIEWS,
        grid,
        snapshot_data,
        snapshot_mode,
        status_of,
    )


@app.cell(hide_code=True)
def _(html, mo, textwrap):
    # Page colours are CSS variables so cards and text follow marimo's light or dark theme.
    INK = "var(--si-ink)"
    INK_2 = "var(--si-ink-2)"
    THEME_CSS = (
        "<style>:root{--si-ink:#0b0b0b;--si-ink-2:#52514e;--si-track:#f0efec;--si-card:#fcfcfb;--si-pop:#fff;"
        "--si-border:rgba(11,11,11,0.10);--si-warn:#d03b3b}"
        "body.dark,body.dark-theme{--si-ink:var(--foreground);--si-ink-2:var(--muted-foreground);--si-track:#3b403e;"
        "--si-card:var(--card);--si-pop:var(--popover);--si-border:var(--border);--si-warn:#ff7b72}"
        "@media (pointer:coarse){select,input,textarea{font-size:16px!important}}</style>"
    )
    # One grey for marks we colour ourselves, readable on light and dark cards.
    CHART_REF = "#82817c"
    GUTTER = 16
    CARD = (
        "border:1px solid var(--si-border);border-radius:8px;background:var(--si-card);"
        "padding:10px 12px 6px;min-width:0;box-sizing:border-box"
    )


    def tip(note):
        """A hover: a lead line, then "• " facts, each wrapped on its own."""
        if not note:
            return ""
        lines = [textwrap.fill(line, 64, subsequent_indent="  ") for line in note.split("\n")]
        return f' data-tooltip="{html.escape(chr(10).join(lines), quote=True)}"'


    def bullets(lead, *facts):
        return "\n".join([lead, *(f"• {f}" for f in facts if f)])


    def tile(value, label, caption="", note="", visual=""):
        """A compact stat tile, about 85 px: label, value, a small visual, one caption line."""
        visual = visual or '<div style="height:10px"></div>'
        return (
            f'<div{tip(note)} style="{CARD};padding:7px 10px;cursor:{"help" if note else "default"}">'
            f'<div style="font-size:11px;color:{INK_2};white-space:nowrap;overflow:hidden;text-overflow:ellipsis">{html.escape(label)}</div>'
            f'<div style="font-size:20px;font-weight:700;color:{INK};line-height:1.25;white-space:nowrap">{html.escape(value)}</div>'
            f"{visual}"
            f'<div style="font-size:11px;color:{INK_2};white-space:nowrap;overflow:hidden;text-overflow:ellipsis">{html.escape(caption)}</div></div>'
        )


    def share_bar(frac, color):
        frac = max(0.0, min(1.0, frac))
        return (
            f'<div style="height:6px;border-radius:3px;background:var(--si-track);margin:3px 0 2px;overflow:hidden">'
            f'<div style="width:{100 * frac:.1f}%;height:100%;background:{color}"></div></div>'
        )


    def tile_row(tiles):
        """Tiles filling whole rows: four go 4, 2 x 2 or 1 x 4 as the pane narrows."""
        n = len(tiles)
        def basis(cols: int) -> str:
            return f"calc({100 / cols:.4f}% - {GUTTER * (cols - 1) / cols:.1f}px)"

        items = "".join(f'<div class="t" style="display:flex;min-width:0">{tl}</div>' for tl in tiles)
        return (
            f"<style>.si-tiles{n}{{container-type:inline-size}}"
            f".si-tiles{n}>.r{{display:flex;flex-wrap:wrap;gap:{GUTTER}px}}"
            f".si-tiles{n}>.r>.t{{flex:1 1 {basis(n)}}}.si-tiles{n}>.r>.t>div{{flex:1}}"
            f"@container (max-width:{190 * n}px){{.si-tiles{n}>.r>.t{{flex-basis:{basis(2)}}}}}"
            f"@container (max-width:420px){{.si-tiles{n}>.r>.t{{flex-basis:100%}}}}</style>"
            f'<div class="si-tiles{n}"><div class="r">{items}</div></div>'
        )


    def board(name, cells, wide, mid, narrow):
        """Cards on one CSS grid: (columns, areas) above 1,000 px, 640 to 1,000 px, and below."""
        def css(cols, areas):
            return f"grid-template-columns:{cols};grid-template-areas:{areas};"
        items = "".join(f'<div style="grid-area:{a};min-width:0;display:flex">{h}</div>' for a, h in cells.items())
        return (
            f"<style>.si-{name}{{container-type:inline-size}}"
            f".si-{name}>.g{{display:grid;gap:{GUTTER}px;{css(*wide)}}}"
            f"@container (max-width:1000px){{.si-{name}>.g{{{css(*mid)}}}}}"
            f"@container (max-width:640px){{.si-{name}>.g{{{css(*narrow)}}}}}</style>"
            f'<div class="si-{name}"><div class="g">{items}</div></div>'
        )


    def chart_ui(chart, height):
        """A chart filling its card: width from the card, no padding, no legend, no action menu."""
        return mo.ui.altair_chart(
            chart.properties(
                width="container", height=height, background="transparent",
                autosize={"type": "fit", "contains": "padding"},
                padding={"left": 0, "top": 4, "bottom": 0, "right": 0},
                usermeta={"embedOptions": {"actions": False}},
            ).configure_view(strokeWidth=0),
            chart_selection=False, legend_selection=False,
        )


    def panel(title, note, body, subtitle="", legend="", footer=""):
        """A card: title (caveats behind the i), an optional subtitle and legend row, the body."""
        sub = f'<div style="font-size:11px;color:{INK_2};line-height:1.3">{html.escape(subtitle)}</div>' if subtitle else ""
        return (
            f'<div style="{CARD};flex:1;display:flex;flex-direction:column">'
            f'<div style="font-size:13px;font-weight:600;color:{INK};line-height:1.3">{html.escape(title)} '
            f'<span{tip(note)} style="color:{INK_2};font-weight:400;cursor:help">ⓘ</span></div>'
            f'{sub}{legend}<div style="min-width:0;width:100%;margin-top:auto">{body}</div>{footer}</div>'
        )


    def legend_row(items):
        """One row of legend keys: (svg swatch, name)."""
        parts = "".join(
            f'<span style="display:inline-flex;align-items:center;gap:5px;white-space:nowrap">{sw}'
            f'<span style="color:{INK_2}">{html.escape(name)}</span></span>'
            for sw, name in items
        )
        return f'<div style="display:flex;flex-wrap:wrap;align-items:center;gap:4px 14px;font-size:11px;margin:3px 0 4px">{parts}</div>'


    def dot(color, hollow=False, shape="circle"):
        style = f"fill:{'none' if hollow else color};stroke:{color}"
        if shape == "square":
            mark = f'<rect x="2" y="2" width="8" height="8" style="{style}" stroke-width="1.6"/>'
        elif shape == "diamond":
            mark = f'<polygon points="6,1 11,6 6,11 1,6" style="{style}" stroke-width="1.6"/>'
        elif shape == "triangle-up":
            mark = f'<polygon points="6,1 11,11 1,11" style="{style}" stroke-width="1.6"/>'
        elif shape == "triangle-down":
            mark = f'<polygon points="1,1 11,1 6,11" style="{style}" stroke-width="1.6"/>'
        elif shape == "cross":
            mark = f'<path d="M4 1h4v3h3v4h-3v3h-4v-3h-3v-4h3z" style="{style}" stroke-width="1.2"/>'
        else:
            mark = f'<circle cx="6" cy="6" r="4.5" style="{style}" stroke-width="1.6"/>'
        return f'<svg width="12" height="12" style="flex:none">{mark}</svg>'


    def dash_line(color):
        return (
            f'<svg width="16" height="10" style="flex:none"><line x1="0" y1="5" x2="16" y2="5" style="stroke:{color}" '
            'stroke-width="1.5" stroke-dasharray="4 3"/></svg>'
        )


    return (
        CHART_REF,
        GUTTER,
        INK,
        INK_2,
        THEME_CSS,
        board,
        bullets,
        chart_ui,
        dash_line,
        dot,
        legend_row,
        panel,
        share_bar,
        tile,
        tile_row,
        tip,
    )


@app.cell(hide_code=True)
def _(VIEWS, mo):
    # Controls live in their own cell, so the cells that read them re-run when they change.
    _default_label = next(iter(VIEWS))
    view = mo.ui.dropdown(options=VIEWS, value=_default_label, label="Clips")
    rescore = mo.ui.button(label="re-read results", value=0, on_click=lambda v: (v or 0) + 1)
    # Tabs with empty panels as the page selector only; every page stays mounted (see the top cell).
    page = mo.ui.tabs({"Overview": "", "Size × speed × accuracy": "", "Reported vs ours": "", "Engines": "", "Table": ""})
    return page, rescore, view


@app.cell(hide_code=True)
def _(Path, grid, hashlib, json, rescore, snapshot_data, snapshot_mode, time):
    # Scores for every finished cell of every set as a plain list of dicts, so the rest of
    # the notebook runs identically in local Python and in browser WASM (no polars needed
    # outside the local parquet cache).
    if snapshot_mode:
        scores = list(snapshot_data["rows"])
        score_meta = {**snapshot_data["meta"], "cached": True}
    else:
        import fcntl as _fcntl
        import polars as _pl

        _ = rescore.value  # the button re-checks the key
        _cache = grid.private_dir(grid.GRID / ".intake-cache")
        _files = (
            sorted(grid.RESULTS.glob("*/*.jsonl")) + sorted(grid.SETS.glob("*.jsonl"))
            + [p for p in (grid.WISPR / "results.jsonl",) if p.exists()] + [Path(grid.__file__)]
            + sorted((Path(grid.__file__).parent / "oasr").glob("*.py"))
            + sorted((grid.EVAL / "labelled").glob("*/parents.tsv"))
        )
        _key = hashlib.sha256(
            "\n".join(f"{p}:{p.stat().st_size}:{p.stat().st_mtime_ns}" for p in _files).encode()
        ).hexdigest()[:16]
        _meta_path, _data_path = _cache / "meta.json", _cache / "scores.parquet"
        _schema = {
            "set": _pl.Utf8, "system": _pl.Utf8, "base": _pl.Utf8, "chunked": _pl.Boolean, "mode": _pl.Utf8,
            "n": _pl.Int64, "wer": _pl.Float64, "wait_p50": _pl.Float64, "wait_p90": _pl.Float64,
            "rtf": _pl.Float64, "peak_gb": _pl.Float64, "waits": _pl.List(_pl.Float64),
        }

        # one notebook scores at a time: scores and their key are read and written as a pair
        with open(_cache / ".lock", "w") as _lock:
            _fcntl.flock(_lock, _fcntl.LOCK_EX)
            _old = json.loads(_meta_path.read_text()) if _meta_path.exists() else {}
            if _old.get("key") == _key and _data_path.exists():
                scores = _pl.read_parquet(_data_path).to_dicts()
                score_meta = {**_old, "cached": True}
            else:
                _t0 = time.time()
                _rows, _incomplete = [], {}
                _prev_by_set = {}
                if _data_path.exists():
                    for _pr in _pl.read_parquet(_data_path).to_dicts():
                        _prev_by_set.setdefault(_pr["set"], []).append(_pr)
                for _set in sorted(p.stem for p in grid.SETS.glob("*.jsonl")):
                    if _set == "smoke":
                        continue
                    try:
                        _set_rows = grid.score_set(_set) + (grid.score_wispr_flow() if _set == "wispr" else [])
                    except SystemExit:
                        # If external reference transcripts (e.g. earnings22-aa parents.tsv) were
                        # offloaded after the last score, keep the previously cached rows for that set.
                        if _set in _prev_by_set:
                            _rows.extend(_prev_by_set[_set])
                            continue
                        raise
                    if _short := grid.incomplete_cells(_set):
                        _incomplete[_set] = _short
                    for _r in _set_rows:
                        _rows.append({
                            "set": _set, "system": _r["system"], "base": _r["system"].removesuffix(grid.CHUNKED),
                            "chunked": _r["system"].endswith(grid.CHUNKED), "mode": _r["mode"], "n": _r["n"],
                            "wer": 100 * _r["wer"], "wait_p50": _r["wait_p50"], "wait_p90": _r["wait_p90"],
                            "rtf": _r["rtf"], "peak_gb": _r["peak_gb"], "waits": [float(w) for w in _r["waits"]],
                        })
                _df = _pl.DataFrame(_rows, schema=_schema)
                score_meta = {"key": _key, "scored_at": time.time(), "seconds": time.time() - _t0, "incomplete": _incomplete}
                _tmp = _cache / ".scores.parquet.tmp"
                _df.write_parquet(_tmp)
                _tmp.replace(_data_path)
                _tmp = _cache / ".meta.json.tmp"
                _tmp.write_text(json.dumps(score_meta))
                _tmp.replace(_meta_path)
                scores = _rows
                score_meta = {**score_meta, "cached": False}
    return score_meta, scores


@app.cell(hide_code=True)
def _(ENGINES, MODELS, SYSTEMS, bullets, grid, scores, snapshot_mode, tip):
    # Intake gaps: grid systems with no registry entry draw nowhere, registry systems that
    # never ran draw nowhere either; both are listed in the header in local mode so neither
    # goes unnoticed.
    if snapshot_mode:
        gaps_note = ""
    else:
        _ran = {r["base"] for r in scores}
        _no_entry = sorted(_ran - set(SYSTEMS))
        _never_ran = sorted(set(SYSTEMS) - _ran)
        _bad = sorted(s for s, v in SYSTEMS.items() if v["model"] not in MODELS or v["engine"] not in ENGINES)
        _not_in_grid = sorted(set(SYSTEMS) - set(grid.SYSTEMS) - set(grid.WISPR_FLOW))
        _facts = []
        if _no_entry:
            _facts.append(f"ran in the grid, no models.toml entry (not drawn): {', '.join(_no_entry)}")
        if _never_ran:
            _facts.append(f"in models.toml, no finished grid cell: {', '.join(_never_ran)}")
        if _not_in_grid:
            _facts.append(f"in models.toml, not in grid.py's SYSTEMS: {', '.join(_not_in_grid)}")
        if _bad:
            _facts.append(f"unknown model or engine: {', '.join(_bad)}")
        gaps_note = (
            f'<span{tip(bullets("Registry and grid disagree", *_facts))} style="font-size:12px;color:var(--si-warn);cursor:help">'
            f"{len(_facts)} intake gap{'s' if len(_facts) != 1 else ''}</span>"
            if _facts else ""
        )
    return (gaps_note,)


@app.cell(hide_code=True)
def _(
    ENGINES,
    ENGLISH_ONLY,
    MODELS,
    NOISY,
    scores,
    SHORT,
    statistics,
    status_of,
    SYSTEMS,
    view,
):
    # The selected view as one dict per system: WER, wait, disk and its registry facts. The
    # short-clip view pools the three labelled sets like plot_pareto.py: the mean of the sets'
    # WERs, the median wait over all their clips; an English-only model needs only the two
    # English sets and is flagged hollow, since its mean covers different clips.
    _key = view.value
    _known = [r for r in scores if r["base"] in SYSTEMS]
    _base_rows = []
    if _key in ("short", "short-en", "noisy"):
        _group = set({"short": SHORT, "short-en": SHORT[:2], "noisy": NOISY}[_key])
        _by_sys = {}
        for _r in _known:
            if not _r["chunked"] and _r["set"] in _group:
                _by_sys.setdefault(_r["base"], []).append(_r)
        for _sys in sorted(_by_sys):
            _cells = _by_sys[_sys]
            _en = _key == "short" and _sys in ENGLISH_ONLY  # every other group is all English
            if len(_cells) < (2 if _en else len(_group)):
                continue
            _peaks = [c["peak_gb"] for c in _cells if c["peak_gb"] is not None]
            _waits = [w for c in _cells for w in c["waits"]]
            _base_rows.append({
                "system": _sys, "base": _sys, "chunked": False,
                "wer": sum(c["wer"] for c in _cells) / len(_cells),
                "wait_p50": statistics.median(_waits) if _waits else None,
                "rtf": sum(c["rtf"] for c in _cells) / len(_cells),
                "peak_gb": max(_peaks) if _peaks else None,
                "sets": len(_cells), "hollow": _en,
            })
    else:
        for _r in _known:
            if _r["set"] == _key:
                _base_rows.append({
                    "system": _r["system"], "base": _r["base"], "chunked": _r["chunked"],
                    "wer": _r["wer"], "wait_p50": _r["wait_p50"], "rtf": _r["rtf"], "peak_gb": _r["peak_gb"],
                    "sets": 1, "hollow": False,
                })


    def _label(system, chunked):
        s = SYSTEMS[system]
        m = MODELS[s["model"]]
        twins = [k for k, v in SYSTEMS.items() if v["model"] == s["model"]]
        out = m["label"]
        if len(twins) > 1:
            out += f" ({ENGINES[s['engine']]}, {s['precision']})"
        return out + (" in 30 s pieces" if chunked else "")


    def _short(system, chunked):
        # the chart label: the model's short name, plus what tells its twins apart
        s = SYSTEMS[system]
        twins = [v for v in SYSTEMS.values() if v["model"] == s["model"]]
        out = MODELS[s["model"]].get("short", MODELS[s["model"]]["label"])
        if len(twins) > 1:
            engines_differ = len({v["engine"] for v in twins}) > 1
            same_engine = [v for v in twins if v["engine"] == s["engine"]]
            if engines_differ and len(same_engine) > 1:
                out += f" · {ENGINES[s['engine']]} {s['precision']}"
            else:
                out += f" · {ENGINES[s['engine']] if engines_differ else s['precision']}"
        return out + (" · pieces" if chunked else "")


    view_frame = sorted(
        [
            {
                **r,
                "label": _label(r["base"], r["chunked"]),
                "short": _short(r["base"], r["chunked"]),
                "model": SYSTEMS[r["base"]]["model"],
                "model_label": MODELS[SYSTEMS[r["base"]]["model"]]["label"],
                "engine": ENGINES[SYSTEMS[r["base"]]["engine"]],
                "precision": SYSTEMS[r["base"]]["precision"],
                "disk_gb": SYSTEMS[r["base"]].get("disk_gb"),
                "params_b": MODELS[SYSTEMS[r["base"]]["model"]].get("params_b"),
                "licence": MODELS[SYSTEMS[r["base"]]["model"]]["licence"],
                "creator": MODELS[SYSTEMS[r["base"]]["model"]]["creator"],
                "status": status_of(r["base"]),
                "note": SYSTEMS[r["base"]].get("note", ""),
            }
            for r in _base_rows
        ],
        key=lambda r: (r["wer"], r["system"]),
    )
    return (view_frame,)


@app.cell(hide_code=True)
def _():
    def pareto(rows, x):
        """The lower-left front on (x, wer) over the comparable (filled) points."""
        best, keep = float("inf"), []
        for r in sorted((r for r in rows if not r["hollow"]), key=lambda r: (r[x], r["wer"])):
            if r["wer"] < best:
                keep.append(r["system"])
                best = r["wer"]
        return keep

    return (pareto,)


@app.cell(hide_code=True)
def _(
    alt,
    bullets,
    CHART_REF,
    chart_ui,
    dash_line,
    dot,
    legend_row,
    math,
    mo,
    panel,
    pareto,
    SHAPES,
    share_bar,
    STATUS,
    STATUS_COLORS,
    tile,
    view,
    view_frame,
    VIEWS,
):
    # Overview: four tiles and the two trade-offs, WER against the wait and against disk.
    # On long clips a system can run whole or in 30 s pieces; the charts keep its better run.
    _seen_bases = set()
    _f = []
    for _r in view_frame:
        if _r["base"] not in _seen_bases:
            _seen_bases.add(_r["base"])
            _f.append({**_r, "rank": len(_f) + 1})
    _view_name = next(k for k, v in VIEWS.items() if v == view.value)
    _ylabel = "disagreement with the local consensus (%)" if view.value == "wispr" else "WER (%), lower is better"

    # Artificial Analysis-style trade-off charts: better is up and left, every point
    # directly labelled, engine carried by shape as well as creator colour (accessible
    # without colour), labels placed by greedy search, and the better-than-median quadrant shaded.
    _creators = sorted({r["creator"] for r in _f})
    _engines_used = sorted({r["engine"] for r in _f})
    _palette = ["#2a78d6", "#eb6834", "#1baf7a", "#8c5bd6", "#d6486e", "#c08a00", "#3aa6b9", "#6f6e69", "#a0522d"]
    _creator_color = {c: _palette[i % len(_palette)] for i, c in enumerate(_creators)}
    _engine_shape = {e: SHAPES[i % len(SHAPES)] for i, e in enumerate(_engines_used)}
    _H = 380  # plot height in px; widths assume ~560 px for label boxes


    def _place(us, vs, texts, order, w_px=520, h_px=_H - 50):
        """Greedy label placement in plot-unit space (0..1 both ways, v up).

        For each point, in `order`, try eight spots around it and keep the one that
        overlaps placed labels and all points least and stays inside the plot."""
        cw, lh = 6.2 / w_px, 14 / h_px  # one character's width, one line's height
        pr_u, pr_v = 7 / w_px, 7 / h_px  # a point's radius
        placed, out = [], [None] * len(us)
        cands = [(1, 0, "left"), (-1, 0, "right"), (0, 1, "center"), (0, -1, "center"),
                 (1, 1, "left"), (-1, 1, "right"), (1, -1, "left"), (-1, -1, "right")]

        def box(u, v, w, align):
            x0 = u if align == "left" else (u - w if align == "right" else u - w / 2)
            return (x0, v - lh / 2, x0 + w, v + lh / 2)

        def overlap(a, b):
            return max(0, min(a[2], b[2]) - max(a[0], b[0])) * max(0, min(a[3], b[3]) - max(a[1], b[1]))

        for i in order:
            w = cw * len(texts[i]) + 2 / w_px
            best = None
            for k, (du, dv, align) in enumerate(cands):
                for step in (1, 2, 3.2):
                    u = us[i] + du * (pr_u + 3 / w_px) * step
                    v = vs[i] + dv * (pr_v + lh / 2) * step
                    b = box(u, v, w, align)
                    cost = sum(overlap(b, pb) for pb in placed) * 50
                    cost += sum(overlap(b, (us[j] - pr_u, vs[j] - pr_v, us[j] + pr_u, vs[j] + pr_v)) for j in range(len(us))) * 30
                    cost += (max(0, -b[0]) + max(0, b[2] - 1) + max(0, -b[1]) + max(0, b[3] - 1)) * 10
                    cost += k * 1e-4 + (step - 1) * 2e-4
                    if best is None or cost < best[0]:
                        best = (cost, u, v, align, b)
            placed.append(best[4])
            out[i] = (best[1], best[2], best[3])
        return out


    def _scatter(x, title):
        # a cloud system has nothing on disk (and a clip without a wait has no wait): left out
        src = [r for r in _f if r.get(x) is not None and r[x] > 0]
        if not src:
            return mo.md("No run in this view has this measurement yet."), ""
        front = set(pareto(src, x))
        # outliers stay on the chart at its edge, labelled with their value, so the
        # rest are not squeezed into a band (a looping model reads 29%)
        wers_sorted = sorted(r["wer"] for r in src)
        cap = max(wers_sorted[len(wers_sorted) // 2] * 2.5, 8.0)
        xs = [r[x] for r in src]
        ys = [min(r["wer"], cap) for r in src]
        lx_lo, lx_hi = math.log(min(xs)) - 0.25, math.log(max(xs)) + 0.25
        y_lo, y_hi = min(ys) - 0.08 * (max(ys) - min(ys) + 0.5), max(ys) + 0.08 * (max(ys) - min(ys) + 0.5)
        us = [(math.log(v) - lx_lo) / (lx_hi - lx_lo) for v in xs]
        vs = [(y_hi - v) / (y_hi - y_lo) for v in ys]  # reversed: lower WER is higher up
        shipped = [r["status"] not in (STATUS[2], STATUS[3]) for r in src]
        cloud = [r["status"] == STATUS[3] for r in src]
        texts = [
            r["short"] + (" (v2t)" if sh else "") + (f" ▼ {r['wer']:.0f}%" if r["wer"] > cap else "")
            for r, sh in zip(src, shipped)
        ]
        order = sorted(range(len(xs)), key=lambda i: (not (shipped[i] or cloud[i]), src[i]["system"] not in front, ys[i]))
        spots = _place(us, vs, texts, order)
        rows_plot = []
        for i, r in enumerate(src):
            u, v, align = spots[i]
            is_front = r["system"] in front
            rows_plot.append({
                **r,
                "wer_plot": ys[i],
                "off": r["wer"] > cap,
                "text": texts[i],
                "lab_x": math.exp(lx_lo + u * (lx_hi - lx_lo)),
                "lab_y": y_hi - v * (y_hi - y_lo),
                "align": align,
                "shipped": shipped[i],
                "front": is_front,
                "key": is_front or shipped[i] or (r["status"] == STATUS[3]),
            })
        front_rows = sorted((r for r in rows_plot if r["front"]), key=lambda r: r[x])
        xdom, ydom = [math.exp(lx_lo), math.exp(lx_hi)], [y_hi, y_lo]
        enc = {
            "x": alt.X(f"{x}:Q", title=title, scale=alt.Scale(type="log", domain=xdom, nice=False),
                       axis=alt.Axis(grid=True, gridOpacity=0.35, labelFlush=True, format="~g", tickCount=6)),
            "y": alt.Y("wer_plot:Q", title=_ylabel + "  (better ↑)", scale=alt.Scale(domain=ydom, nice=False),
                       axis=alt.Axis(grid=True, gridOpacity=0.35)),
        }
        tooltip = [
            alt.Tooltip("label:N", title="system"), alt.Tooltip("creator:N"),
            alt.Tooltip("wer:Q", format=".2f", title="WER %"),
            alt.Tooltip("wait_p50:Q", format=".2f", title="wait p50 (s)"),
            alt.Tooltip("disk_gb:Q", format=".3f", title="disk (GB)"),
            alt.Tooltip("peak_gb:Q", format=".2f", title="peak memory (GB)"),
            alt.Tooltip("engine:N"), alt.Tooltip("precision:N"), alt.Tooltip("status:N", title="v2t"),
            alt.Tooltip("params_b:Q", format=".2g", title="params (B)"), alt.Tooltip("licence:N"),
            alt.Tooltip("note:N"),
        ]
        color = alt.Color("creator:N", scale=alt.Scale(domain=_creators, range=[_creator_color[c] for c in _creators]), legend=None)
        shape = alt.Shape("engine:N", scale=alt.Scale(domain=_engines_used, range=[_engine_shape[e] for e in _engines_used]), legend=None)
        mx, my = sorted(xs)[len(xs) // 2], sorted(ys)[len(ys) // 2]
        quad = alt.Data(values=[{"x0": xdom[0], "x1": mx, "y0": my, "y1": y_lo}])
        # Keep rows_plot minimal for Vega-Lite spec size and pass it once at the layer group level.
        plot_cols = ("label", "creator", "wer", "wer_plot", "wait_p50", "disk_gb", "peak_gb",
                     "engine", "precision", "status", "params_b", "licence", "note",
                     "text", "lab_x", "lab_y", "align", "shipped", "hollow", "key")
        slim_plot = [{k: r.get(k) for k in plot_cols} for r in rows_plot]
        slim_front = [{x: r[x], "wer_plot": r["wer_plot"]} for r in front_rows]
        base = alt.Chart()
        point_layers = alt.layer(
            base.mark_rule(color=CHART_REF, strokeWidth=0.6, opacity=0.4).encode(**enc, x2="lab_x:Q", y2="lab_y:Q"),
            base.transform_filter("datum.shipped").mark_point(size=360, filled=False, color=CHART_REF, strokeWidth=2.0).encode(**enc),
            base.transform_filter("!datum.hollow && !datum.key").mark_point(filled=True, size=65, opacity=0.4)
            .encode(**enc, color=color, shape=shape, tooltip=tooltip),
            base.transform_filter("!datum.hollow && datum.key").mark_point(filled=True, size=170, opacity=1, stroke="white", strokeWidth=1.2)
            .encode(**enc, color=color, shape=shape, tooltip=tooltip),
            base.transform_filter("datum.hollow").mark_point(filled=False, size=95, strokeWidth=2, opacity=0.7)
            .encode(**enc, color=color, shape=shape, tooltip=tooltip),
            *[
                base.transform_filter(f"datum.align == '{a}' && {'' if key else '!'}datum.key")
                .mark_text(align=a, baseline="middle", fontSize=12 if key else 10, fontWeight=700 if key else 400,
                           **({} if key else {"color": CHART_REF}))
                .encode(x="lab_x:Q", y="lab_y:Q", text="text:N", **({"color": color} if key else {}))
                for a in ("left", "right", "center") for key in (True, False)
            ],
            data=alt.Data(values=slim_plot),
        )
        layers = [
            alt.Chart(quad).mark_rect(color="#1baf7a", opacity=0.07).encode(
                x=alt.X("x0:Q", scale=alt.Scale(type="log", domain=xdom, nice=False)), x2="x1:Q",
                y=alt.Y("y0:Q", scale=alt.Scale(domain=ydom, nice=False)), y2="y1:Q"),
            alt.Chart(quad).mark_text(align="left", baseline="top", dx=6, dy=6, fontSize=11, color="#1baf7a", fontWeight=600)
            .encode(x="x0:Q", y="y1:Q", text=alt.value("Most attractive quadrant")),
            alt.Chart(alt.Data(values=[{"m": mx}])).mark_rule(color=CHART_REF, strokeDash=[2, 3], opacity=0.6).encode(x="m:Q"),
            alt.Chart(alt.Data(values=[{"m": my}])).mark_rule(color=CHART_REF, strokeDash=[2, 3], opacity=0.6).encode(y="m:Q"),
            # the best trade-offs pop: the front as a heavy line, its runs and v2t's large and
            # in full colour, every other run small, pale and labelled in grey
            alt.Chart(alt.Data(values=slim_front)).mark_line(color="#1baf7a", strokeWidth=2.5, opacity=0.9).encode(**enc),
            point_layers,
        ]
        return chart_ui(alt.layer(*layers), _H), ""


    _legend = legend_row(
        [(dot(_creator_color[c]), c) for c in _creators]
        + [(dot(CHART_REF, shape=_engine_shape[e]), e) for e in _engines_used]
        + [(dot(CHART_REF, hollow=True), "ringed: v2t ships it")]
        + [(dash_line(CHART_REF), "median; green line: best trade-offs (bold)")]
        + ([(dot(CHART_REF, hollow=True), "hollow: English only, 2 sets")] if view.value == "short" else [])
    )
    _speed = _scatter("wait_p50", "wait after release, median (s, log)")
    _disk = _scatter("disk_gb", "weights on disk (GB, log)")
    overview_panels = {
        "speed": panel(
            "Accuracy vs speed", "Wait: the median seconds from releasing the hotkey to the final text, one M4 Pro, "
            "one model on the GPU at a time. Better is up and left; the shaded box beats the median on both axes.",
            _speed[0], footer=_speed[1], subtitle=_view_name, legend=_legend,
        ),
        "disk": panel(
            "Accuracy vs size on disk", "Disk: the weight files the engine reads, as published (models.toml). "
            "Peak memory, where measured (cells from 14 Oct), is in the hover.",
            _disk[0], footer=_disk[1], subtitle=_view_name, legend=_legend,
        ),
    }

    _default = [r for r in _f if r["status"] == STATUS[0]]
    _comparable = [r for r in _f if not r["hollow"]]
    _best = _comparable[0] if _comparable else None
    _with_wait = [r for r in _f if r["wait_p50"] is not None]
    _fast = min(_with_wait, key=lambda r: r["wait_p50"]) if _with_wait else None
    _models = len({r["model"] for r in _f})
    if _default:
        _d = _default[0]
        _rank = _d["rank"]
        _dtile = tile(
            f"{_d['wer']:.2f}% · {_d['wait_p50']:.2f} s", "v2t default", f"#{_rank} of {len(_f)} on WER",
            note=_d["label"], visual=share_bar(1 - (_rank - 1) / max(len(_f) - 1, 1), STATUS_COLORS[0]),
        )
    else:
        _dtile = tile("–", "v2t default", "not run on these clips")
    overview_tiles = [
        tile(f"{_models} models · {len(_f)} runs", "drawn in this view", "a run: one model, one engine, one precision",
             note=bullets("A model is one set of weights; a run is that model on one engine at one precision",
                          "Parakeet v3, for instance, runs multiple ways: parakeet-mlx, mlx-audio, Core ML and FluidAudio")),
        _dtile,
        tile(f"{_best['wer']:.2f}%", "lowest WER", _best["label"],
             note=bullets(_best["label"], "English-only models (hollow) are left out: their mean covers fewer sets") if view.value == "short" else _best["label"]) if _best else tile("–", "lowest WER"),
        tile(f"{_fast['wait_p50']:.2f} s", "shortest wait", _fast["label"], note=_fast["label"]) if _fast else tile("–", "shortest wait"),
    ]
    return overview_panels, overview_tiles


@app.cell(hide_code=True)
def _(
    alt,
    board,
    CHART_REF,
    chart_ui,
    dot,
    ENGINES,
    html,
    INK,
    INK_2,
    legend_row,
    MODELS,
    panel,
    scores,
    SOURCES,
    statistics,
    STATUS,
    STATUS_COLORS,
    status_of,
    SYSTEMS,
    tip,
):
    # Reported vs ours on the datasets both cover: LibriSpeech clean and other, FLEURS Spanish,
    # the leaderboard's AMI-Cleaned (headset) and Earnings22-Cleaned-AA (the leaderboard's full
    # test sets against our 150-clip samples; all six calls for Earnings22). Each system is drawn
    # against its model's reported number, so an engine or precision that costs accuracy shows
    # as a gap even where the model itself is fine.
    _sets = {"ls-clean": "LibriSpeech clean", "ls-other": "LibriSpeech other", "fleurs-es": "FLEURS Spanish",
             "ami-ihm": "AMI headset", "earnings22-aa": "Earnings22 cleaned"}


    def _rep(model, metric):
        hit = [r for r in MODELS[model].get("reported", []) if r["metric"] == metric]
        return hit[0] if hit else None


    _cells = {}
    for _set, _name in _sets.items():
        _rows = []
        for _r in scores:
            if _r["set"] != _set or _r["chunked"] or _r["base"] not in SYSTEMS:
                continue
            _s = SYSTEMS[_r["base"]]
            _rp = _rep(_s["model"], _set)
            if _rp is None:
                continue
            _twins = sum(1 for v in SYSTEMS.values() if v["model"] == _s["model"]) > 1
            _label = MODELS[_s["model"]]["label"] + (f" · {ENGINES[_s['engine']]} {_s['precision']}" if _twins else "")
            _rows.append({
                "label": _label, "ours": _r["wer"], "reported": _rp["value"], "gap": _r["wer"] - _rp["value"],
                "status": status_of(_r["base"]), "source": SOURCES[_rp["source"]]["name"],
            })
        _rows.sort(key=lambda r: (r["ours"], r["label"]))
        _order = [r["label"] for r in _rows]
        _y = alt.Y("label:N", sort=_order, title=None, axis=alt.Axis(labelLimit=260, labelFontSize=11))
        _tt = [alt.Tooltip("label:N", title="system"), alt.Tooltip("ours:Q", format=".2f", title="ours %"),
               alt.Tooltip("reported:Q", format=".2f", title="reported %"), alt.Tooltip("gap:Q", format="+.2f", title="ours minus reported"),
               alt.Tooltip("source:N")]
        _x = alt.X("ours:Q", title="WER (%)", axis=alt.Axis(grid=False, labelFlush=True), scale=alt.Scale(zero=True, nice=True))
        _base = alt.Chart()
        _chart = alt.layer(
            _base.mark_rule(color=CHART_REF, strokeWidth=1.5).encode(x=_x, x2="reported:Q", y=_y, tooltip=_tt),
            _base.mark_point(filled=False, size=80, strokeWidth=1.8, color=CHART_REF).encode(x="reported:Q", y=_y, tooltip=_tt),
            _base.mark_point(filled=True, size=90, opacity=0.95).encode(
                x=_x, y=_y, tooltip=_tt,
                color=alt.Color("status:N", scale=alt.Scale(domain=STATUS, range=STATUS_COLORS), legend=None)),
            data=alt.Data(values=_rows),
        )
        _median_gap = statistics.median([r["gap"] for r in _rows]) if _rows else None
        _sub = (f"{len(_rows)} systems; median gap {_median_gap:+.2f} points (ours minus reported)"
                if _rows else "no system with a reported number")
        _cells[_set] = panel(
            _name, "Ours: 150 seeded clips (Earnings22: all 6 calls), MLX or Core ML on an M4 Pro, scored by "
            "grid.score_set with the leaderboard's own scorer. Reported: the full test set, the model's reference "
            "implementation on a GPU (Open ASR Leaderboard or the model's card).",
            chart_ui(_chart, max(110, 22 * len(_rows))), subtitle=_sub,
        )

    # The headline reported numbers per model, beside our short-clip mean for its best system.
    _short_sets = {"ls-clean", "ls-other", "fleurs-es"}
    _short_by_base = {}
    for _r in scores:
        if _r["set"] in _short_sets and not _r["chunked"] and _r["base"] in SYSTEMS:
            _short_by_base.setdefault(_r["base"], []).append(_r["wer"])
    # a system counts only once it has run on every set its model can do (English-only
    # models skip FLEURS Spanish), so a run that skipped the harder sets cannot win
    _best_ours = {}
    for _base_name, _wers in _short_by_base.items():
        _m = SYSTEMS[_base_name]["model"]
        if len(_wers) < (2 if MODELS[_m].get("languages") == 1 else len(_short_sets)):
            continue
        _mean_wer = sum(_wers) / len(_wers)
        if _m not in _best_ours or _mean_wer < _best_ours[_m][0]:
            _best_ours[_m] = (_mean_wer, len(_wers), _base_name)


    def _cell(model, metric):
        rp = _rep(model, metric)
        if rp is None:
            return f'<td style="color:{INK_2};text-align:right">–</td>'
        src = SOURCES[rp["source"]]
        note = f"{src['name']}, read {src['read']}" + (f"; {rp['note']}" if rp.get("note") else "")
        return f'<td{tip(note)} style="text-align:right;cursor:help"><a href="{html.escape(src["url"])}" target="_blank" rel="noopener" style="color:{INK}">{rp["value"]:.2f}</a></td>'


    _hdr = "".join(f'<th style="text-align:{a};padding:3px 8px;color:{INK_2};font-weight:500">{h}</th>' for h, a in (
        ("model", "left"), ("by", "left"), ("params", "right"), ("licence", "left"), ("languages", "right"),
        ("Open ASR avg", "right"), ("AA-WER", "right"), ("ours, short clips", "right")))
    _body = ""
    for _id, _m in sorted(MODELS.items(), key=lambda kv: _best_ours.get(kv[0], (99,))[0]):
        _o = _best_ours.get(_id)
        _params = f"{_m['params_b']:g}B" if "params_b" in _m else "–"
        _en = " (EN, 2 sets)" if _o and _m.get("languages") == 1 else ""
        _ours = (f'<td{tip(f"best system: {_o[2]}; mean of {_o[1]} sets")} style="text-align:right;cursor:help">{_o[0]:.2f}{_en}</td>'
                 if _o else f'<td style="color:{INK_2};text-align:right">not run</td>')
        _body += (
            "<tr style='border-top:1px solid var(--si-border)'>"
            f'<td style="padding:3px 8px"><a href="{html.escape(_m["card"])}" target="_blank" rel="noopener" style="color:{INK}">{html.escape(_m["label"])}</a></td>'
            f'<td style="padding:3px 8px;color:{INK_2}">{html.escape(_m["creator"])}</td>'
            f'<td style="text-align:right;padding:3px 8px">{_params}</td>'
            f'<td style="padding:3px 8px;color:{INK_2}">{html.escape(_m["licence"])}</td>'
            f'<td style="text-align:right;padding:3px 8px">{_m.get("languages", "–")}</td>'
            + _cell(_id, "oasr-avg") + _cell(_id, "aa-wer") + _ours + "</tr>"
        )
    _table = (
        f'<table style="border-collapse:collapse;width:100%;font-size:12px;color:{INK}">'
        f"<thead><tr>{_hdr}</tr></thead><tbody>{_body}</tbody></table>"
    )
    _legend = legend_row([(dot(CHART_REF, hollow=True), "reported (hollow)")] + [(dot(c), f"ours, {s} (filled)") for s, c in zip(STATUS, STATUS_COLORS)])
    reported_page = (
        _legend
        + board(
            "reported",
            {**_cells, "table": panel(
                "What each model's publishers and leaderboards report", "Each number links to its source; hover for the "
                "date read. Open ASR avg is the leaderboard's default average, which changes with its list of "
                "datasets (eleven, two of them private, since 26 October 2026); AA-WER is Artificial Analysis's index over "
                "agent talk, VoxPopuli and Earnings22, often through a hosted API. Neither is on our clips, so "
                "compare them across models, not with our column.", _table)},
            wide=("repeat(3,minmax(0,1fr))", '"ls-clean ls-other fleurs-es" "ami-ihm earnings22-aa ." "table table table"'),
            mid=("minmax(0,1fr) minmax(0,1fr)", '"ls-clean ls-other" "fleurs-es ami-ihm" "earnings22-aa ." "table table"'),
            narrow=("minmax(0,1fr)", '"ls-clean" "ls-other" "fleurs-es" "ami-ihm" "earnings22-aa" "table"'),
        )
    )
    return (reported_page,)


@app.cell(hide_code=True)
def _(
    ENGINES,
    INK,
    INK_2,
    MODELS,
    STATUS,
    STATUS_COLORS,
    SYSTEMS,
    VIEWS,
    html,
    panel,
    tip,
    view,
    view_frame,
):
    # Engines: which engine runs which model, and how it did in this view. One colour scale
    # for the whole grid: the tint depends only on the WER printed in the cell.
    _f = [r for r in view_frame if not r["chunked"]] if view.value not in ("ls-long", "wispr") else list(view_frame)
    _wers = [r["wer"] for r in _f]
    _lo, _hi = (min(_wers), max(_wers)) if _wers else (0, 1)


    def _tint(w):
        # light to dark blue over this view's range: more ink, more error
        t = 0 if _hi == _lo else (w - _lo) / (_hi - _lo)
        return f"rgba(42,120,214,{0.08 + 0.42 * t:.2f})"


    _active_engines = [eng for eng in ENGINES if any(v["engine"] == eng for v in SYSTEMS.values())]
    _hdr = "".join(f'<th style="padding:4px 8px;color:{INK_2};font-weight:500;text-align:left">{h}</th>' for h in ["model", "params", "licence"])
    _hdr += "".join(f'<th style="padding:4px 8px;color:{INK_2};font-weight:500;text-align:left">{html.escape(ENGINES[e])}</th>' for e in _active_engines)
    _rows = ""
    for _id, _m in MODELS.items():
        _params = f"{_m['params_b']:g}B" if "params_b" in _m else "–"
        _cells = ""
        for _eng in _active_engines:
            _systems = [s for s, v in SYSTEMS.items() if v["model"] == _id and v["engine"] == _eng]
            if not _systems:
                _cells += f'<td style="padding:4px 8px;color:{INK_2}">–</td>'
                continue
            _parts = []
            for _s in _systems:
                _hit = [r for r in _f if r["base"] == _s]
                _v2t = SYSTEMS[_s].get("v2t")
                _badge = (f' <span style="font-size:10px;color:#fff;background:{STATUS_COLORS[STATUS.index("v2t " + _v2t)]};'
                          f'border-radius:3px;padding:0 4px">v2t {_v2t}</span>') if _v2t else ""
                if _hit:
                    _r = _hit[0]
                    _disk = SYSTEMS[_s].get("disk_gb")
                    _note = (f"{_s}\n• WER {_r['wer']:.2f}%\n• wait p50 {_r['wait_p50']:.2f} s"
                             + (f"\n• disk {_disk:.3f} GB" if _disk else "\n• cloud: nothing on disk"))
                    _parts.append(
                        f'<div{tip(_note)} style="background:{_tint(_r["wer"])};border-radius:4px;padding:2px 6px;margin:1px 0;cursor:help">'
                        f'<b>{_r["wer"]:.2f}%</b> · {_r["wait_p50"]:.2f} s <span style="color:{INK_2}">{html.escape(SYSTEMS[_s]["precision"])}</span>{_badge}</div>'
                    )
                else:
                    _parts.append(f'<div style="color:{INK_2};padding:2px 6px">{html.escape(SYSTEMS[_s]["precision"])}: not on these clips{_badge}</div>')
            _cells += f'<td style="padding:3px 6px">{"".join(_parts)}</td>'
        _rows += (
            "<tr style='border-top:1px solid var(--si-border)'>"
            f'<td style="padding:4px 8px;white-space:nowrap"><a href="{html.escape(_m["card"])}" target="_blank" rel="noopener" style="color:{INK}">{html.escape(_m["label"])}</a></td>'
            f'<td style="padding:4px 8px">{_params}</td><td style="padding:4px 8px;color:{INK_2}">{html.escape(_m["licence"])}</td>'
            f"{_cells}</tr>"
        )
    _view_name = next(k for k, v in VIEWS.items() if v == view.value)
    engines_page = panel(
        "Which engine runs which model", "Each cell: WER and median wait for that model on that engine in the "
        "selected view, tinted on one scale (darker, more error). A dash: we have no system for that pair. "
        "Engines are the runtimes the grid ran; v2t ships Core ML (the default), parakeet-mlx and mlx-whisper.",
        f'<div style="overflow-x:auto"><table style="border-collapse:collapse;width:100%;font-size:12px;color:{INK}">'
        f"<thead><tr>{_hdr}</tr></thead><tbody>{_rows}</tbody></table></div>",
        subtitle=_view_name,
    )
    return (engines_page,)


@app.cell(hide_code=True)
def _(
    CHART_REF,
    INK_2,
    STATUS,
    STATUS_COLORS,
    VIEWS,
    alt,
    chart_ui,
    dot,
    mo,
    html,
    legend_row,
    math,
    panel,
    view,
    view_frame,
):
    # Size, speed and accuracy at once, as parallel axes (Luis's pick, 23 Oct). Only runs with
    # all three numbers are drawn: a cloud reference has no size and is left out.
    _view_name = next(k for k, v in VIEWS.items() if v == view.value)
    # English-only runs (hollow in the 3-set view) average fewer sets, so they are not ranked here
    _f = [r for r in view_frame if r["wait_p50"] is not None and not r["hollow"]]
    _sized = [{**r, "rank": i + 1} for i, r in enumerate(_f) if r.get("disk_gb") is not None]
    if not _sized:
        tradeoff_page = mo.md(f"**{_view_name}**: no run in this view has a size, a wait and a WER yet.")
    else:
        _color = alt.Color("status:N", scale=alt.Scale(domain=STATUS, range=STATUS_COLORS), legend=None)
        _tt = [
            alt.Tooltip("label:N", title="system"), alt.Tooltip("wer:Q", format=".2f", title="WER %"),
            alt.Tooltip("wait_p50:Q", format=".2f", title="wait p50 (s)"), alt.Tooltip("disk_gb:Q", format=".3f", title="disk (GB)"),
            alt.Tooltip("engine:N"), alt.Tooltip("precision:N"), alt.Tooltip("status:N", title="v2t"),
        ]
        _shown = {r["status"] for r in _sized}
        _status_legend = [(dot(c), s) for s, c in zip(STATUS, STATUS_COLORS) if s in _shown]


        def _key(rows):
            parts = []
            for r in rows:
                size = "cloud" if r["disk_gb"] is None else f"{r['disk_gb']:.2g} GB"
                parts.append(
                    f'<span style="white-space:nowrap"><span style="color:{STATUS_COLORS[STATUS.index(r["status"])]};font-weight:600">'
                    f'{r["rank"]}</span> {html.escape(r["short"])} '
                    f'<span style="color:{INK_2}">{r["wer"]:.2f}% · {r["wait_p50"]:.2f} s · {size}</span></span>'
                )
            return f'<div style="display:flex;flex-wrap:wrap;gap:2px 12px;font-size:11px;margin-top:4px">{"".join(parts)}</div>'


        # Every axis points the same way: values grow upwards, so the best (least) sits at the bottom
        # and a line that stays low is good on all three. Disk and wait on log scales, WER linear.
        _axes = [("disk_gb", "size on disk", True, "GB"), ("wait_p50", "wait", True, "s"), ("wer", "WER", False, "%")]
        _rows, _ticks = [], []
        for _i, (_col, _name, _log, _unit) in enumerate(_axes):
            _vals = [r[_col] for r in _sized]
            _t = (lambda v: math.log(v)) if _log else (lambda v: v)
            _lo, _hi = min(_t(v) for v in _vals), max(_t(v) for v in _vals)
            for _r in _sized:
                _rows.append({**{k: _r[k] for k in ("system", "label", "short", "status", "wer", "wait_p50", "disk_gb", "engine", "precision", "rank")},
                              "axis": _i, "axis_name": _name, "y": (_t(_r[_col]) - _lo) / ((_hi - _lo) or 1)})
            for _v, _yy in ((min(_vals), 0.0), (max(_vals), 1.0)):
                _ticks.append({"axis": _i, "y": _yy, "text": f"{_v:.2g} {_unit}", "align": "right"})
            _ticks.append({"axis": _i, "y": 1.08, "text": f"{_name} · lower is better ↓", "align": "center"})
        _x = alt.X("axis:Q", axis=None, scale=alt.Scale(domain=[-0.15, 2.15]))
        _y = alt.Y("y:Q", axis=None, scale=alt.Scale(domain=[-0.05, 1.12]))
        _non_def = [r for r in _rows if r["status"] != STATUS[0]]
        _def_rows = [r for r in _rows if r["status"] == STATUS[0]]
        _rank_rows = [r for r in _rows if r["axis"] == 2]
        _chart = alt.layer(
            alt.Chart(alt.Data(values=[{"axis": a, "y0": 0.0, "y1": 1.0} for a in (0, 1, 2)]))
            .mark_rule(color=CHART_REF, strokeWidth=1).encode(x=_x, y=alt.Y("y0:Q", axis=None, scale=alt.Scale(domain=[-0.05, 1.12])), y2="y1:Q"),
            alt.Chart(alt.Data(values=_non_def)).mark_line(strokeWidth=1.6, opacity=0.75).encode(
                x=_x, y=_y, detail="system:N", color=_color, tooltip=_tt),
            alt.Chart(alt.Data(values=_def_rows)).mark_line(strokeWidth=4, opacity=0.9).encode(
                x=_x, y=_y, detail="system:N", color=_color, tooltip=_tt),
            alt.Chart(alt.Data(values=_rows)).mark_point(filled=True, size=40).encode(x=_x, y=_y, color=_color, tooltip=_tt),
            alt.Chart(alt.Data(values=_rank_rows)).mark_text(align="left", dx=8, fontSize=10, fontWeight=600, color=CHART_REF)
            .encode(x=_x, y=_y, text="rank:Q"),
            *[
                alt.Chart(alt.Data(values=[t for t in _ticks if t["align"] == a]))
                .mark_text(align=a, dx=-10 if a == "right" else 0, fontSize=11, color=CHART_REF)
                .encode(x=_x, y=_y, text="text:N")
                for a in ("right", "center")
            ],
        )
        _body = chart_ui(_chart, 420)
        _legend = legend_row(_status_legend)
        _title, _note = "One line per run: size, wait and WER, best at the bottom of every axis", (
            "Each axis grows upwards over its own range (size and wait on log scales), so the lowest point is the "
            "best and a line that stays low is good on all three. Cloud references have no size and are left out, "
            "and so are English-only models in the 3-set view, whose mean covers fewer sets.")
        tradeoff_page = panel(_title, _note, _body, subtitle=_view_name, legend=_legend, footer=_key(_sized))
    return (tradeoff_page,)


@app.cell(hide_code=True)
def _(CHUNKED, MODELS, SYSTEMS, VIEWS, mo, scores):
    # Table: every system on every set, the numbers behind the charts.
    _names = {v: k for k, v in VIEWS.items()}
    _order = ["ls-clean", "ls-other", "fleurs-es", "ami-sdm", "ami-ihm", "earnings22", "earnings22-aa", "ls-long", "wispr"]
    _present_sets = [s for s in _order if any(r["set"] == s and r["base"] in SYSTEMS for r in scores)]
    _by_sys = {}
    for _r in scores:
        if _r["base"] not in SYSTEMS or _r["set"] not in _present_sets:
            continue
        _by_sys.setdefault(_r["system"], {})[_r["set"]] = (round(_r["wer"], 2), round(_r["wait_p50"], 2))
    _table_rows = []
    for _sys in sorted(_by_sys):
        _base = _sys.removesuffix(CHUNKED)
        _s = SYSTEMS[_base]
        _row = {
            "system": _sys,
            "model": MODELS[_s["model"]]["label"],
            "engine": _s["engine"],
            "precision": _s["precision"],
            "disk GB": _s.get("disk_gb"),
            "v2t": _s.get("v2t", ""),
        }
        for _set in _present_sets:
            _label = _names.get(_set, _set)
            _pair = _by_sys[_sys].get(_set)
            _row[f"WER % · {_label}"] = _pair[0] if _pair else None
            _row[f"wait s · {_label}"] = _pair[1] if _pair else None
        _table_rows.append(_row)
    table_page = mo.ui.table(_table_rows, page_size=30, selection=None, show_column_summaries=False)
    return (table_page,)


if __name__ == "__main__":
    app.run()
