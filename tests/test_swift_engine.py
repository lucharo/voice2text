"""The Swift engine test tool (utils/swift_engine): its golden file still says what Python does."""

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utils/swift_engine"))

import golden  # noqa: E402


class GoldenTest(unittest.TestCase):
    def test_golden_file_matches_python(self):
        self.assertEqual(json.loads(golden.GOLDEN.read_text()), json.loads(json.dumps(golden.golden())))


if __name__ == "__main__":
    unittest.main()
