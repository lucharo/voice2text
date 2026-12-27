"""`grid.py race` with `<system>@<git ref>`: a system through v2t's code at an older commit."""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "utils/asr_grid"))
import grid  # noqa: E402


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout.strip()


class AtRefTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        """A repository whose one commit holds the installed v2t, as this one's did up to 0.9.1."""
        import v2t

        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.repo = Path(folder.name)
        shutil.copytree(Path(v2t.__file__).parent, cls.repo / "v2t", ignore=shutil.ignore_patterns("__pycache__", "native"))
        git(cls.repo, "init", "-q")
        git(cls.repo, "add", "v2t")
        git(cls.repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgSign=false", "commit", "-q", "-m", "v2t")
        repo = mock.patch.object(grid, "REPO", cls.repo)
        repo.start()
        cls.addClassCleanup(repo.stop)

    def test_a_ref_needs_a_throwaway_v2t_home(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("V2T_HOME", None)

            with self.assertRaises(SystemExit):
                grid.v2t_at("HEAD")

    def test_a_ref_imports_that_commits_v2t_as_its_own_package(self):
        with tempfile.TemporaryDirectory() as home, mock.patch.dict(os.environ, {"V2T_HOME": home}):
            name = grid.v2t_at("HEAD")
            again = grid.v2t_at("HEAD")

            coreml = __import__(f"{name}.coreml", fromlist=["CoreMLParakeet"])
            self.assertEqual(name, f"v2t_{git(self.repo, 'rev-parse', 'HEAD')[:12]}")
            self.assertEqual(again, name)
            self.assertEqual(Path(coreml.__file__).parent, Path(home) / "v2t-at" / name)
            self.assertTrue(hasattr(coreml, "CoreMLParakeet"))
            self.assertFalse((Path(home) / "v2t-at" / f"{name}.partial").exists())

    def test_both_versions_read_array_memory_once_both_are_loaded(self):
        import numpy as np

        from v2t import backends

        with tempfile.TemporaryDirectory() as home, mock.patch.dict(os.environ, {"V2T_HOME": home}):
            old = __import__(f"{grid.v2t_at('HEAD')}.backends", fromlist=["buffer_spans"])
            array = np.zeros(8, dtype=np.float32)

            spans = (backends.buffer_spans([array]), old.buffer_spans([array]))

        self.assertEqual(spans[0], [(array.ctypes.data, 32)])
        self.assertEqual(spans[1], spans[0])

    def test_a_ref_with_a_slash_is_pinned_to_its_commit_for_file_names(self):
        sha = "a" * 40
        with mock.patch.object(grid, "commit_of", return_value=sha) as commit_of:
            pinned = grid.pinned_system("parakeet-v3-coreml@origin/main")

        commit_of.assert_called_once_with("origin/main")
        self.assertEqual(pinned, f"parakeet-v3-coreml@{sha}")
        self.assertEqual(grid.pinned_system("parakeet-v3-coreml"), "parakeet-v3-coreml")

    def test_a_ref_keeps_its_systems_mode(self):
        self.assertEqual(grid.mode_of("parakeet-v3-coreml@668fb2f"), "offline")
        self.assertEqual(grid.split_system("bark-3.0-pro-coreml@abc"), ("bark-3.0-pro-coreml", "abc"))
        self.assertEqual(grid.split_system("parakeet-v3"), ("parakeet-v3", ""))

    def test_race_refuses_a_ref_on_a_system_v2t_does_not_run_through_coreml(self):
        clip = {"id": "a", "path": "a.flac", "duration_s": 1.0, "lang": "en"}
        with (
            mock.patch.object(grid, "read_jsonl", return_value=[clip]),
            mock.patch.object(grid, "_bench_mod"),
        ):
            with self.assertRaises(SystemExit) as raised:
                grid.race(["parakeet-v3@HEAD"], "ls-clean", None, "t")

        self.assertIn("only parakeet-coreml", str(raised.exception))

    def test_race_refuses_a_swift_engine_with_other_windows_than_python(self):
        python, old, swift = "parakeet-v3-coreml", "parakeet-v3-coreml@abc", "parakeet-v3-swift"

        def check(**windows):
            grid.check_same_windows({s: mock.Mock(windows=n) for s, n in zip((python, old, swift), windows.values()) if n is not None})

        check(python=2, old=2, swift=2)
        check(python=2, old=0, swift=None)  # what a race of two commits may be about
        for different in ({"python": 0, "old": None, "swift": 2}, {"python": None, "old": 0, "swift": 2}):
            with self.subTest(different), self.assertRaises(SystemExit) as raised:
                check(**different)
            self.assertIn("'parakeet-v3-swift': 2", str(raised.exception))

    def test_race_checks_the_windows_before_it_times_anything(self):
        clip = {"id": "a", "path": "a.flac", "duration_s": 1.0, "lang": "en"}

        def loaded(windows):
            return lambda *_: mock.Mock(windows=windows, run=mock.Mock(side_effect=AssertionError("it raced")))

        with (
            mock.patch.object(grid, "read_jsonl", return_value=[clip]),
            mock.patch.object(grid, "_bench_mod"),
            mock.patch.object(grid, "machine_state", return_value=""),
            mock.patch.dict(grid.RUNTIMES, {"parakeet-coreml": loaded(0), "swift-engine": loaded(2)}),
            self.assertRaises(SystemExit),
        ):
            grid.race(["parakeet-v3-coreml", "parakeet-v3-swift"], "ls-clean", None, "t")


if __name__ == "__main__":
    unittest.main()
