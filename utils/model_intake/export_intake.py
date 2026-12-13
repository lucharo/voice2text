"""Build the portable public snapshot and read-only WASM docs export for intake.py.

    # Rebuild snapshot.json from local ~/.v2t/eval/grid and models.toml, then export HTML
    uv run --with polars --with kaldialign --with num2words --with regex python utils/model_intake/export_intake.py --rebuild-snapshot

    # Re-export docs/public/intake/index.html from committed snapshot.json + intake.py
    uv run python utils/model_intake/export_intake.py

    # Verify committed snapshot, docs asset copy and exported HTML match
    uv run python utils/model_intake/export_intake.py --verify
"""

from __future__ import annotations

import argparse
import base64
import gzip
import json
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import tomllib
import urllib.parse
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
INTAKE_PY = HERE / "intake.py"
MODELS_TOML = HERE / "models.toml"
SNAPSHOT_JSON = HERE / "snapshot.json"
DOCS_SNAPSHOT_JSON = REPO / "docs/public/assets/intake-snapshot.json"
DOCS_INTAKE_HTML = REPO / "docs/public/intake/index.html"

BUNDLE_ANCHOR = '_BUNDLED_SNAPSHOT_GZ = ""'
BUNDLE_RE = re.compile(r'_BUNDLED_SNAPSHOT_GZ\s*=\s*"([^"]*)"')

# Sets allowed in the public snapshot (personal `wispr` dictations and `smoke` stay out).
PUBLIC_SETS: dict[str, dict[str, str]] = {
    "ls-clean": {
        "label": "LibriSpeech clean",
        "description": "150 seeded clips from LibriSpeech test-clean (read English).",
        "scorer": "Open ASR Leaderboard normalisation and compound-merging alignment (utils/asr_grid/oasr).",
    },
    "ls-other": {
        "label": "LibriSpeech other",
        "description": "150 seeded clips from LibriSpeech test-other (harder read English).",
        "scorer": "Open ASR Leaderboard normalisation and compound-merging alignment (utils/asr_grid/oasr).",
    },
    "fleurs-es": {
        "label": "FLEURS Spanish",
        "description": "150 seeded clips from FLEURS es_419 test (parentheses stripped from references as on the leaderboard).",
        "scorer": "Open ASR Leaderboard multilingual normalisation (utils/asr_grid/oasr).",
    },
    "ami-sdm": {
        "label": "AMI far-field (room mic)",
        "description": "150 clips from 3 AMI meetings recorded on a room microphone.",
        "scorer": "Open ASR Leaderboard normalisation and compound-merging alignment (utils/asr_grid/oasr).",
    },
    "ami-ihm": {
        "label": "AMI headset (AMI-Cleaned)",
        "description": "150 clips from 16 AMI test meetings on headset microphones, clips under 1 s removed.",
        "scorer": "Open ASR Leaderboard normalisation and compound-merging alignment (utils/asr_grid/oasr).",
    },
    "earnings22": {
        "label": "Earnings22 (short chunks)",
        "description": "150 short chunks from 3 earnings calls with original transcripts.",
        "scorer": "Open ASR Leaderboard normalisation and compound-merging alignment (utils/asr_grid/oasr).",
    },
    "earnings22-aa": {
        "label": "Earnings22 cleaned (6 calls)",
        "description": "6 whole earnings calls (341 chunks) with corrected transcripts, scored per call.",
        "scorer": "Open ASR Leaderboard normalisation and compound-merging alignment (utils/asr_grid/oasr).",
    },
    "ls-long": {
        "label": "LibriSpeech long (2 to 12 min)",
        "description": "Long concatenated LibriSpeech chapters (2 to 12 min) testing whole-file vs 30 s chunked decoding.",
        "scorer": "Open ASR Leaderboard normalisation and compound-merging alignment (utils/asr_grid/oasr).",
    },
}

EXCLUDED_SETS = {"wispr", "smoke"}
EXCLUDED_SYSTEMS = {"wispr-flow", "wispr-flow-fallback"}

