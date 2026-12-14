"""ios/tools/kb_local_dictation.py keeps only one phone run's in-keyboard dictation lines (#243)."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "kb_local_dictation", Path(__file__).resolve().parents[1] / "ios/tools/kb_local_dictation.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


def write(path, rows):
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))


class LinesSinceTests(unittest.TestCase):
    def test_keeps_only_lines_after_the_runs_first_appear(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            # the older file holds an earlier run, on a boot clock larger than today's (the phone rebooted since)
            write(folder / "keyboard.1.jsonl", [
                {"t": 509000000, "e": "appear", "wall": "2026-11-12T16:52:46Z"},
                {"t": 509000100, "e": "local-dictation", "audio_s": 1.0},
            ])
            write(folder / "keyboard.jsonl", [
                {"t": 102000000, "e": "appear", "wall": "2026-12-02T14:50:00Z"},
                {"t": 102000100, "e": "local-dictation", "audio_s": 2.0},  # before this run began
                {"t": 102100000, "e": "appear", "wall": "2026-12-02T14:55:48Z"},
                {"t": 102100100, "e": "local-dictation-load", "load_s": 22.3},
                {"t": 102100200, "e": "dictation-state", "state": "listening"},
                {"t": 102100300, "e": "local-dictation", "audio_s": 10.4},
            ])

            kept = mod.lines_since(folder, "2026-12-02T14:55:05Z")

        self.assertEqual(kept, [
            {"t": 102100100, "e": "local-dictation-load", "load_s": 22.3},
            {"t": 102100300, "e": "local-dictation", "audio_s": 10.4},
        ])


if __name__ == "__main__":
    unittest.main()
