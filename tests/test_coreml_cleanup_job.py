"""The #343 iPhone job builder and scorer: the Core ML prompt fits its budget, speed is paired by dictation."""
import json
import sys
import tempfile
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1] / "utils/phone_bench/tools"
sys.path.insert(0, str(TOOLS))
import coreml_cleanup_job as job  # noqa: E402
import score_cleanup_job as score  # noqa: E402


class WordTokenizer:
    """One token per word, with a chat template that just joins the turns."""

    def encode(self, text):
        return text.split()

    def apply_chat_template(self, msgs, tokenize=False, add_generation_prompt=False):
        return " ".join(m["content"] for m in msgs)


class ChatPrompt(unittest.TestCase):
    def test_examples_stop_at_the_first_that_would_pass_the_budget(self):
        tok = WordTokenizer()
        system = len(tok.encode(job.backends.PROMPTS["casual"]))
        ex = job.backends.EXAMPLES["casual"]
        two = sum(len(tok.encode(r)) + len(tok.encode(c)) for r, c in ex[:2])

        chat, n = job.chat_prompt(tok, system + two)

        self.assertEqual(chat["examples"], [list(e) for e in ex[:2]])
        self.assertEqual(n, system + two)

    def test_a_budget_below_the_rules_keeps_the_rules_and_no_examples(self):
        chat, _ = job.chat_prompt(WordTokenizer(), 10)

        self.assertEqual(chat, {"system": job.backends.PROMPTS["casual"], "examples": []})


class Paired(unittest.TestCase):
    def test_ratio_and_wins_count_only_dictations_both_arms_finished(self):
        def row(*s):
            return {"chunk_in": ["t"] * len(s), "chunk_s": list(s)}

        a = {"x": row(1.0, 1.0), "y": row(4.0), "z": row(9.0)}
        b = {"x": row(0.5, 0.5), "y": row(6.0)}

        self.assertEqual(score.paired(a, b), {"n": 2, "ratio_p50": 1.0, "faster": 1})

    def test_a_row_without_chunk_times_counts_its_whole_time(self):
        self.assertEqual(score.secs({"s": 2.5}), 2.5)

    def test_a_dictation_the_arm_failed_on_is_not_compared(self):
        a = {"x": {"chunk_in": ["a"], "chunk_s": [1.0]}, "y": {"chunk_in": ["b"], "chunk_s": [1.0]}}
        b = {"x": {"chunk_in": ["a"], "chunk_s": [0.5]}, "y": {"errors": ["boom"], "s": 0.01}}

        self.assertEqual(score.paired(a, b), {"n": 1, "ratio_p50": 0.5, "faster": 1})


class Percentiles(unittest.TestCase):
    def test_median_averages_the_middle_pair_and_p90_is_nearest_rank(self):
        self.assertEqual(score.pct([1, 100], 0.5), 50.5)
        self.assertEqual(score.pct(list(range(1, 11)), 0.9), 9)
        self.assertIsNone(score.pct([], 0.9))


class ScoreArm(unittest.TestCase):
    INPUTS = {"x": {"chunks": ["so um we ship it"]}, "y": {"chunks": ["call me at noon"]}}

    def test_a_failed_dictation_keeps_its_words_and_counts_as_failed(self):
        rows = {"x": {"chunk_in": ["so um we ship it"], "chunk_out": ["So we ship it."], "chunk_s": [1.0]},
                "y": {"errors": ["model failed"], "s": 0.01}}

        s = score.score_arm(rows, self.INPUTS, {}, [], [])

        self.assertEqual((s["n"], s["failed"], s["errors"], s["s_p50"]), (2, 1, 1, 1.0))

    def test_with_no_reference_the_reference_score_is_unmeasured_not_zero(self):
        rows = {"x": {"chunk_in": ["so um we ship it"], "chunk_out": ["So we ship it."], "chunk_s": [1.0]}}

        s = score.score_arm(rows, self.INPUTS, {}, [], [])

        self.assertEqual((s["vs_ref_wer"], s["ref_n"], s["punct_f1"], s["cap_f1"]), (None, 0, None, None))

    def test_a_chunk_kept_as_heard_with_an_error_counts_in_text_but_not_in_time(self):
        rows = {"x": {"chunk_in": ["so um we ship it"], "chunk_out": ["So we ship it."], "chunk_s": [1.0]},
                "y": {"chunk_in": ["call me at noon"], "chunk_out": ["call me at noon"], "chunk_s": [0.001],
                      "errors": ["prompt of 900 tokens fills the 768-token context"]}}

        s = score.score_arm(rows, self.INPUTS, {}, [], [])

        self.assertEqual((s["n"], s["errors"], s["s_p50"]), (2, 1, 1.0))

    def test_dictionary_replacements_apply_after_the_guards(self):
        rows = {"y": {"chunk_in": ["call me at noon"], "chunk_out": ["Call me at noon."], "chunk_s": [1.0]}}
        refs = {"y": "Call me at 12:00."}

        with_rule = score.score_arm(rows, self.INPUTS, refs, [], [("noon", "12:00")])
        without = score.score_arm(rows, self.INPUTS, refs, [], [])

        self.assertLess(with_rule["vs_ref_wer"], without["vs_ref_wer"])


class Builder(unittest.TestCase):
    def test_jobs_share_the_inputs_and_only_main_pushes_apples_prompt(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "in.jsonl").write_text(json.dumps({"id": "a", "chunks": ["one two three. four five six."]}) + "\n")
            (root / "afm.json").write_text("{}")
            orig = job.chat_prompt
            job.chat_prompt = lambda tok, budget: ({"system": "s", "examples": []}, 1)
            import transformers
            real = transformers.AutoTokenizer.from_pretrained
            transformers.AutoTokenizer.from_pretrained = staticmethod(lambda name: WordTokenizer())
            try:
                job.main(["--inputs", str(root / "in.jsonl"), "--afm-prompt", str(root / "afm.json"),
                          "--out", str(root / "jobs"), "--chunk-words", "3"])
            finally:
                job.chat_prompt = orig
                transformers.AutoTokenizer.from_pretrained = real

            main = json.loads((root / "jobs/main/job.json").read_text())
            row = json.loads((root / "jobs/main/dictations.jsonl").read_text())
            self.assertEqual([a["runtime"] for a in main["arms"]], ["afm", "anemll-prefix"])
            self.assertEqual(row["chunks_by"], {"3": ["one two three.", "four five six."]})
            self.assertTrue((root / "jobs/main/prompts/afm-today.json").exists())
            self.assertFalse((root / "jobs/levers/prompts/afm-today.json").exists())


if __name__ == "__main__":
    unittest.main()