# Strings that must never appear in the public snapshot JSON.
FORBIDDEN_SNAPSHOT_MARKERS = (
    "/Users/",
    "/.v2t/",
    "wispr-flow-fallback",
    '"set": "wispr"',
    '"set":"wispr"',
    "Your dictations",
)
# Strings that must never appear anywhere in the exported HTML (even in embedded source).
FORBIDDEN_HTML_MARKERS = (
    "/Users/",
    "wispr-flow-fallback",
    '"set": "wispr"',
    '"set":"wispr"',
)


def format_snapshot_json(snapshot: dict) -> str:
    """Pretty-print top-level metadata/registry while keeping each score row compact (one line)."""
    header = {k: v for k, v in snapshot.items() if k != "rows"}
    head_text = json.dumps(header, indent=2)
    assert head_text.endswith("\n}")
    row_lines = ",\n".join("    " + json.dumps(r, separators=(",", ": ")) for r in snapshot["rows"])
    return f'{head_text[:-2]},\n  "rows": [\n{row_lines}\n  ]\n}}\n'


def _round_row(row: dict) -> dict:
    return {
        "set": str(row["set"]),
        "system": str(row["system"]),
        "base": str(row["base"]),
        "chunked": bool(row["chunked"]),
        "mode": str(row["mode"]),
        "n": int(row["n"]),
        "wer": round(float(row["wer"]), 6),
        "wait_p50": round(float(row["wait_p50"]), 6),
        "wait_p90": round(float(row["wait_p90"]), 6),
        "rtf": round(float(row["rtf"]), 6),
        "peak_gb": round(float(row["peak_gb"]), 4) if row.get("peak_gb") is not None else None,
        "waits": [round(float(w), 4) for w in row["waits"]],
    }


def _merge_scored_rows(
    cached_rows: list[dict],
    disk_rows: list[dict],
) -> dict[tuple[str, str], dict]:
    """Merge cached parquet rows with freshly scored disk rows.

    Freshly scored rows from current result files always win — even when WER and
    clip count match — so reruns with updated latency, RTF, or memory replace
    stale cache metrics. Cached rows are kept for cells whose external references
    were offloaded (e.g. earnings22-aa when parents.tsv is absent).
    """
    by_key: dict[tuple[str, str], dict] = {}
    for r in cached_rows:
        if r["set"] in EXCLUDED_SETS or r["base"] in EXCLUDED_SYSTEMS:
            continue
        if r["set"] not in PUBLIC_SETS:
            continue
        by_key[(r["set"], r["system"])] = _round_row(r)

    for r in disk_rows:
        if r["set"] in EXCLUDED_SETS or r["base"] in EXCLUDED_SYSTEMS:
            continue
        if r["set"] not in PUBLIC_SETS:
            continue
        by_key[(r["set"], r["system"])] = _round_row(r)
    return by_key


def _measurement_window(
    mtimes: list[float],
    prior_meta: dict | None = None,
) -> tuple[str, str]:
    """Derive (measured_from, measured_to) strictly from result-file provenance.

    Rescoring historical results updates scored_at to time.time(), which must not
    extend measured_to. When no result files are on disk, preserve known dates
    from an existing snapshot or report 'unknown'.
    """
    if mtimes:
        first_dt = datetime.fromtimestamp(min(mtimes), timezone.utc)
        last_dt = datetime.fromtimestamp(max(mtimes), timezone.utc)
        return first_dt.strftime("%Y-%m-%d"), last_dt.strftime("%Y-%m-%d")
    if prior_meta:
        m_from = str(prior_meta.get("measured_from") or "unknown")
        m_to = str(prior_meta.get("measured_to") or "unknown")
        return m_from, m_to
    return "unknown", "unknown"


