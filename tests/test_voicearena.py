import csv
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utils/asr_grid"))
import voicearena as va


class FakeStream:
    def __init__(self, reply):
        self.reply = reply

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def get_final_message(self):
        return self.reply


class FakeClient:
    """Stands in for the Anthropic SDK: counts calls and answers from a list."""

    def __init__(self, texts, stop="end_turn"):
        self.texts, self.stop, self.calls = list(texts), stop, 0
        self.messages = SimpleNamespace(stream=self.stream)

    def stream(self, **kwargs):
        self.calls += 1
        text = self.texts.pop(0)
        return FakeStream(SimpleNamespace(
            content=[SimpleNamespace(type="text", text=text)],
            stop_reason=self.stop,
            model="fake",
            usage=SimpleNamespace(input_tokens=10, output_tokens=5),
        ))


class VertexJudgeCache(unittest.TestCase):
    def setUp(self):
        self.cache = Path(tempfile.mkdtemp()) / "cache.jsonl"

    def judge(self, client):
        return va.VertexJudge("m", "max", 100, 2, client=client, cache_path=self.cache)

    def test_duplicate_prompts_make_one_call(self):
        client = FakeClient([json.dumps({"fixed": "a"})])
        self.assertEqual(self.judge(client).fix_many(["p", "p"]), ["a", "a"])
        self.assertEqual(client.calls, 1)

    def test_a_new_judge_reuses_cached_answers(self):
        self.judge(FakeClient([json.dumps({"fixed": "a"})])).fix("p")
        client = FakeClient([])
        self.assertEqual(self.judge(client).fix("p"), "a")
        self.assertEqual(client.calls, 0)

    def test_an_unusable_answer_is_retried_next_time(self):
        self.assertIsNone(self.judge(FakeClient(["{}"], stop="max_tokens")).fix("p"))
        client = FakeClient([json.dumps({"fixed": "b"})])
        self.assertEqual(self.judge(client).fix("p"), "b")
        self.assertEqual(client.calls, 1)


class Summarise(unittest.TestCase):
    def write(self, rows):
        path = Path(tempfile.mkdtemp()) / "scored.csv"
        with open(path, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=list(rows[0]))
            w.writeheader()
            w.writerows(rows)
        return path

    def test_counts_zero_edit_drafts_and_pools_amend(self):
        s = va.summarise(self.write([
            {"v2t_raw_edits": "0", "v2t_raw_chars": "10", "v2t_clean_edits": "0", "v2t_clean_chars": "10"},
            {"v2t_raw_edits": "3", "v2t_raw_chars": "30", "v2t_clean_edits": "0", "v2t_clean_chars": "30"},
        ]))
        self.assertEqual(s["v2t_raw"]["ZER"], 0.5)
        self.assertAlmostEqual(s["v2t_raw"]["AMEND"], 3 / 40)
        self.assertEqual(s["clean_minus_raw_ZER"][0], 0.5)

    def test_a_column_with_no_scored_drafts_reports_none(self):
        s = va.summarise(self.write([
            {"v2t_raw_edits": "", "v2t_raw_chars": "", "v2t_clean_edits": "1", "v2t_clean_chars": "10"},
        ]))
        self.assertIsNone(s["v2t_raw"]["ZER"])
        self.assertEqual(s["v2t_raw"]["failed"], 1)
        self.assertEqual(s["clean_minus_raw_ZER"], (None, None))


if __name__ == "__main__":
    unittest.main()
