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
        a = {"x": {"chunk_s": [1.0, 1.0]}, "y": {"chunk_s": [4.0]}, "z": {"chunk_s": [9.0]}}
        b = {"x": {"chunk_s": [0.5, 0.5]}, "y": {"chunk_s": [6.0]}}

        self.assertEqual(score.paired(a, b), {"n": 2, "ratio_p50": 1.0, "faster": 1})

    def test_a_row_without_chunk_times_counts_its_whole_time(self):
        self.assertEqual(score.secs({"s": 2.5}), 2.5)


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
