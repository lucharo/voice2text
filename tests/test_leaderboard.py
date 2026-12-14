"""The dictation leaderboard (utils/asr_grid/leaderboard.py): which setups it scores, under which
kind, and its Pareto front, on a fake Voice Arena folder."""

import csv
import json
import shutil
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utils/asr_grid"))
import leaderboard as lb
import voicearena as va

FIELDS = ["id", "domain", "spoken_text", "intended_text", "v2t_raw", "v2t_clean", "stt_s", "cleanup_s"]


def write(path: Path, rows: list[dict]) -> None:
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=FIELDS)
        w.writeheader()
        w.writerows(rows)


def row(i: int, raw: str, clean: str, stt: float = 0.2, cleanup: float = 0.1) -> dict:
    return {"id": f"c{i}", "domain": "d", "spoken_text": "so um we ship it", "intended_text": "So we ship it.",
            "v2t_raw": raw, "v2t_clean": clean, "stt_s": stt, "cleanup_s": cleanup}


class Board(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        patch = unittest.mock.patch.object(va, "ROOT", self.root)
        patch.start()
        self.addCleanup(patch.stop)

    def test_a_cleanup_run_gives_the_raw_arm_and_a_hybrid_arm(self):
        write(self.root / "data-asr-parakeet-v3-coreml+casual@0.8b.csv",
              [row(1, "so we shipped it", "So we ship it."), row(2, "so we ship it", "So we ship it.")])
        arms = lb.arms(proxy=True)
        self.assertEqual([(a["run"], a["kind"]) for a in arms], [(None, "asr"), ("casual@0.8b", "hybrid")])
        raw, hybrid = arms
        self.assertEqual((raw["ZER"], hybrid["ZER"]), (0.5, 1.0))
        self.assertAlmostEqual(hybrid["wait"], 0.3)
        self.assertAlmostEqual(hybrid["gb"], 0.633 + 0.625)
        self.assertEqual(hybrid["base"], raw["label"])

    def test_a_clean_mode_model_alone_is_its_own_kind_and_with_cleanup_is_hybrid(self):
        write(self.root / "data-asr-cohere-transcribe-2-nano-clean+casual@0.8b.csv", [row(1, "So we ship it.", "So we ship it.")])
        self.assertEqual([a["kind"] for a in lb.arms(proxy=True)], ["clean", "hybrid"])

    def test_a_system_with_no_cleanup_run_yet_still_shows_alone_in_the_stand_in(self):
        write(self.root / "data-asr-whisper-turbo.csv", [row(1, "So we ship it.", "So we ship it.")])
        self.assertEqual([(a["system"], a["run"]) for a in lb.arms(proxy=True)], [("whisper-turbo", None)])

    def test_judged_arms_need_the_judges_scores(self):
        write(self.root / "data-asr-parakeet-v3-coreml+casual@0.8b.csv", [row(1, "a", "b")])
        self.assertEqual(lb.arms(proxy=False), [])

    def scored(self, name: str, rows: list[dict], edits: list[tuple[str, str]]) -> None:
        """A judge's scored csv for these drafts: each one's (raw, clean) edit counts, "" for an
        unscored one, beside the drafts it judged, as voicearena.py writes them."""
        extra = ["v2t_raw_edits", "v2t_raw_chars", "v2t_clean_edits", "v2t_clean_chars"]
        with open(self.root / name, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=FIELDS + extra)
            w.writeheader()
            w.writerows({**r, "v2t_raw_edits": e_raw, "v2t_raw_chars": "10", "v2t_clean_edits": e_clean,
                         "v2t_clean_chars": "10"} for r, (e_raw, e_clean) in zip(rows, edits))

    def test_a_judged_setup_with_an_unscored_draft_is_left_out(self):
        rows = [row(1, "a", "b"), row(2, "a", "b")]
        write(self.root / "data-asr-parakeet-v3-coreml+casual@0.8b.csv", rows)
        self.scored("scored-asr-parakeet-v3-coreml+casual@0.8b.csv", rows, [("0", "0"), ("1", "")])
        with unittest.mock.patch("sys.stderr"):
            arms = lb.arms(proxy=False)
        self.assertEqual([(a["run"], a["ZER"]) for a in arms], [(None, 0.5)])

    def test_a_speech_model_judged_alone_shows_without_a_cleanup_run(self):
        rows = [row(1, "a", "a"), row(2, "a", "a")]
        write(self.root / "data-asr-whisper-turbo.csv", rows)
        self.scored("scored-asr-whisper-turbo.csv", rows, [("0", "0"), ("2", "2")])
        self.assertEqual([(a["system"], a["run"], a["ZER"]) for a in lb.arms(proxy=False)],
                         [("whisper-turbo", None, 0.5)])

    def test_a_cleanup_rerun_after_judging_leaves_out_only_its_stale_cleanup_arm(self):
        judged = [row(1, "a", "b"), row(2, "a", "b")]
        self.scored("scored-asr-parakeet-v3-coreml+casual@0.8b.csv", judged, [("0", "0"), ("1", "0")])
        write(self.root / "data-asr-parakeet-v3-coreml+casual@0.8b.csv", [row(1, "a", "b"), row(2, "a", "new")])

        with unittest.mock.patch("sys.stderr"):
            arms = lb.arms(proxy=False)

        self.assertEqual([(a["run"], a["ZER"]) for a in arms], [(None, 0.5)])

    def test_a_cleanup_export_of_older_speech_drafts_is_left_out(self):
        old = [row(1, "a", "b"), row(2, "a", "b")]
        write(self.root / "data-asr-parakeet-v3-coreml+casual@0.8b.csv", old)
        self.scored("scored-asr-parakeet-v3-coreml+casual@0.8b.csv", old, [("0", "0"), ("1", "0")])
        rerun = [row(1, "a", ""), row(2, "rerun", "")]
        write(self.root / "data-asr-parakeet-v3-coreml.csv", rerun)
        self.scored("scored-asr-parakeet-v3-coreml.csv", rerun, [("0", "0"), ("0", "0")])

        with unittest.mock.patch("sys.stderr"):
            arms = lb.arms(proxy=False)

        self.assertEqual([(a["run"], a["ZER"]) for a in arms], [(None, 1.0)])

    def test_a_speech_model_rerun_with_the_same_text_updates_both_waits(self):
        export = [row(1, "a", "b", stt=0.5, cleanup=0.1), row(2, "a", "b", stt=0.5, cleanup=0.1)]
        write(self.root / "data-asr-parakeet-v3-coreml+casual@0.8b.csv", export)
        write(self.root / "data-asr-parakeet-v3-coreml.csv", [row(1, "a", "a", stt=0.2), row(2, "a", "a", stt=0.2)])

        raw, hybrid = lb.arms(proxy=True)

        self.assertAlmostEqual(raw["wait"], 0.2)
        self.assertAlmostEqual(hybrid["wait"], 0.3)

    def test_setups_judged_by_another_judge_are_left_out_and_the_figure_names_the_judge(self):
        for system in ("whisper-turbo", "parakeet-v3-coreml", "cohere-transcribe-2-nano"):
            rows = [row(1, "a", "a")]
            write(self.root / f"data-asr-{system}.csv", rows)
            self.scored(f"scored-asr-{system}.csv", rows, [("0", "0")])
        (self.root / "scored-asr-whisper-turbo.csv.judge.json").write_text(
            json.dumps({"model": "claude-other", "effort": "low"}))

        with unittest.mock.patch("sys.stderr"):
            arms = lb.arms(proxy=False)

        self.assertEqual(sorted(a["system"] for a in arms), ["cohere-transcribe-2-nano", "parakeet-v3-coreml"])
        self.assertEqual(lb.judge_label(arms), "Voice Arena's AMEND judge (Claude Opus 5.5, max effort)")

    def test_a_speech_model_keeps_its_own_scores_when_its_cleanup_had_another_judge(self):
        rows = [row(1, "a", "b"), row(2, "a", "b")]
        write(self.root / "data-asr-parakeet-v3-coreml+casual@0.8b.csv", rows)
        self.scored("scored-asr-parakeet-v3-coreml+casual@0.8b.csv", rows, [("1", "0"), ("1", "0")])
        (self.root / "scored-asr-parakeet-v3-coreml+casual@0.8b.csv.judge.json").write_text(
            json.dumps({"model": "claude-other", "effort": "low"}))
        for system in ("parakeet-v3-coreml", "cohere-transcribe-2-nano", "whisper-turbo"):
            write(self.root / f"data-asr-{system}.csv", rows)
            self.scored(f"scored-asr-{system}.csv", rows, [("0", "0"), ("0", "0")])

        with unittest.mock.patch("sys.stderr"):
            arms = lb.arms(proxy=False)

        self.assertEqual([(a["system"], a["run"], a["ZER"]) for a in arms],
                         [("parakeet-v3-coreml", None, 1.0), ("cohere-transcribe-2-nano", None, 1.0),
                          ("whisper-turbo", None, 1.0)])

    def test_a_speech_model_rerun_after_judging_is_left_out(self):
        self.scored("scored-asr-whisper-turbo.csv", [row(1, "a", "a")], [("0", "0")])
        write(self.root / "data-asr-whisper-turbo.csv", [row(1, "changed", "changed")])

        with unittest.mock.patch("sys.stderr"):
            arms = lb.arms(proxy=False)

        self.assertEqual(arms, [])

    def test_the_front_keeps_only_setups_no_other_beats_on_both_axes(self):
        pts = [{"wait": 0.1, "ZER": 0.4}, {"wait": 0.2, "ZER": 0.5}, {"wait": 0.3, "ZER": 0.45},
               {"wait": 0.4, "ZER": 0.6}]
        self.assertEqual([p["ZER"] for p in lb.front(pts, "wait")], [0.4, 0.5, 0.6])

    def test_the_stand_in_counts_a_normalised_match_as_needing_no_edit(self):
        s = lb.proxy_summary([row(1, "so we ship it", "So we ship it."), row(2, "so we shipped it", "So, we shipped it")])
        self.assertEqual((s["v2t_raw"]["ZER"], s["v2t_clean"]["ZER"]), (0.5, 0.5))


if __name__ == "__main__":
    unittest.main()
