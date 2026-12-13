"""Verify the portable STT model intake snapshot and read-only docs export (#121)."""

from __future__ import annotations

import ast
import importlib.util
import json
import re
import sys
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
EXPORT_SCRIPT = REPO / "utils/model_intake/export_intake.py"


def _load_export_module():
    spec = importlib.util.spec_from_file_location("export_intake", EXPORT_SCRIPT)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


export_intake = _load_export_module()


class ModelIntakeSnapshotTest(unittest.TestCase):
    def setUp(self) -> None:
        self.snapshot = json.loads(export_intake.SNAPSHOT_JSON.read_text(encoding="utf-8"))

    def test_snapshot_and_docs_copy_match_and_validate(self) -> None:
        self.assertEqual(
            export_intake.SNAPSHOT_JSON.read_text(encoding="utf-8"),
            export_intake.DOCS_SNAPSHOT_JSON.read_text(encoding="utf-8"),
        )
        export_intake.validate_snapshot(self.snapshot)

    def test_snapshot_excludes_personal_dictations_and_local_paths(self) -> None:
        sets = {r["set"] for r in self.snapshot["rows"]}
        self.assertEqual(sets, set(export_intake.PUBLIC_SETS))
        self.assertNotIn("wispr", sets)
        self.assertNotIn("smoke", sets)
        for sys_name in self.snapshot["systems"]:
            self.assertNotIn(sys_name, export_intake.EXCLUDED_SYSTEMS)
        raw = export_intake.SNAPSHOT_JSON.read_text(encoding="utf-8")
        for forbidden in ("/Users/", "/.v2t/", ".wav", ".flac", "wispr-flow-fallback"):
            self.assertNotIn(forbidden, raw)

    def test_snapshot_agrees_with_published_mac_speech_benchmarks(self) -> None:
        bench = json.loads((REPO / "docs/public/assets/benchmarks.json").read_text(encoding="utf-8"))
        mac = next(g for g in bench["groups"] if g["id"] == "mac-speech")
        by_key = {(r["set"], r["system"]): r["wer"] for r in self.snapshot["rows"]}
        mapping = {
            "Parakeet v3 · Core ML": "parakeet-v3-coreml",
            "Nemotron Unified · fp16": "nemotron-unified",
            "Qwen3-ASR 1.7B · 8-bit": "qwen3-asr-1.7b-8bit",
            "Cohere Transcribe 2B": "cohere-transcribe",
            "Parakeet Unified EN": "parakeet-unified-en",
        }
        field_to_set = {"clean": "ls-clean", "other": "ls-other", "earnings": "earnings22", "ami": "ami-sdm"}
        for row in mac["rows"]:
            sys_id = mapping[row["name"]]
            for field, set_name in field_to_set.items():
                self.assertIn((set_name, sys_id), by_key)
                self.assertAlmostEqual(by_key[(set_name, sys_id)], row[field], places=1)

    def test_exported_html_matches_snapshot_and_prerenders_values(self) -> None:
        html_text = export_intake.DOCS_INTAKE_HTML.read_text(encoding="utf-8")
        export_intake.verify_html(html_text, self.snapshot)

    def test_verify_html_rejects_mismatched_snapshot(self) -> None:
        html_text = export_intake.DOCS_INTAKE_HTML.read_text(encoding="utf-8")
        tampered = json.loads(json.dumps(self.snapshot))
        tampered["rows"][0]["wer"] = 99.99
        with self.assertRaises(AssertionError):
            export_intake.verify_html(html_text, tampered)

    def test_intake_source_stays_clean_and_wasm_compatible(self) -> None:
        src = export_intake.INTAKE_PY.read_text(encoding="utf-8")
        ast.parse(src)
        # Source keeps the empty bundle anchor (no committed base64 blob) and local grid path.
        self.assertEqual(src.count(export_intake.BUNDLE_ANCHOR), 1)
        self.assertIn("grid.score_set", src)
        self.assertIn("V2T_INTAKE_SNAPSHOT", src)
        # Native/local-only dependencies must be gated off on emscripten so Pyodide skips them.
        header = src.split("# ///", 2)[1]
        for pkg in ("polars", "kaldialign", "num2words", "regex", "numpy"):
            self.assertRegex(header, rf"{pkg}[^\"\n]*sys_platform != 'emscripten'")

    def test_docs_embed_and_links_are_wired(self) -> None:
        md = (REPO / "docs/public/benchmarks.md").read_text(encoding="utf-8")
        self.assertIn('src="../intake/"', md)
        self.assertIn('href="../intake/"', md)
        self.assertIn('href="../assets/intake-snapshot.json"', md)
        self.assertIn("{ #marimo-notebook }", md)
        self.assertIn("Open ASR Leaderboard", md)
        self.assertIn("29 September", md)
        self.assertIn("29 October 2026", md)
        faq = (REPO / "docs/public/faq.md").read_text(encoding="utf-8")
        self.assertIn("benchmarks.md#marimo-notebook", faq)
        self.assertNotIn("tracked separately", faq)
        self.assertIsNone(re.search(r"issues/121", md))

    def test_merge_prefers_fresh_disk_rerun_even_with_equal_wer_and_count(self) -> None:
        cached = [
            {
                "set": "ls-clean",
                "system": "parakeet-v3-coreml",
                "base": "parakeet-v3-coreml",
                "chunked": False,
                "mode": "offline",
                "n": 150,
                "wer": 1.68,
                "wait_p50": 0.05,
                "wait_p90": 0.09,
                "rtf": 0.008,
                "peak_gb": 0.3,
                "waits": [0.05, 0.06],
            },
            {
                "set": "earnings22-aa",
                "system": "parakeet-v3-coreml",
                "base": "parakeet-v3-coreml",
                "chunked": False,
                "mode": "offline",
                "n": 341,
                "wer": 7.15,
                "wait_p50": 0.18,
                "wait_p90": 0.35,
                "rtf": 0.009,
                "peak_gb": 0.0,
                "waits": [0.18],
            },
        ]
        rerun = [
            {
                **cached[0],
                "wait_p50": 0.08,
                "wait_p90": 0.14,
                "rtf": 0.012,
                "peak_gb": 0.45,
                "waits": [0.08, 0.10],
            },
        ]
        merged = export_intake._merge_scored_rows(cached, rerun)
        fresh = merged[("ls-clean", "parakeet-v3-coreml")]
        self.assertEqual(fresh["wait_p50"], 0.08)
        self.assertEqual(fresh["rtf"], 0.012)
        self.assertEqual(fresh["peak_gb"], 0.45)
        self.assertEqual(fresh["waits"], [0.08, 0.1])
        # Cached row for an offloaded set without fresh disk scoring is preserved.
        self.assertEqual(merged[("earnings22-aa", "parakeet-v3-coreml")]["wer"], 7.15)

    def test_measurement_window_tracks_result_mtimes_not_rescore_time(self) -> None:
        # 2026-09-29 and 2026-10-29 UTC
        t_start = 1790640000.0
        t_end = 1793232000.0
        self.assertEqual(
            export_intake._measurement_window([t_start, t_end]),
            ("2026-09-29", "2026-10-29"),
        )
        # Missing disk mtimes fall back to prior snapshot provenance or 'unknown'.
        self.assertEqual(
            export_intake._measurement_window(
                [], prior_meta={"measured_from": "2026-09-29", "measured_to": "2026-10-29"}
            ),
            ("2026-09-29", "2026-10-29"),
        )
        self.assertEqual(export_intake._measurement_window([]), ("unknown", "unknown"))

    def test_check_incomplete_cells_rejects_partial_public_runs(self) -> None:
        # Clean sets and excluded sets/systems pass.
        export_intake._check_incomplete_cells({
            "ls-clean": {},
            "wispr": {"parakeet-v3-coreml": (10, 208)},
            "ami-ihm": {"wispr-flow": (5, 150)},
        })
        # Any partial public cell fails fast rather than publishing a reduced sample.
        with self.assertRaises(SystemExit) as ctx:
            export_intake._check_incomplete_cells({
                "ami-ihm": {"parakeet-v3-coreml": (1, 150)},
            })
        self.assertIn("ami-ihm/parakeet-v3-coreml: 1/150", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