def _check_incomplete_cells(
    incomplete_by_set: dict[str, dict[str, tuple[int, int]]],
) -> None:
    """Reject any incomplete public grid cell before writing a snapshot.

    grid.score_set intersects clip IDs across all cells in a set, so one partial
    cell would shrink every system's scored clip count while the snapshot labels
    describe the full benchmark.
    """
    problems: list[str] = []
    for set_name, cells in sorted(incomplete_by_set.items()):
        if set_name not in PUBLIC_SETS or set_name in EXCLUDED_SETS:
            continue
        for sys_name, (done, total) in sorted(cells.items()):
            base = sys_name.removesuffix(".chunked")
            if base in EXCLUDED_SYSTEMS:
                continue
            problems.append(f"{set_name}/{sys_name}: {done}/{total}")
    if problems:
        raise SystemExit(
            "Refusing to rebuild public snapshot with incomplete cells: "
            + ", ".join(problems)
        )


def build_snapshot() -> dict:
    """Assemble the public aggregate snapshot from ~/.v2t/eval/grid and models.toml."""
    import polars as pl

    sys.path.insert(0, str(REPO / "utils" / "asr_grid"))
    import grid

    cache_dir = grid.GRID / ".intake-cache"
    pq_path = cache_dir / "scores.parquet"
    meta_path = cache_dir / "meta.json"
    if not pq_path.exists() or not meta_path.exists():
        raise SystemExit(f"Missing local intake cache at {cache_dir}")

    meta = json.loads(meta_path.read_text())
    pq_rows = pl.read_parquet(pq_path).to_dicts()

    # Reject incomplete public cells before scoring (score_set intersects clip IDs
    # across cells, so a partial cell would shrink the whole set's scored sample).
    incomplete_by_set = {
        set_name: grid.incomplete_cells(set_name)
        for set_name in sorted(PUBLIC_SETS)
        if (grid.RESULTS / set_name).is_dir() and (grid.SETS / f"{set_name}.jsonl").is_file()
    }
    _check_incomplete_cells(incomplete_by_set)

    # Score every public set whose references are available on disk so fresh runs
    # (including reruns with identical WER/n and updated waits/RTF/memory) always
    # supersede scores.parquet, while offloaded sets keep their cached rows.
    disk_rows: list[dict] = []
    for set_name in sorted(PUBLIC_SETS):
        if set_name == "earnings22-aa" and not grid.parent_texts(set_name):
            # parents.tsv may be offloaded; earnings22-aa is preserved from scores.parquet.
            continue
        for r in grid.score_set(set_name):
            base = r["system"].removesuffix(grid.CHUNKED)
            if base in EXCLUDED_SYSTEMS:
                continue
            disk_rows.append({
                "set": set_name,
                "system": r["system"],
                "base": base,
                "chunked": r["system"].endswith(grid.CHUNKED),
                "mode": r["mode"],
                "n": r["n"],
                "wer": 100.0 * r["wer"],
                "wait_p50": r["wait_p50"],
                "wait_p90": r["wait_p90"],
                "rtf": r["rtf"],
                "peak_gb": r["peak_gb"],
                "waits": r["waits"],
            })

    by_key = _merge_scored_rows(pq_rows, disk_rows)

    reg = tomllib.loads(MODELS_TOML.read_text())
    all_models, all_systems, all_sources = reg["models"], reg["systems"], reg["sources"]

    present_bases = {row["base"] for row in by_key.values()}
    systems = {
        k: v for k, v in all_systems.items()
        if k in present_bases and k not in EXCLUDED_SYSTEMS
    }
    present_models = {v["model"] for v in systems.values()}
    models = {k: v for k, v in all_models.items() if k in present_models}
    used_sources = {
        rep["source"]
        for m in models.values()
        for rep in m.get("reported", [])
    }
    sources = {k: v for k, v in all_sources.items() if k in used_sources}

    # Filter rows to systems known to the public registry (drops obsolete unindexed cells).
    rows = [
        by_key[k]
        for k in sorted(by_key)
        if by_key[k]["base"] in systems
    ]

    # Measurement window comes strictly from public result-file provenance (not scored_at).
    mtimes: list[float] = []
    for set_name in PUBLIC_SETS:
        set_dir = grid.RESULTS / set_name
        if set_dir.is_dir():
            for p in set_dir.glob("*.jsonl"):
                base = p.stem.removesuffix(".chunked")
                if base in systems:
                    mtimes.append(p.stat().st_mtime)
    prior_meta = (
        json.loads(SNAPSHOT_JSON.read_text(encoding="utf-8")).get("meta")
        if SNAPSHOT_JSON.exists()
        else None
    )
    measured_from, measured_to = _measurement_window(mtimes, prior_meta=prior_meta)
    scored_at = round(float(meta["scored_at"]), 3)

    snapshot = {
        "schema": 1,
        "meta": {
            "scope": "Mac speech-to-text models and engines only (iPhone transcription and cleanup benchmarks are separate).",
            "machine": "Apple M4 Pro, one model on the GPU or Neural Engine at a time.",
            "measured_from": measured_from,
            "measured_to": measured_to,
            "scored_at": scored_at,
            "scorer": "Open ASR Leaderboard normalisation and compound-merging word alignment (utils/asr_grid/oasr).",
            "excluded": "Personal dictations (wispr) and audio recordings are excluded from this public snapshot.",
            "incomplete": {},
            "datasets": PUBLIC_SETS,
        },
        "english_only": sorted(
            s for s, v in systems.items() if models[v["model"]].get("languages") == 1
        ),
        "sources": sources,
        "models": models,
        "systems": systems,
        "rows": rows,
    }
    validate_snapshot(snapshot)
    return snapshot


