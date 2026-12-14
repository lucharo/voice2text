import csv
import json
import os
import sys
import tempfile
import unittest
from unittest import mock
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
        self.models = getattr(self, "models", []) + [kwargs["model"]]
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


    def test_another_route_sends_its_own_model_name_and_shares_the_cache(self):
        client = FakeClient([json.dumps({"fixed": "a"})])
        va.VertexJudge("claude-opus-5-5", "max", 100, 2, client=client, cache_path=self.cache,
                       wire_model="anthropic/claude-opus-5.5").fix("p")
        self.assertEqual(client.models, ["anthropic/claude-opus-5.5"])
        again = FakeClient([])
        self.assertEqual(va.VertexJudge("claude-opus-5-5", "max", 100, 2, client=again, cache_path=self.cache).fix("p"), "a")
        self.assertEqual(again.calls, 0)

    def test_the_subscription_route_reads_claude_codes_structured_answer(self):
        sent = []

        def run(cmd, input, **kw):
            sent.append((cmd, input, kw["env"]))
            out = {"subtype": "success", "stop_reason": "tool_use", "structured_output": {"fixed": " a "},
                   "usage": {"input_tokens": 2, "cache_creation_input_tokens": 1000, "output_tokens": 7},
                   "modelUsage": {"claude-opus-5-5": {}}}
            return SimpleNamespace(returncode=0, stdout=json.dumps(out), stderr="")

        with mock.patch.dict(os.environ, {"CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "x"}):
            judge = va.SubscriptionJudge("claude-opus-5-5", "max", 2, cache_path=self.cache, run=run)
            self.assertEqual(judge.fix("p"), "a")
        cmd, prompt, env = sent[0]
        self.assertEqual((cmd[cmd.index("--model") + 1], cmd[cmd.index("--effort") + 1], prompt),
                         ("claude-opus-5-5", "max", "p"))
        self.assertNotIn("CLAUDECODE", env)
        self.assertNotIn("CLAUDE_CODE_SESSION_ID", env)
        rec = json.loads(self.cache.read_text())
        self.assertEqual((rec["route"], rec["input_tokens"], rec["output_tokens"]), ("claude-code", 1002, 7))
        # the API routes reuse the subscription's answer for the same prompt
        again = FakeClient([])
        self.assertEqual(va.VertexJudge("claude-opus-5-5", "max", 100, 2, client=again, cache_path=self.cache).fix("p"), "a")
        self.assertEqual(again.calls, 0)

    def test_a_failed_claude_code_run_is_retried_then_left_unscored(self):
        def run(cmd, input, **kw):
            return SimpleNamespace(returncode=1, stdout="", stderr="rate limited")

        judge = va.SubscriptionJudge("claude-opus-5-5", "max", 2, cache_path=self.cache, run=run)
        with mock.patch.object(va.time, "sleep"):
            self.assertIsNone(judge.fix("p"))
        self.assertFalse(self.cache.exists())

    def test_openrouter_names_anthropic_models_with_a_dot(self):
        self.assertEqual(va.openrouter_model("claude-opus-5-5"), "anthropic/claude-opus-5.5")
        self.assertEqual(va.openrouter_model("claude-sonnet-5"), "anthropic/claude-sonnet-5")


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


class JudgeProvenance(unittest.TestCase):
    def test_a_judge_run_records_its_model_and_effort_beside_the_scores(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: [f.unlink() for f in root.iterdir()] and root.rmdir())
        frame = SimpleNamespace(head=lambda n: frame, to_csv=lambda path, index: Path(path).write_text("id\n"))
        fakes = {
            "pandas": SimpleNamespace(read_csv=lambda *a, **k: frame),
            "amend": SimpleNamespace(),
            "amend.api": SimpleNamespace(score_dataframe=lambda df, cols, judge, retries: frame),
            "amend.judge": SimpleNamespace(Judge=lambda **k: object()),
        }
        args = SimpleNamespace(limit=None, data="data-asr-x.csv", provider="anthropic", model="claude-x",
                               effort="high", max_tokens=1, workers=1, retries=0)

        with mock.patch.dict(sys.modules, fakes), mock.patch.object(va, "ROOT", root), \
                mock.patch("builtins.print"):
            va.cmd_judge(args)

        side = json.loads((root / "scored-asr-x.csv.judge.json").read_text())
        self.assertEqual(side, {"model": "claude-x", "effort": "high"})

