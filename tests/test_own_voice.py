"""Scoring on the maintainer's own voice: which dictations count, and the paired scores."""

import contextlib
import io
import json
import math
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from unittest import mock

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "utils/asr_grid"))
import grid  # noqa: E402
import own_voice  # noqa: E402


def write(path: Path, rows: list[dict]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))


class PairedTest(unittest.TestCase):
    def test_a_small_steady_gap_is_real_though_the_separate_intervals_overlap(self):
        words = [20] * 100
        default = [i % 10 for i in range(100)]
        better = [e - (i % 3 == 0 and e > 0) for i, e in enumerate(default)]

        change, low, high = grid.paired(better, default, words)

        self.assertAlmostEqual(change, (sum(better) - sum(default)) / 2000)
        self.assertLess(high, 0)
        self.assertGreater(
            grid.interval(list(zip(better, words)))[1], grid.interval(list(zip(default, words)))[0]
        )

    def test_one_clip_has_a_difference_and_no_interval(self):
        change, low, high = grid.paired([1], [3], [10])

        self.assertAlmostEqual(change, -0.2)
        self.assertTrue(math.isnan(low) and math.isnan(high))
        self.assertEqual(grid.points((change, low, high)), "–")

    def test_the_report_compares_each_system_with_the_default(self):
        with tempfile.TemporaryDirectory() as tmp:
            sets, results = Path(tmp, "sets"), Path(tmp, "results")
            ids = [f"c{i}" for i in range(20)]
            write(sets / "s.jsonl", [{"id": i, "lang": "en", "text": "one red dog ran", "duration_s": 2} for i in ids])
            cells = {grid.DEFAULT: "one red dog", "whisper-turbo": "one red dog ran"}
            for system, text in cells.items():
                write(results / "s" / f"{system}.jsonl", [{"id": i, "offline": text, "offline_s": 0.1} for i in ids])
            with mock.patch.multiple(grid, SETS=sets, RESULTS=results):
                rows = {r["system"]: r["vs_default"] for r in grid.score_set("s")}

        self.assertEqual(rows, {grid.DEFAULT: None, "whisper-turbo": (-0.25, -0.25, -0.25)})


class OwnVoiceTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        for patch in (
            mock.patch.object(own_voice, "HOME", self.home / "own"),
            mock.patch.multiple(grid, GRID=self.home / "g", SETS=self.home / "g/sets", RESULTS=self.home / "g/results"),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    def run_main(self, *argv: str) -> tuple[str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            own_voice.main(list(argv))
        return out.getvalue(), err.getvalue()


class ClipsTest(OwnVoiceTest):
    def test_cancelled_near_empty_and_soundless_ones_are_dropped_and_the_grid_gets_no_text(self):
        said = "one two three four five"
        write(self.home / "own/raw/wispr.jsonl", [
            {"id": "kept", "asrText": said, "status": "formatted"},
            {"id": "cancelled", "asrText": said, "status": "dismissed"},
            {"id": "short", "asrText": "one two three four", "status": "formatted"},
            {"id": "empty", "asrText": None, "status": "formatted"},
            {"id": "soundless", "asrText": said, "status": "formatted"},
        ])
        (self.home / "own/raw/wispr").mkdir()
        for cid in ("kept", "cancelled", "short", "empty"):
            with wave.open(str(self.home / f"own/raw/wispr/{cid}.wav"), "wb") as w:
                w.setparams((1, 2, 16000, 0, "NONE", None))
                w.writeframes(bytes(2 * 8000))

        self.run_main("clips")

        clip = {"id": "kept", "duration_s": 0.5, "lang": "en"}
        self.assertEqual(grid.read_jsonl(self.home / "own/clips.jsonl"), [{**clip, "text": said}])
        path = str(self.home / "own/raw/wispr/kept.wav")
        self.assertEqual(grid.read_jsonl(self.home / "g/sets/own-voice.jsonl"), [{**clip, "path": path, "text": None}])
        self.assertEqual((self.home / "own/clips.jsonl").stat().st_mode & 0o777, 0o600)


class PiecesTest(OwnVoiceTest):
    def test_a_piece_ends_at_the_quiet_moment_near_12_s_and_a_short_tail_is_padded(self):
        audio = np.full(16000 * 11 + 1600 + 4000, 0.5, np.float32)
        audio[16000 * 11 : 16000 * 11 + 1600] = 0  # 0.1 s of quiet at 11 s
        long = np.concatenate([audio, np.full(16000 * 8, 0.5, np.float32)])

        self.assertEqual([len(p) for p in own_voice.cut_pieces(long)], [16000 * 11 + 800, 16000 * 8 + 4800])
        self.assertEqual([len(p) for p in own_voice.cut_pieces(audio)], [len(audio)])
        tail = np.full(int(16000 * 14.9), 0.5, np.float32)
        tail[-1600:] = 0  # the quietest moment is the last 0.1 s, which leaves 0.05 s over
        self.assertEqual([len(p) for p in own_voice.cut_pieces(tail)], [len(tail) - 800, 8000])

    def test_a_dictation_under_14_9_s_is_one_piece_as_long_as_it_was(self):
        for samples in (4000, 16000 * 149 // 10 - 1):
            self.assertEqual([len(p) for p in own_voice.cut_pieces(np.full(samples, 0.5, np.float32))], [samples])

    def test_a_later_moment_must_be_clearly_quieter_to_win(self):
        audio = np.full(16000 * 20, 0.5, np.float32)
        audio[16000 * 10 : 16000 * 10 + 1600] = 1e-3
        audio[16000 * 13 : 16000 * 13 + 1600] = 1e-3 - 1e-10  # quieter, by less than rounding can tell
        self.assertEqual(own_voice.cut_point(audio), 16000 * 10 + 800)

        audio[16000 * 13 : 16000 * 13 + 1600] = 9e-4
        self.assertEqual(own_voice.cut_point(audio), 16000 * 13 + 800)

    def test_a_dictation_scores_as_its_pieces_joined_and_needs_them_all(self):
        write(grid.SETS / f"{own_voice.PIECES}.jsonl", [{"id": i} for i in ("a_000", "a_001", "a_002", "b_000", "b_001")])
        write(grid.RESULTS / own_voice.PIECES / f"{grid.DEFAULT}.jsonl", [
            {"id": "a_001", "offline": ""}, {"id": "a_002", "offline": " then this "}, {"id": "a_000", "offline": "first that"},
            {"id": "b_000", "offline": "half of it"},
        ])

        self.assertEqual(own_voice.results(grid.DEFAULT, own_voice.PIECES), {"a": "first that then this"})


class ScoreTest(OwnVoiceTest):
    def setUp(self):
        super().setUp()
        write(self.home / "own/clips.jsonl", [
            {"id": "a", "lang": "en", "text": "ask Claude Code first"}, {"id": "b", "lang": "en", "text": "then ask Claude"},
        ])
        (self.home / "own/dictionary.txt").write_text("# names\nClaude\nClaude Code\nclot => Claude\n")
        self.cell(grid.DEFAULT, a="ask cloud code first", b="then ask C L O T")
        self.cell("whisper-turbo", a="ask Claude Code first", b="then ask Claude")

    def cell(self, system: str, **texts: str) -> None:
        write(grid.RESULTS / own_voice.SET / f"{system}.jsonl", [{"id": i, "offline": t} for i, t in texts.items()])

    def test_each_model_is_scored_after_his_replacements_against_the_default(self):
        rows = json.loads(self.run_main("score", "--json")[0])

        shown = [
            {k: r[k] for k in ("system", "clips", "words", "term_uses", "wer", "wer_raw", "terms", "no_edit")} for r in rows
        ]
        self.assertEqual(shown, [
            {"system": "whisper-turbo", "clips": 2, "words": 7, "term_uses": 2,
             "wer": 0, "wer_raw": 0, "terms": 1, "no_edit": 1},
            {"system": grid.DEFAULT, "clips": 2, "words": 7, "term_uses": 2,
             "wer": 1 / 7, "wer_raw": 2 / 7, "terms": 0.5, "no_edit": 0.5},
        ])
        self.assertAlmostEqual(rows[0]["wer_vs_default"][0], -1 / 7)

    def test_the_printed_report_names_the_default_and_shows_each_change_from_it(self):
        intro, _, _, _, best, default = self.run_main("score")[0].splitlines()

        self.assertIn(f"the change from {grid.DEFAULT} in points", intro)
        self.assertTrue(best.startswith("| whisper-turbo | 0.0% | -14.29 ("), best)
        self.assertTrue(default.startswith(f"| {grid.DEFAULT} (default) | 14.3% | – | 50.0% | – |"), default)

    def test_a_model_that_missed_a_clip_is_named_and_left_out(self):
        self.cell("whisper-turbo", a="ask Claude Code first")

        out, err = self.run_main("score", "--json")

        self.assertEqual([r["system"] for r in json.loads(out)], [grid.DEFAULT])
        self.assertIn("whisper-turbo is missing 1 of 2", err)

    def test_the_pieces_are_scored_from_their_own_results(self):
        write(grid.SETS / f"{own_voice.PIECES}.jsonl", [{"id": i} for i in ("a_000", "a_001", "b_000")])
        write(grid.RESULTS / own_voice.PIECES / f"{grid.DEFAULT}.jsonl", [
            {"id": "a_000", "offline": "ask Claude"}, {"id": "a_001", "offline": "Code first"}, {"id": "b_000", "offline": "then ask Claude"},
        ])

        rows = json.loads(self.run_main("score", "--pieces", "--json")[0])

        self.assertEqual([(r["system"], r["wer"]) for r in rows], [(grid.DEFAULT, 0)])

    def test_a_longer_term_uses_up_its_words_and_an_unsaid_one_is_counted(self):
        terms = ["Claude", "Claude Code"]

        self.assertEqual(own_voice.term_hits("ask Claude Code", "ask claude code", terms), (1, 1, 0))
        self.assertEqual(own_voice.term_hits("ask Claude Code", "ask Claude coat", terms), (0, 1, 1))
        self.assertEqual(own_voice.term_hits("ask the cloud", "ask the Claude", terms), (0, 0, 1))


if __name__ == "__main__":
    unittest.main()