def validate_snapshot(snapshot: dict) -> None:
    """Enforce schema, completeness and privacy invariants on a portable snapshot."""
    assert snapshot.get("schema") == 1, f"Unexpected schema: {snapshot.get('schema')}"
    meta = snapshot["meta"]
    for key in ("scope", "machine", "measured_from", "measured_to", "scored_at", "scorer", "excluded", "datasets"):
        assert meta.get(key), f"Missing snapshot meta.{key}"
    rows = snapshot["rows"]
    assert len(rows) > 0, "Snapshot has no rows"

    seen_sets = set()
    for row in rows:
        assert row["set"] in PUBLIC_SETS, f"Disallowed set in public snapshot: {row['set']!r}"
        assert row["set"] not in EXCLUDED_SETS
        assert row["base"] not in EXCLUDED_SYSTEMS
        assert row["base"] in snapshot["systems"], f"Unknown system: {row['base']!r}"
        assert row["n"] > 0
        assert len(row["waits"]) == row["n"] or row["set"] == "earnings22-aa"
        assert set(row.keys()) == {
            "set", "system", "base", "chunked", "mode", "n",
            "wer", "wait_p50", "wait_p90", "rtf", "peak_gb", "waits",
        }, f"Unexpected row keys: {sorted(row.keys())}"
        seen_sets.add(row["set"])
    assert seen_sets == set(PUBLIC_SETS), f"Missing public sets: {set(PUBLIC_SETS) - seen_sets}"

    raw = json.dumps(snapshot, sort_keys=True)
    for marker in FORBIDDEN_SNAPSHOT_MARKERS:
        assert marker not in raw, f"Forbidden marker {marker!r} found in snapshot JSON"


def encode_snapshot_gz(snapshot: dict) -> str:
    payload = json.dumps(snapshot, separators=(",", ":"), sort_keys=True).encode("utf-8")
    # mtime=0 makes gzip output deterministic across exports.
    gz = gzip.compress(payload, compresslevel=9, mtime=0)
    return base64.b64encode(gz).decode("ascii")


