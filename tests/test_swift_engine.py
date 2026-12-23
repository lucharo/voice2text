"""The Swift engine (engine/): its golden files still say what Python does."""

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "engine"))

import golden  # noqa: E402
import golden_commands  # noqa: E402
import golden_store  # noqa: E402


class GoldenTest(unittest.TestCase):
    def test_golden_files_match_python(self):
        for script in (golden, golden_commands, golden_store):
            with self.subTest(script.GOLDEN):
                self.assertEqual(json.loads(script.GOLDEN.read_text()), json.loads(json.dumps(script.golden())))


if __name__ == "__main__":
    unittest.main()
