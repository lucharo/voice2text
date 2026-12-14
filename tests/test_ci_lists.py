"""Every test module runs in CI and in `just check`.

The two lists are written out by hand, so a new tests/test_*.py file can be left out of either one and never run
(tests.test_apple_cleanup ran only locally, and tests.test_cleanup_hillclimb only in CI, until 14 Dec 2026).
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# Run in their own CI step with their own dependencies.
SEPARATE = {"test_asc"}


def listed(text: str) -> set[str]:
    return set(re.findall(r"\btests\.(test_\w+)", text))


class TestListsCoverEveryModule(unittest.TestCase):
    def setUp(self) -> None:
        self.modules = {p.stem for p in (ROOT / "tests").glob("test_*.py")} - SEPARATE

    def test_ci_runs_every_module(self) -> None:
        workflow = (ROOT / ".github" / "workflows" / "check.yml").read_text()
        self.assertEqual(sorted(self.modules - listed(workflow)), [], "add these to check.yml's unittest line")

    def test_just_check_runs_every_module(self) -> None:
        justfile = (ROOT / "justfile").read_text()
        check = justfile.split("\ncheck:", 1)[1].split("\n\n", 1)[0]
        self.assertEqual(sorted(self.modules - listed(check)), [], "add these to the justfile's check recipe")


if __name__ == "__main__":
    unittest.main()