def decode_bundled_from_html(html_text: str) -> dict:
    """Extract and decode the bundled snapshot embedded in marimo's exported HTML."""
    # marimo embeds notebook source URL-encoded in <marimo-code> and JSON-escaped in __MARIMO_EXPORT_CONTEXT__.
    m = re.search(r"<marimo-code[^>]*>(.*?)</marimo-code>", html_text, re.S)
    assert m, "No <marimo-code> block found in exported HTML"
    code = urllib.parse.unquote(m.group(1))
    bm = BUNDLE_RE.search(code)
    assert bm and bm.group(1), "No non-empty _BUNDLED_SNAPSHOT_GZ found in exported notebook code"
    raw = gzip.decompress(base64.b64decode(bm.group(1))).decode("utf-8")
    return json.loads(raw)


def expected_headline_values(snapshot: dict) -> dict[str, tuple[float, float]]:
    """Compute reference (wer_pct, wait_p50_s) for short-en default view directly from snapshot."""
    short_en = ("ls-clean", "ls-other")
    by_base: dict[str, list[dict]] = {}
    for r in snapshot["rows"]:
        if not r["chunked"] and r["set"] in short_en:
            by_base.setdefault(r["base"], []).append(r)
    out: dict[str, tuple[float, float]] = {}
    for base, cells in by_base.items():
        if len(cells) < 2:
            continue
        wer = sum(c["wer"] for c in cells) / len(cells)
        wait = statistics.median([w for c in cells for w in c["waits"]])
        out[base] = (wer, wait)
    return out


def export_html(snapshot: dict, output: Path = DOCS_INTAKE_HTML) -> None:
    """Export intake.py with the bundled snapshot as a single-file read-only marimo WASM page."""
    validate_snapshot(snapshot)
    src = INTAKE_PY.read_text(encoding="utf-8")
    assert src.count(BUNDLE_ANCHOR) == 1, f"Expected exact anchor {BUNDLE_ANCHOR!r} once in {INTAKE_PY}"
    b64 = encode_snapshot_gz(snapshot)
    bundled_src = src.replace(BUNDLE_ANCHOR, f'_BUNDLED_SNAPSHOT_GZ = "{b64}"', 1)

    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="v2t-intake-export-") as tmp:
        staged = Path(tmp) / "intake.py"
        staged.write_text(bundled_src, encoding="utf-8")
        out_tmp = Path(tmp) / "index.html"
        cmd = [
            "uvx",
            "marimo",
            "export",
            "html-wasm",
            "--mode",
            "run",
            "--no-show-code",
            "--single-file",
            "--execute",
            "-f",
            str(staged),
            "-o",
            str(out_tmp),
        ]
        res = subprocess.run(cmd, cwd=tmp, text=True)
        if res.returncode != 0:
            raise SystemExit(f"marimo export failed with exit code {res.returncode}")
        html_text = out_tmp.read_text(encoding="utf-8")
        verify_html(html_text, snapshot)
        shutil.copyfile(out_tmp, output)


def verify_html(html_text: str, snapshot: dict) -> None:
    """Verify exported HTML matches snapshot, has no personal markers, and pre-rendered key values."""
    decoded = decode_bundled_from_html(html_text)
    assert decoded == snapshot, "Bundled snapshot in HTML does not match snapshot.json"
    for marker in FORBIDDEN_HTML_MARKERS:
        assert marker not in html_text, f"Forbidden marker {marker!r} found in exported HTML"

    # Parse the executed session JSON block directly for errors, privacy, and pre-rendered values.
    sm = re.search(r'"session":\s*(\{.*?\}),\s*"runtimeConfig"', html_text, re.S)
    assert sm, "No pre-executed session block found in exported HTML"
    sess = json.loads(sm.group(1))
    cell_errors = [
        (cell.get("id"), out)
        for cell in sess.get("cells", [])
        for out in cell.get("outputs", [])
        if out.get("type") == "error"
    ]
    assert not cell_errors, f"Executed notebook cells reported errors: {cell_errors[:3]}"
    session_text = json.dumps(sess, ensure_ascii=False)
    assert "Your dictations" not in session_text, "Personal dictations label leaked into rendered preview"
    assert '"wispr"' not in session_text, "Personal wispr set leaked into rendered preview"

    # Check pre-rendered default view (short-en) headline values appear in the executed preview.
    headlines = expected_headline_values(snapshot)
    assert "parakeet-v3-coreml" in headlines, "Default system parakeet-v3-coreml missing from short-en"
    def_wer, def_wait = headlines["parakeet-v3-coreml"]
    expected_tile = f"{def_wer:.2f}% · {def_wait:.2f} s"
    assert expected_tile in session_text, (
        f"Expected v2t default headline {expected_tile!r} not found in pre-executed HTML preview"
    )
    best_wer = min(v[0] for v in headlines.values())
    assert f"{best_wer:.2f}%" in session_text, (
        f"Expected lowest WER {best_wer:.2f}% not found in pre-executed HTML preview"
    )
    assert snapshot["meta"]["measured_from"] in session_text and snapshot["meta"]["measured_to"] in session_text, (
        "Measurement date window missing from pre-executed HTML preview"
    )


