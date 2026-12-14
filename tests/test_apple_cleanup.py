"""The Apple Intelligence cleanup engine (#129), against a stand-in for the menu app's helper.

The real helper is `Voice2Text --apple-cleanup` (v2t/native/AppleCleanup.swift), which needs a Mac
with Apple Intelligence on; FAKE_HELPER speaks the same line protocol and records each request.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock

from v2t import app, backends, config, menubar, models

# argv: <mode> <log>. Modes: echo (answers the prompt's dictation, with the first "um" dropped),
# unavailable, error (fails every chunk), short (answers one word), die (exits on the first
# request), hang (never answers a request).
FAKE_HELPER = textwrap.dedent('''
    import json, sys, time
    mode, log = sys.argv[1], sys.argv[2]
    def say(obj):
        sys.stdout.write(json.dumps(obj) + "\\n"); sys.stdout.flush()
    if mode == "unavailable":
        say({"unavailable": "appleIntelligenceNotEnabled"}); sys.exit(3)
    say({"ready": True})
    for line in sys.stdin:
        request = json.loads(line)
        with open(log, "a") as f:
            f.write(json.dumps(request) + "\\n")
        if mode == "die":
            sys.exit(1)
        if mode == "hang":
            time.sleep(60)
        if mode == "error":
            say({"error": "timeout30s"}); continue
        chunk = request["prompt"].split('"""\\n', 1)[1].rsplit('\\n"""', 1)[0]
        say({"text": "One." if mode == "short" else chunk.replace("um ", "", 1).capitalize() + ".",
             "seconds": 0.01})
''')


class AppleCleanupTests(unittest.TestCase):
    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tempdir.cleanup)
        self.script = Path(self.tempdir.name) / "helper.py"
        self.script.write_text(FAKE_HELPER)
        self.log = Path(self.tempdir.name) / "requests.jsonl"

    def cleaner(self, mode: str) -> backends.AppleCleanup:
        cleaner = backends.AppleCleanup(command=[sys.executable, str(self.script), mode, str(self.log)])
        self.addCleanup(cleaner.close)
        return cleaner

    def requests(self) -> list[dict]:
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def test_each_chunk_goes_to_the_helper_as_the_iphone_app_frames_it_and_its_answer_passes_the_guards(self):
        cleaner = self.cleaner("echo")
        cleaner.vocabulary = ("Kubernetes",)

        text, _ttft, _seconds = cleaner.cleanup("so um the plan is fine", "casual")

        self.assertEqual(text, "So the plan is fine.")
        self.assertEqual(self.requests(), [{
            "instructions": backends.cleanup_messages("so um the plan is fine", "casual", ("Kubernetes",))[0]["content"],
            "prompt": 'Dictation:\n"""\nso um the plan is fine\n"""\nCleaned:',
            "max_tokens": 64,
        }])
        self.assertEqual(cleaner.last_stats["failed"], 0)

    def test_a_long_chunk_may_answer_three_times_its_words(self):
        cleaner = self.cleaner("echo")
        words = " ".join(["word"] * 40)

        cleaner.cleanup(words, "casual")

        self.assertEqual(self.requests()[0]["max_tokens"], 120)

    def test_one_helper_serves_every_dictation(self):
        cleaner = self.cleaner("echo")

        cleaner.cleanup("first one", "casual")
        helper = cleaner._process
        cleaner.cleanup("second one", "casual")

        self.assertIs(cleaner._process, helper)
        self.assertEqual(len(self.requests()), 2)

    def test_a_chunk_the_model_fails_on_keeps_its_words_as_heard(self):
        cleaner = self.cleaner("error")

        text, _ttft, _seconds = cleaner.cleanup("so um the plan is fine", "casual")

        self.assertEqual(text, "so um the plan is fine")
        self.assertEqual(cleaner.last_stats["failed"], 1)

    def test_an_answer_that_drops_words_is_reverted_by_the_length_guard(self):
        cleaner = self.cleaner("short")

        text, _ttft, _seconds = cleaner.cleanup("the plan for the launch is fine by me", "casual")

        self.assertEqual(text, "the plan for the launch is fine by me")
        self.assertEqual(cleaner.last_stats["guarded"], 1)

    def test_apple_intelligence_unavailable_raises_with_the_reason(self):
        cleaner = self.cleaner("unavailable")

        with self.assertRaisesRegex(RuntimeError, "unavailable on this Mac.*appleIntelligenceNotEnabled"):
            cleaner.cleanup("so um the plan is fine", "casual")

    def test_a_helper_that_dies_raises_and_the_next_dictation_starts_a_new_one(self):
        cleaner = self.cleaner("die")

        with self.assertRaisesRegex(RuntimeError, "helper exited"):
            cleaner.cleanup("first one", "casual")
        with self.assertRaisesRegex(RuntimeError, "helper exited"):
            cleaner.cleanup("second one", "casual")

        self.assertEqual(len(self.requests()), 2)  # the second went to a new helper

    def test_a_helper_that_hangs_is_stopped_after_the_chunk_timeout(self):
        cleaner = self.cleaner("hang")

        with mock.patch.object(backends, "APPLE_CHUNK_S", 0.5):
            cleaner._process = cleaner._start()
            helper = cleaner._process
            with self.assertRaisesRegex(RuntimeError, "did not answer"):
                cleaner.cleanup("so um the plan is fine", "casual")

        self.assertIsNotNone(helper.poll())  # killed
        self.assertIsNone(cleaner._process)

    def test_close_ends_the_helper(self):
        cleaner = self.cleaner("echo")
        cleaner.cleanup("first one", "casual")
        helper = cleaner._process

        cleaner.close()

        self.assertIsNotNone(helper.poll())

    def test_without_the_menu_app_cleanup_raises_saying_so(self):
        cleaner = backends.AppleCleanup()
        with mock.patch.dict(os.environ, {"V2T_APP_EXECUTABLE": ""}), \
                mock.patch.object(menubar, "installed", return_value=False):
            with self.assertRaisesRegex(RuntimeError, "menu app, which is not installed"):
                cleaner.cleanup("so um the plan is fine", "casual")

    def test_the_helper_is_the_app_that_started_the_engine_then_the_installed_one(self):
        app = Path(self.tempdir.name) / "Voice2Text"
        app.write_text("")
        installed = Path("/Applications/Voice2Text.app/Contents/MacOS/Voice2Text")
        cases = (
            ({"V2T_APP_EXECUTABLE": str(app)}, False, [str(app), "--apple-cleanup"]),
            ({"V2T_APP_EXECUTABLE": str(app) + "-gone"}, True, [str(installed), "--apple-cleanup"]),
            ({"V2T_APP_EXECUTABLE": ""}, False, None),
        )
        for env, is_installed, expected in cases:
            with self.subTest(env=env, installed=is_installed), mock.patch.dict(os.environ, env), \
                    mock.patch.object(menubar, "installed", return_value=is_installed), \
                    mock.patch.object(menubar, "app_executable", return_value=installed):
                self.assertEqual(backends.apple_helper(), expected)

    def test_config_accepts_apple_as_the_cleanup_engine_and_names_it_in_the_menu(self):
        with tempfile.TemporaryDirectory() as home, mock.patch.dict(
            os.environ, {"V2T_HOME": home, "V2T_CONFIG": str(Path(home) / "config.toml")}
        ):
            cfg = config.set_values([("cleanup.engine", "apple")])

        self.assertEqual(cfg.cleanup_engine, "apple")
        self.assertIsInstance(backends.make_cleanup("apple"), backends.AppleCleanup)
        self.assertEqual(backends.short_model(backends.AppleCleanup.default_model), "Apple Intelligence")


    def test_apple_ticks_its_row_and_names_itself_whatever_a_leftover_cleanup_model_says(self):
        cfg = config.Config(cleanup_engine="apple", cleanup_model="mlx-community/Qwen3.5-2B-4bit")

        pickers = models.pickers(cfg)

        self.assertEqual([r["id"] for r in pickers["cleanup"] if r["current"]], ["apple"])
        self.assertEqual(pickers["cleanup_custom"], "")
        self.assertEqual(app.VoiceToText._details(cfg)["cleanup"], "Apple Intelligence")


if __name__ == "__main__":
    unittest.main()