def verify_committed() -> None:
    assert SNAPSHOT_JSON.exists(), f"Missing {SNAPSHOT_JSON}"
    assert DOCS_SNAPSHOT_JSON.exists(), f"Missing {DOCS_SNAPSHOT_JSON}"
    assert DOCS_INTAKE_HTML.exists(), f"Missing {DOCS_INTAKE_HTML}"
    snap_text = SNAPSHOT_JSON.read_text(encoding="utf-8")
    docs_snap_text = DOCS_SNAPSHOT_JSON.read_text(encoding="utf-8")
    assert snap_text == docs_snap_text, (
        f"{DOCS_SNAPSHOT_JSON} differs from {SNAPSHOT_JSON}"
    )
    snapshot = json.loads(snap_text)
    validate_snapshot(snapshot)
    verify_html(DOCS_INTAKE_HTML.read_text(encoding="utf-8"), snapshot)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument(
        "--rebuild-snapshot",
        action="store_true",
        help="Rebuild utils/model_intake/snapshot.json from local ~/.v2t/eval/grid",
    )
    p.add_argument(
        "--snapshot-only",
        action="store_true",
        help="Only rebuild snapshot.json (skip marimo HTML export)",
    )
    p.add_argument(
        "--verify",
        action="store_true",
        help="Verify committed snapshot.json, docs copy, and docs/public/intake/index.html",
    )
    args = p.parse_args()

    if args.verify:
        verify_committed()
        print("OK: snapshot.json, docs asset copy, and docs/public/intake/index.html verified.")
        return

    if args.rebuild_snapshot:
        snapshot = build_snapshot()
        text = format_snapshot_json(snapshot)
        SNAPSHOT_JSON.write_text(text, encoding="utf-8")
        DOCS_SNAPSHOT_JSON.parent.mkdir(parents=True, exist_ok=True)
        DOCS_SNAPSHOT_JSON.write_text(text, encoding="utf-8")
        print(
            f"Wrote {len(snapshot['rows'])} rows across {len(snapshot['meta']['datasets'])} public sets "
            f"({len(snapshot['systems'])} systems, {len(snapshot['models'])} models) -> "
            f"{SNAPSHOT_JSON.relative_to(REPO)} ({len(text)/1024:.1f} KB)"
        )
    else:
        snapshot = json.loads(SNAPSHOT_JSON.read_text(encoding="utf-8"))
        validate_snapshot(snapshot)
        DOCS_SNAPSHOT_JSON.parent.mkdir(parents=True, exist_ok=True)
        DOCS_SNAPSHOT_JSON.write_text(SNAPSHOT_JSON.read_text(encoding="utf-8"), encoding="utf-8")

    if not args.snapshot_only:
        export_html(snapshot)
        size_kb = DOCS_INTAKE_HTML.stat().st_size / 1024
        print(f"Exported read-only WASM notebook -> {DOCS_INTAKE_HTML.relative_to(REPO)} ({size_kb:.1f} KB)")


if __name__ == "__main__":
    main()
