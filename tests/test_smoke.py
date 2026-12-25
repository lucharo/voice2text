"""Small behavior checks for v2t's user-facing mechanics."""

from __future__ import annotations

import contextlib
import ctypes
import fcntl
import hashlib
import io
import itertools
import json
import os
import plistlib
import queue
import re
import shlex
import signal
import socket
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
import types
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
from scipy.io import wavfile

from v2t import (
    app, backends, bench, cli, config, coreml, menubar, mic, models, nemotron, permissions, priority, service, update,
    wake,
)


class V2TSmokeTests(unittest.TestCase):
    def test_app_version_matches_package_release(self):
        project = Path(__file__).resolve().parents[1] / "pyproject.toml"
        expected = tomllib.loads(project.read_text())["project"]["version"]
        self.assertEqual(menubar.__version__, expected)

    def test_grid_compute_uses_the_shipped_short_and_long_clip_paths(self):
        from utils.asr_grid import grid

        row = {"duration_s": 20, "offline_s": 7, "stream_busy_s": 5,
               "stream_wait_s": 2, "stream_feed_s": 3}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "results" / "fixture").mkdir(parents=True)
            (root / "sets").mkdir()
            for duration, expected in ((20, 10), (60, 5)):
                row["duration_s"] = duration
                clip = {"id": "clip", "text": "hello", "lang": "en", "duration_s": duration}
                result = {"id": "clip", "offline": "hello", "stream": "hello", **row}
                (root / "sets" / "fixture.jsonl").write_text(json.dumps(clip) + "\n")
                (root / "results" / "fixture" / "parakeet-v3.jsonl").write_text(json.dumps(result) + "\n")
                # the leaderboard scorer needs kaldialign and num2words, absent from v2t's env
                words = lambda text, lang: (text or "").lower().split()  # noqa: E731
                errors = lambda ref, hyp, lang="en": 0 if ref == hyp else 1  # noqa: E731
                with mock.patch.object(grid, "SETS", root / "sets"), mock.patch.object(grid, "RESULTS", root / "results"), mock.patch.object(grid, "normalise", words), mock.patch.object(grid, "edits", errors):
                    scored = grid.score_set("fixture")
                self.assertEqual(scored[0]["busy_s"], expected)
                self.assertEqual(scored[0]["rtf"], expected / duration)

    def test_grid_scores_compounds_numbers_and_real_errors_the_leaderboards_way(self):
        from utils.asr_grid import grid
        from oasr import score_pair  # on sys.path once grid is imported

        compound = grid.edits(grid.normalise("We go to night.", "en"), grid.normalise("we go tonight", "en"))
        spanish_numbers = score_pair("En 1960 llegó.", "en mil novecientos sesenta llegó", "es")
        wrong_word = score_pair("The cat sat.", "the dog sat", "en")

        self.assertEqual(compound, 0)
        self.assertEqual(spanish_numbers, (0, 5))
        self.assertEqual(wrong_word, (1, 3))

    def test_grid_fleurs_references_keep_the_words_inside_parentheses(self):
        from utils.asr_grid import grid
        from oasr import score_pair

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "audio" / "test").mkdir(parents=True)
            wavfile.write(root / "audio" / "test" / "1.wav", 16000, np.zeros(1600, dtype=np.int16))
            (root / "test.tsv").write_text("7\t1.wav\tA 50 kilómetros (31 millas) de aquí.\tx\n")
            with mock.patch.object(grid, "FLEURS_ES", root), mock.patch.object(grid, "_duration", lambda path: 0.1):
                clip = grid.fleurs_set()[0]

        self.assertEqual(clip["text"], "A 50 kilómetros 31 millas de aquí.")
        self.assertEqual(score_pair(clip["text"], "a cincuenta kilómetros treinta y uno millas de aquí", "es")[0], 0)

    def test_grid_scores_only_calls_every_system_finished(self):
        from utils.asr_grid import grid

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "results" / "calls").mkdir(parents=True)
            (root / "sets").mkdir()
            (root / "labelled" / "calls").mkdir(parents=True)
            (root / "labelled" / "calls" / "parents.tsv").write_text("A\talpha beta\nB\tgamma delta\n")
            chunks = [("a0", "A", 0, "alpha"), ("a1", "A", 1, "beta"), ("b0", "B", 0, "gamma"), ("b1", "B", 1, "delta")]
            (root / "sets" / "calls.jsonl").write_text("".join(
                json.dumps({"id": c, "text": None, "lang": "en", "duration_s": 5, "parent": p, "chunk": i}) + "\n"
                for c, p, i, _ in chunks))
            (root / "results" / "calls" / "cohere-transcribe.jsonl").write_text("".join(
                json.dumps({"id": c, "duration_s": 5, "offline": t, "offline_s": 1}) + "\n"
                for c, _, _, t in chunks[:3]))  # call B is missing its last chunk
            with mock.patch.object(grid, "SETS", root / "sets"), mock.patch.object(grid, "RESULTS", root / "results"), mock.patch.object(grid, "EVAL", root):
                row = grid.score_set("calls")[0]

        self.assertEqual((row["n"], row["errors"], row["words"]), (2, 0, 2))

    def test_grid_refuses_a_per_call_set_with_a_missing_call_transcript(self):
        from utils.asr_grid import grid

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "results" / "calls").mkdir(parents=True)
            (root / "sets").mkdir()
            (root / "labelled" / "calls").mkdir(parents=True)
            (root / "labelled" / "calls" / "parents.tsv").write_text("A\talpha\n")  # call B has none
            (root / "sets" / "calls.jsonl").write_text("".join(
                json.dumps({"id": c, "text": None, "lang": "en", "duration_s": 5, "parent": p, "chunk": 0}) + "\n"
                for c, p in (("a0", "A"), ("b0", "B"))))
            (root / "results" / "calls" / "cohere-transcribe.jsonl").write_text("".join(
                json.dumps({"id": c, "duration_s": 5, "offline": "x", "offline_s": 1}) + "\n" for c in ("a0", "b0")))
            with mock.patch.object(grid, "SETS", root / "sets"), mock.patch.object(grid, "RESULTS", root / "results"), mock.patch.object(grid, "EVAL", root):
                with self.assertRaisesRegex(SystemExit, "no transcript for calls \\['B'\\]"):
                    grid.score_set("calls")

    def test_grid_refuses_an_english_only_model_on_any_non_english_set(self):
        from utils.asr_grid import grid

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "sets").mkdir()
            (root / "sets" / "fleurs-es-full.jsonl").write_text(json.dumps({"id": "c", "lang": "es", "duration_s": 5}) + "\n")
            with mock.patch.object(grid, "SETS", root / "sets"), mock.patch.dict(grid.RUNTIMES, {"fermion": mock.Mock(side_effect=AssertionError("loaded"))}):
                with self.assertRaisesRegex(SystemExit, "English only"):
                    grid.run("phonon-2", "fleurs-es-full", None)

    def test_grid_empty_cell_has_no_scored_results(self):
        from utils.asr_grid import grid

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "results" / "fixture").mkdir(parents=True)
            (root / "sets").mkdir()
            clip = {"id": "clip", "text": "hello", "lang": "en", "duration_s": 20}
            (root / "sets" / "fixture.jsonl").write_text(json.dumps(clip) + "\n")
            (root / "results" / "fixture" / "parakeet-v3.jsonl").touch()
            with mock.patch.object(grid, "SETS", root / "sets"), mock.patch.object(grid, "RESULTS", root / "results"):
                self.assertEqual(grid.score_set("fixture"), [])

    def test_grid_flags_empty_and_partial_cells_beside_complete_ones(self):
        from utils.asr_grid import grid

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "results" / "fixture").mkdir(parents=True)
            (root / "sets").mkdir()
            clips = [{"id": f"c{i}", "text": "hi", "lang": "en", "duration_s": 5} for i in range(3)]
            (root / "sets" / "fixture.jsonl").write_text("".join(json.dumps(c) + "\n" for c in clips))
            cells = root / "results" / "fixture"
            (cells / "parakeet-v3.jsonl").write_text("".join(json.dumps({"id": c["id"]}) + "\n" for c in clips))
            (cells / "phonon-2.jsonl").write_text(json.dumps({"id": "c0"}) + "\n")
            (cells / "cohere-transcribe.jsonl").touch()
            with mock.patch.object(grid, "SETS", root / "sets"), mock.patch.object(grid, "RESULTS", root / "results"):
                self.assertEqual(
                    grid.incomplete_cells("fixture"),
                    {"cohere-transcribe": (0, 3), "phonon-2": (1, 3)},
                )

    def test_cleanup_report_only_uses_the_saved_configuration(self):
        from utils.cleanup_speed import bench_cleanup

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            row = {"config": {"model": "measured-model", "mode": "strict", "n_terms": 13},
                   "baseline_chunks": 1, "prefix_same": True, "lookup_same": True}
            for variant in ("baseline", "prefix", "lookup"):
                row[f"{variant}_s"] = 2.0
                row[f"{variant}_last_chunk_s"] = 2.0
            (root / "results.jsonl").write_text(json.dumps(row) + "\n")
            with mock.patch.object(bench_cleanup, "OUT", root), mock.patch.object(config, "read_dictionary", side_effect=AssertionError("must use saved metadata")), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(bench_cleanup.main(["--report-only", "--model", "different-model"]), 0)
            report = next(root.glob("*-report.md")).read_text()
            self.assertIn("measured-model, strict mode, 13 dictionary terms", report)
            self.assertNotIn("different-model", report)

    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tempdir.cleanup)
        self.env = mock.patch.dict(
            os.environ, {"V2T_HOME": self.tempdir.name}, clear=False
        )
        self.env.start()
        self.addCleanup(self.env.stop)
        # No test may post a real notification (tiny synthetic clips read as
        # near-silent); the tests about notifications patch this again.
        self.real_notify = app._notify
        notify = mock.patch.object(app, "_notify")
        notify.start()
        self.addCleanup(notify.stop)
        # Nor save its recordings as they go on, on a thread that outlives it: tests/test_unfinished.py's part.
        saving = mock.patch.object(app.unfinished, "Saving")
        saving.start()
        self.addCleanup(saving.stop)
        # Nor reach the Mac's real microphone: its stop runs on after the test, and a later test that
        # re-reads the devices would free it meanwhile, which crashed a run. Tests about it patch these again.
        real = AssertionError("a test opened the real microphone")
        for name, stand_in in (("InputStream", mock.Mock(side_effect=real)), ("_terminate", mock.Mock()),
                               ("_initialize", mock.Mock())):
            patch = mock.patch.object(app.sd, name, stand_in)
            patch.start()
            self.addCleanup(patch.stop)
        # Host frontmost app varies across dev Macs (Terminal, Ghostty, fluide):
        # isolate tests from whatever window has focus; per-app tests patch this explicitly.
        self.real_frontmost_app = app._frontmost_app
        frontmost = mock.patch.object(app, "_frontmost_app", return_value=(None, None))
        frontmost.start()
        self.addCleanup(frontmost.stop)
        # Nor start the helper process that prepares Core ML's speech model (#244): warmup
        # loads in this process, as for every other backend; the helper's tests use the real one.
        self.real_prime_stt = app.VoiceToText._prime_stt
        prime = mock.patch.object(app.VoiceToText, "_prime_stt", return_value=False)
        prime.start()
        self.addCleanup(prime.stop)
        # Each engine opens a pill socket; close it with the test. Left to the
        # garbage collector, its ResourceWarning prints into whichever later
        # test is capturing stderr (CI, 2026-10-06: a dictionary-apply test).
        real_init = app.VoiceToText.__init__

        def init(voice, *args, **kwargs):
            real_init(voice, *args, **kwargs)
            self.addCleanup(voice.live_socket.close)

        engines = mock.patch.object(app.VoiceToText, "__init__", init)
        engines.start()
        self.addCleanup(engines.stop)

    def test_audio_device_failure_returns_to_error_state(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)

        with (
            mock.patch.object(
                app.sd, "InputStream", side_effect=RuntimeError("device unavailable")
            ),
            mock.patch.object(app.subprocess, "run") as run,
        ):
            voice.start_recording()

        self.assertFalse(voice.recording)
        self.assertIsNone(voice.stream)
        self.assertEqual(config.read_status()["state"], "error")
        self.assertNotIn(
            ["nowplaying-cli", "pause"], [call.args[0] for call in run.call_args_list]
        )

    def test_permission_check_reports_missing_accessibility(self):
        with (
            mock.patch.object(
                app.permissions,
                "statuses",
                return_value={
                    "microphone": "granted",
                    "accessibility": "missing",
                },
            ),
            mock.patch.object(app.subprocess, "run") as run,
            self.assertRaises(SystemExit),
        ):
            app.check_and_request_permissions()

        run.assert_any_call(
            [
                "open",
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            ],
            check=False,
        )
        self.assertIn("Accessibility", config.read_last_error())

    def test_permission_check_requests_microphone_before_startup(self):
        with (
            mock.patch.object(
                app.permissions,
                "statuses",
                return_value={
                    "microphone": "not-requested",
                    "accessibility": "granted",
                },
            ),
            mock.patch.object(
                app.permissions, "request_microphone", return_value=True
            ) as request,
        ):
            newly_granted = app.check_and_request_permissions()

        request.assert_called_once_with()
        self.assertTrue(newly_granted)

    def test_permission_check_reports_no_new_grant_when_already_granted(self):
        with (
            mock.patch.object(
                app.permissions,
                "statuses",
                return_value={
                    "microphone": "granted",
                    "accessibility": "granted",
                },
            ),
            mock.patch.object(app.permissions, "request_microphone") as request,
        ):
            self.assertFalse(app.check_and_request_permissions())

        request.assert_not_called()

    def test_run_restarts_once_after_a_fresh_microphone_grant(self):
        started = mock.Mock()
        with (
            mock.patch.object(cli, "_which", return_value=None),
            mock.patch.dict(
                os.environ, {"V2T_LAUNCH_CONTEXT": "terminal"}, clear=False
            ),
            mock.patch.object(app, "check_and_request_permissions", return_value=True),
            mock.patch.object(app, "VoiceToText", return_value=started),
            mock.patch.object(cli.os, "execve") as execve,
        ):
            os.environ.pop("V2T_RESTARTED", None)
            cli.cmd_run([])
            execve.assert_called_once()
            executable, argv, env = execve.call_args.args
            self.assertEqual(executable, sys.executable)
            self.assertEqual(argv, list(sys.orig_argv))
            self.assertEqual(env["V2T_RESTARTED"], "1")

            execve.reset_mock()
            with mock.patch.dict(os.environ, {"V2T_RESTARTED": "1"}, clear=False):
                cli.cmd_run([])
            execve.assert_not_called()

    def test_run_first_logs_the_version_pid_python_and_how_long_the_code_took_to_load(self):
        logged: list[str] = []
        sink = app.logger.add(lambda m: logged.append(str(m).strip()), format="{message}")
        self.addCleanup(app.logger.remove, sink)
        import v2t

        with (
            mock.patch.object(cli, "_which", return_value=None),
            mock.patch.dict(os.environ, {"V2T_LAUNCH_CONTEXT": "menubar"}, clear=False),
            mock.patch.object(app, "VoiceToText", return_value=mock.Mock()),
            mock.patch.object(v2t, "LOADING_STARTED", 100.0),
            mock.patch.object(cli.time, "perf_counter", return_value=121.44),
        ):
            cli.cmd_run([])

        self.assertEqual(logged, [
            f"v2t {v2t.__version__} starting (pid {os.getpid()}, {sys.executable}): "
            "loading its code took 21.4s",
        ])

    def test_permission_statuses_use_native_macos_checks(self):
        application_services = types.SimpleNamespace(
            AXIsProcessTrusted=lambda: True,
        )
        avfoundation = types.SimpleNamespace(
            AVCaptureDevice=types.SimpleNamespace(
                authorizationStatusForMediaType_=lambda _media: 3
            ),
            AVMediaTypeAudio="audio",
        )
        with (
            mock.patch.object(permissions.sys, "platform", "darwin"),
            mock.patch.dict(
                sys.modules,
                {
                    "ApplicationServices": application_services,
                    "AVFoundation": avfoundation,
                },
            ),
        ):
            states = permissions.statuses()

        self.assertEqual(
            states,
            {"microphone": "granted", "accessibility": "granted"},
        )

    def test_microphone_request_waits_for_native_result(self):
        device = types.SimpleNamespace(
            authorizationStatusForMediaType_=lambda _media: 0,
            requestAccessForMediaType_completionHandler_=lambda _media,
            callback: callback(True),
        )
        avfoundation = types.SimpleNamespace(
            AVCaptureDevice=device,
            AVMediaTypeAudio="audio",
        )
        with mock.patch.dict(sys.modules, {"AVFoundation": avfoundation}):
            self.assertTrue(permissions.request_microphone(timeout=0.1))

    def test_status_reports_the_running_overrides(self):
        cfg = config.Config(backend="parakeet", cleanup_enabled=False, mode="casual")
        voice = app.VoiceToText(cfg)
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)

        voice._set_state("idle")
        output = io.StringIO()
        with (
            contextlib.redirect_stdout(output),
        ):
            cli.cmd_status([])

        self.assertEqual(
            output.getvalue(),
            "idle\tparakeet-v3\toff\tcasual\t\t\n",
        )

    def test_status_carries_the_last_dictations_microphone_warning(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, mode="casual"))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.warning = (
            "Near-silent audio from LABLABLA: speech-level sound in 0% of 62s"
        )

        voice._set_state("idle")
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            cli.cmd_status([])

        self.assertEqual(
            output.getvalue().rstrip("\n").split("\t")[-1],
            "Near-silent audio from LABLABLA: speech-level sound in 0% of 62s",
        )

    def test_recording_refreshes_the_device_list_before_opening_the_mic(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        calls = mock.Mock()
        stream = mock.Mock()

        with (
            mock.patch.object(app.sd, "_terminate", calls.terminate),
            mock.patch.object(app.sd, "_initialize", calls.initialize),
            mock.patch.object(app.sd, "InputStream", calls.open, create=True),
        ):
            calls.open.return_value = stream
            voice.start_recording()

        self.assertEqual(
            [name for name, _, _ in calls.mock_calls][:3],
            ["terminate", "initialize", "open"],
        )
        self.assertTrue(voice.recording)
        stream.start.assert_called_once()

    def test_recording_still_initialises_audio_when_release_fails(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)

        with (
            mock.patch.object(app.sd, "_terminate", side_effect=RuntimeError("gone")),
            mock.patch.object(app.sd, "_initialize") as initialize,
            mock.patch.object(app.sd, "InputStream", return_value=mock.Mock()),
        ):
            voice.start_recording()

        initialize.assert_called_once()
        self.assertTrue(voice.recording)

    def _opener(self, default_inputs, streams):
        """An engine whose CoreAudio default input reads `default_inputs` in turn and
        whose InputStream returns (or raises) `streams` in turn; PortAudio's re-init
        is recorded in `calls`."""
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        calls = mock.Mock()
        for name, patch in (
            ("_terminate", mock.patch.object(app.sd, "_terminate", calls.terminate)),
            ("_initialize", mock.patch.object(app.sd, "_initialize", calls.initialize)),
            ("InputStream", mock.patch.object(app.sd, "InputStream", calls.open, create=True)),
            ("ids", mock.patch.object(app, "_default_input_id", side_effect=default_inputs)),
            ("run", mock.patch.object(app.subprocess, "run")),
        ):
            patch.start()
            self.addCleanup(patch.stop)
        calls.open.side_effect = streams
        return voice, calls

    def _open_twice(self, voice):
        voice.start_recording(show=False)
        voice.cancel_recording()  # a chord: closes, no stream kept
        voice.start_recording(show=False)

    def test_the_same_default_input_opens_without_reinitialising_audio(self):
        voice, calls = self._opener([89, 89, 89], [mock.Mock(), mock.Mock()])

        self._open_twice(voice)

        self.assertEqual(
            [name for name, _, _ in calls.mock_calls if name in ("terminate", "initialize", "open")],
            ["terminate", "initialize", "open", "open"],
        )
        self.assertTrue(voice.recording)

    def test_a_changed_default_input_reinitialises_audio_before_opening(self):
        # first open: read for the check, read again at the re-init; second open: changed
        voice, calls = self._opener([89, 89, 90, 90], [mock.Mock(), mock.Mock()])

        self._open_twice(voice)

        self.assertEqual(
            [name for name, _, _ in calls.mock_calls if name in ("terminate", "initialize", "open")],
            ["terminate", "initialize", "open", "terminate", "initialize", "open"],
        )
        self.assertEqual(voice.devices_input_id, 90)

    def test_an_unreadable_default_input_reinitialises_audio_every_time(self):
        voice, calls = self._opener([None] * 4, [mock.Mock(), mock.Mock()])

        self._open_twice(voice)

        self.assertEqual(calls.terminate.call_count, 2)
        self.assertTrue(voice.recording)

    def test_a_failed_open_reinitialises_audio_and_retries_once(self):
        retried = mock.Mock()
        voice, calls = self._opener(
            [89] * 6, [mock.Mock(), RuntimeError("Invalid Property Value"), retried]
        )

        self._open_twice(voice)

        self.assertEqual(
            [name for name, _, _ in calls.mock_calls if name in ("terminate", "initialize", "open")],
            ["terminate", "initialize", "open", "open", "terminate", "initialize", "open"],
        )
        self.assertTrue(voice.recording)
        self.assertIs(voice.stream.stream, retried)
        retried.start.assert_called_once()

    def test_a_slow_open_is_logged_whatever_the_microphone_is_called(self):
        voice, _calls = self._opener([89, 89], [mock.Mock()])
        logged = []
        sink = app.logger.add(logged.append, format="{message}")
        self.addCleanup(app.logger.remove, sink)

        with (
            mock.patch.object(app, "_default_input_name", return_value="Desk Mic (100%)"),
            mock.patch.object(app, "SLOW_KEY_S", -1.0),  # every open counts as slow
        ):
            voice.start_recording(show=False)

        self.assertTrue(voice.recording)
        self.assertEqual(
            [line.split(" took ")[0] for line in logged if "Opening the microphone" in line],
            ["Opening the microphone (Desk Mic (100%))"],
        )

    def test_a_retry_that_fails_too_reports_the_microphone_unavailable(self):
        voice, calls = self._opener(
            [89] * 6, [mock.Mock(), RuntimeError("Invalid Property Value"), RuntimeError("still gone")]
        )

        self._open_twice(voice)

        self.assertEqual(calls.open.call_count, 3)
        self.assertFalse(voice.recording)
        self.assertIsNone(voice.stream)
        self.assertEqual(config.read_status()["state"], "error")
        self.assertIn("still gone", config.read_status()["error"])

    def test_recording_cannot_restart_before_processing_begins(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.recording = True
        voice.record_start = app.time.perf_counter()
        voice.frames = [np.ones((2, 1), dtype=np.float32)]
        voice.stream = mock.Mock()
        voice.stream.stop.side_effect = lambda: self.assertTrue(
            voice.finalizing_recording
        )

        with mock.patch.object(app.sd, "InputStream") as input_stream:
            voice.stop_recording()
            voice.start_recording()

        self.assertTrue(voice.processing)
        self.assertEqual(voice.frames, [])
        frames, duration = voice.jobs.get_nowait()
        self.assertEqual(len(frames), 1)
        self.assertGreaterEqual(duration, 0)
        input_stream.assert_not_called()

    def test_queued_transcription_runs_on_the_processing_thread(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.jobs.put(([np.ones((8, 1), dtype=np.float32)], 1.0))

        with mock.patch.object(voice, "process_audio") as process:
            self.assertTrue(voice.process_next())

        process.assert_called_once()

    def test_a_failed_paste_logs_its_traceback_without_the_dictated_text(self):
        failing = (
            "import sys\n"
            "from unittest import mock\n"
            "from v2t import app, config\n"
            "sys.modules['AppKit'] = mock.Mock()\n"
            "voice = app.VoiceToText(config.Config(cleanup_enabled=False))\n"
            "voice._frontmost_pid = lambda: 1\n"
            "refusing = mock.Mock(**{'changeCount.return_value': 1, 'pasteboardItems.return_value': [],\n"
            "                        'setString_forType_.return_value': False})\n"
            "words = '-'.join(['private', 'dictated', 'words'])\n"
            "try:\n"
            "    voice._paste(refusing, words, None)\n"
            "except RuntimeError:\n"
            "    app.logger.exception('Transcription failed')\n"
        )
        with tempfile.TemporaryDirectory() as home:
            environ = {name: value for name, value in os.environ.items() if name != "LOGURU_DIAGNOSE"}
            ran = subprocess.run([sys.executable, "-c", failing], capture_output=True, text=True, check=False,
                                 env={**environ, "V2T_HOME": home}, cwd=Path(app.__file__).parents[1])

        logged = re.sub(r"\x1b\[[0-9;]*m", "", ran.stderr)  # loguru colours it on GitHub
        self.assertIn("RuntimeError: could not write to the clipboard", logged)
        self.assertNotIn("private-dictated-words", logged)

    def test_empty_job_poll_keeps_the_hotkey_loop_alive(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))

        self.assertTrue(voice.process_next(timeout=0))

    def test_signal_waits_for_the_active_transcription_before_cleanup(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.instance_lock = config.acquire_instance_lock()
        voice.processing = True
        voice._set_state("transcribing")
        voice._start_shutdown_watcher()

        voice._handle_signal(signal.SIGTERM)
        voice.shutdown_watcher.join(timeout=1)

        self.assertTrue(voice.stopping)
        self.assertEqual(config.running_pid(), os.getpid())
        voice._set_state("cleaning")
        self.assertEqual(config.read_status()["state"], "stopping")
        with self.assertRaises(queue.Empty):
            voice.jobs.get_nowait()
        voice._handle_signal(signal.SIGTERM)
        self.assertTrue(voice.stopping)
        with self.assertRaises(SystemExit):
            voice._handle_signal(signal.SIGINT)

        voice.shutdown()
        self.assertIsNone(config.running_pid())

    def test_signal_requests_prompt_shutdown_when_no_transcription_is_active(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.instance_lock = config.acquire_instance_lock()
        voice.startup_complete = True

        voice._handle_signal(signal.SIGTERM)

        self.assertTrue(voice.stopping)
        voice.shutdown()
        self.assertIsNone(config.running_pid())

    def test_signal_interrupts_model_startup(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))

        with self.assertRaises(SystemExit):
            voice._handle_signal(signal.SIGTERM)

    def test_run_drains_an_accepted_job_before_shutdown(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))

        class Listener:
            def __init__(self, **_callbacks):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def is_alive(self):
                return True

            def releases(self):
                return 9, 7

        def queue_then_stop():
            voice.processing = True
            voice.stopping = True
            voice.jobs.put(([np.ones((8, 1), dtype=np.float32)], 1.0))

        def finish_job(*_):
            voice.processing = False

        with (
            mock.patch.object(app, "_listener", return_value=Listener()),
            mock.patch.object(app, "_resolve_hotkey", return_value=object()),
            mock.patch.object(app.signal, "signal"),
            mock.patch.object(voice, "warmup", side_effect=queue_then_stop),
            mock.patch.object(
                voice, "process_audio", side_effect=finish_job
            ) as process,
        ):
            voice.run()

        process.assert_called_once()
        self.assertEqual(voice.releases(), (9, 7), "the hotkey's look at a held key asks this listener")

    def test_run_logs_how_long_after_v2t_began_loading_it_was_ready(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        logged: list[str] = []
        sink = app.logger.add(lambda m: logged.append(str(m).strip()), format="{message}")
        self.addCleanup(app.logger.remove, sink)
        import v2t

        class Listener:
            def __init__(self, **_callbacks):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def is_alive(self):
                return True

        def stop():
            voice.stopping = True

        with (
            mock.patch.object(app, "_listener", return_value=Listener()),
            mock.patch.object(app, "_resolve_hotkey", return_value=object()),
            mock.patch.object(app.signal, "signal"),
            mock.patch.object(voice, "warmup", side_effect=stop),
            mock.patch.object(v2t, "LOADING_STARTED", time.perf_counter() - 30.0),
        ):
            voice.run()

        ready = [line for line in logged if line.startswith("Ready ")]
        self.assertEqual(len(ready), 1)
        self.assertRegex(ready[0], r"^Ready 30\.\ds after v2t began loading$")

    def test_shutdown_blocks_late_recording_and_closes_a_racing_stream(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        config.ensure_dirs()
        voice.stopping = True
        stream = voice.stream = mock.Mock()

        with mock.patch.object(app.sd, "InputStream") as input_stream:
            voice.start_recording()
            voice.shutdown()

        input_stream.assert_not_called()
        stream.stop.assert_called_once()
        stream.close.assert_called_once()

    def test_shutdown_wins_if_requested_while_the_stream_starts(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, pause_music=True))
        stream = mock.Mock()
        stream.start.side_effect = lambda: setattr(voice, "stopping", True)

        with (
            mock.patch.object(app.sd, "InputStream", return_value=stream),
            mock.patch.object(app.subprocess, "run") as run,
        ):
            voice.start_recording()

        self.assertFalse(voice.recording)
        self.assertTrue(voice._await_mic_closed(1.0))  # the stop runs on its own thread
        stream.stop.assert_called_once()
        stream.close.assert_called_once()
        self.assertNotIn(
            ["nowplaying-cli", "pause"], [call.args[0] for call in run.call_args_list]
        )

    def _hanging_mic(self, voice, hold_s: float = 3):
        """Open the microphone on a stream whose stop() hangs, like the CoreAudio
        deadlock (PortAudio#1174), until the returned event is set or `hold_s` passes."""
        config.ensure_dirs()
        release = app.threading.Event()
        self.addCleanup(release.set)
        stream = mock.Mock()
        stream.stop.side_effect = lambda: release.wait(hold_s)
        with mock.patch.object(app.sd, "InputStream", return_value=stream):
            voice.start_recording(show=False)
        voice.frames.append(np.ones((1600, 1), dtype=np.float32))
        return stream, release

    def test_a_hanging_mic_stop_never_blocks_the_hotkey_thread(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        stream, release = self._hanging_mic(voice)
        stopping = app.threading.Event()
        stream.stop.side_effect = lambda: (stopping.set(), release.wait(3))

        started = app.time.perf_counter()
        voice.stop_recording()
        took = app.time.perf_counter() - started

        self.assertLess(took, 0.5, "the hotkey callback returned while stop() hangs")
        self.assertTrue(stopping.wait(5), "the closing thread did ask it to stop")
        frames, _duration = voice.jobs.get_nowait()
        self.assertEqual([f.shape for f in frames], [(1600, 1)], "the dictation still goes on")

    class _PortAudio:
        """A PortAudio input stream. With a callback, a block due while another thread holds
        the interpreter is gone, and nothing says so. Without one it waits to be read."""

        def __init__(self, callback=None, **options):
            self.callback, self.options, self.waiting, self.overflowed = callback, options, [], False

        def arrive(self, block, busy=False):
            if self.callback is None:
                self.waiting.append(block)
            elif not busy:
                self.callback(block, len(block), None, None)

        read_available = property(lambda self: sum(map(len, self.waiting)))

        def read(self, frames):
            blocks, self.waiting = np.concatenate(self.waiting), []
            assert frames == len(blocks)
            return blocks, self.overflowed

        def start(self):
            pass

        stop = close = start

    def _streams(self):
        """The PortAudio streams opened from here on. Each is read only when asked, as when
        the engine is too busy for the reading thread to run."""
        opened = []

        def open_stream(**options):
            opened.append(self._PortAudio(**options))
            return opened[-1]

        for patch in (mock.patch.object(app.sd, "InputStream", side_effect=open_stream),
                      mock.patch.object(mic, "POLL_S", 60), mock.patch.object(mic, "_usual_device_blocks")):
            patch.start()
            self.addCleanup(patch.stop)
        return opened

    def test_what_is_said_while_the_engine_is_busy_is_in_the_recording(self):
        config.ensure_dirs()
        opened = self._streams()
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.start_recording(show=False)
        spoken = [np.full((160, 1), level, dtype=np.float32) for level in (0.1, 0.2, 0.3, 0.4)]

        opened[0].arrive(spoken[0])
        voice.stream.drain()  # the reading thread's turn
        opened[0].arrive(spoken[1], busy=True)
        opened[0].arrive(spoken[2], busy=True)
        voice.stream.drain()
        opened[0].arrive(spoken[3], busy=True)  # and still busy when the key is let go
        voice.stop_recording()

        frames, _duration = voice.jobs.get_nowait()
        np.testing.assert_array_equal(np.concatenate(frames), np.concatenate(spoken))

    def test_what_is_said_while_the_engine_is_busy_reaches_the_wake_phrase(self):
        opened = self._streams()
        listener = wake.Listener(mock.Mock(), mock.Mock(), device=3)
        listener.stream = listener.open_stream(listener._callback)
        spoken = np.full((160, 1), 0.2, dtype=np.float32)

        opened[0].arrive(spoken, busy=True)
        listener.stream.drain()

        np.testing.assert_array_equal(listener.blocks.get_nowait(), spoken[:, 0])
        self.assertEqual(opened[0].options["device"], 3)

    def test_the_last_words_of_a_wake_dictation_stopped_by_the_hotkey_are_in_it(self):
        voice = self._wake_voice("Start dictating.")
        opened = self._streams()
        listener = voice.wake
        listener.open_stream = listener._open
        listener.start()
        self.addCleanup(listener.stop)
        voice._check_wake(self._heard(voice))
        last = np.full((1600, 1), 0.125, dtype=np.float32)

        opened[0].arrive(last, busy=True)  # the engine is still busy when the hotkey stops it
        recording = voice.frames
        voice.stop_recording()

        np.testing.assert_array_equal(recording[-1], last)

    def test_what_is_said_between_the_taps_of_a_double_tap_is_not_in_the_recording(self):
        voice, _tap = self._tapper()
        opened, clock = self._streams(), app.time.perf_counter
        between, said = (np.full((160, 1), level, dtype=np.float32) for level in (0.5, 0.25))

        for at, action in ((100.0, voice.on_press), (100.1, voice.on_release)):
            clock.return_value = at
            action("HOTKEY")
        opened[0].arrive(between, busy=True)
        clock.return_value = 100.3
        voice.on_press("HOTKEY")
        opened[0].arrive(said, busy=True)
        clock.return_value = 100.4
        voice.on_release("HOTKEY")
        clock.return_value = 105.0
        voice.on_press("HOTKEY")
        voice.on_release("HOTKEY")

        frames, _duration = voice.jobs.get_nowait()
        np.testing.assert_array_equal(np.concatenate(frames), said)

    def test_the_microphone_is_read_by_itself_and_a_failed_read_is_logged_once(self):
        opened, heard = self._streams(), app.threading.Event()
        blocks = []
        stream = mic.InputStream(samplerate=16_000, callback=lambda *block: (blocks.append(block), heard.set()))
        available = mock.PropertyMock(side_effect=[OSError("gone")] * 3 + [160] + [0] * 100_000)
        opened[0].arrive(np.ones((160, 1), dtype=np.float32))
        opened[0].overflowed = True

        with (mock.patch.object(mic, "POLL_S", 0.001), mock.patch.object(mic.logger, "warning") as warning,
              mock.patch.object(self._PortAudio, "read_available", available)):
            stream.start()
            self.assertTrue(heard.wait(5))
            stream.stop()

        self.assertEqual([(frames, status) for _block, frames, _time, status in blocks], [(160, "input overflow")])
        self.assertEqual([str(call.args[0]) for call in warning.call_args_list], ["Could not read the microphone: gone"])

    def _held_read(self, opened):
        """A read of the microphone opened last that returns only once the returned event is set."""
        reading, release = app.threading.Event(), app.threading.Event()
        self.addCleanup(release.set)
        block = np.ones((160, 1), dtype=np.float32)
        opened[-1].arrive(block)
        opened[-1].read = lambda _frames: (reading.set(), release.wait(10), (block, False))[-1]
        return reading, release

    def test_the_microphone_is_neither_stopped_nor_freed_during_a_read(self):
        opened = self._streams()
        for action in ("stop", "close"):
            with self.subTest(action), mock.patch.object(mic, "READ_WAIT_S", 0):
                stream = mic.InputStream(samplerate=16_000, callback=mock.Mock())
                reading, release = self._held_read(opened)
                ended = app.threading.Event()
                setattr(opened[-1], action, ended.set)
                threads = [app.threading.Thread(target=call) for call in (stream.drain, getattr(stream, action))]
                threads[0].start()
                self.assertTrue(reading.wait(5))
                threads[1].start()

                during_the_read = ended.wait(0.2)
                release.set()

                self.assertEqual((during_the_read, ended.wait(5)), (False, True))
                for thread in threads:
                    thread.join(5)

    def test_a_microphone_read_that_never_returns_restarts_the_engine(self):
        config.ensure_dirs()
        opened = self._streams()
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.start_recording(show=False)
        reading, release = self._held_read(opened)
        reader = app.threading.Thread(target=voice.stream.drain)
        reader.start()
        self.assertTrue(reading.wait(5))

        with mock.patch.object(mic, "READ_WAIT_S", 0), mock.patch.object(app, "MIC_STUCK_S", 0.0):
            voice.cancel_recording()
            voice.cancelled_audio = None  # its Undo has lapsed
            closed = voice._await_mic_closed(0.2)
            restarts = voice._should_restart_for_microphone()

        self.assertEqual((closed, restarts), (False, True))
        release.set()
        reader.join(5)
        self.assertTrue(voice._await_mic_closed(5), "a read that does return lets the microphone close")

    def test_a_long_buffer_does_not_make_the_microphones_own_blocks_long(self):
        # PortAudio asks CoreAudio for blocks of 4096 frames with it, and the end of a dictation would wait in one
        blocks = {7: 4096, 9: 256}  # the microphone it opened, and another

        def size(_object, _address, _q, _n, size):
            size._obj.value = 4 * len(blocks)
            return 0

        def get(device, _address, _q, _n, _size, value):
            if device == 1:
                value[:] = list(blocks)
            else:
                value._obj.value = blocks[device]
            return 0

        def put(device, _address, _q, _n, _size, value):
            blocks[device] = value._obj.value
            return 0

        audio = types.SimpleNamespace(AudioObjectGetPropertyDataSize=size, AudioObjectGetPropertyData=get,
                                      AudioObjectSetPropertyData=put)
        with (mock.patch.object(mic.ctypes, "CDLL", return_value=audio),
              mock.patch.object(app.sd, "InputStream", self._PortAudio)):
            mic.InputStream(samplerate=16_000, callback=mock.Mock())

        self.assertEqual(blocks, {7: 512, 9: 256})

    def test_a_block_being_appended_when_the_key_is_released_is_kept(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        _stream, _release = self._hanging_mic(voice)
        copying = app.threading.Event()

        class SlowBlock:  # the audio callback is mid-append when the key comes up
            shape = (1600, 1)

            def copy(self):
                copying.set()
                app.time.sleep(0.2)
                return np.full((1600, 1), 0.5, dtype=np.float32)

        callback = app.threading.Thread(
            target=voice.audio_callback, args=(SlowBlock(), 1600, None, None)
        )
        callback.start()
        copying.wait(1)
        voice.stop_recording()
        callback.join()

        self.assertEqual(len(voice.current_audio[0]), 2, "the in-flight block is in")

    def test_a_press_while_the_last_stop_runs_leaves_the_mic_closed(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        _stream, _release = self._hanging_mic(voice)
        voice.cancel_recording()

        with (
            mock.patch.object(app, "MIC_REOPEN_WAIT_S", 0.05),
            mock.patch.object(app.sd, "InputStream") as input_stream,
        ):
            voice.start_recording(show=False)

        input_stream.assert_not_called()
        self.assertFalse(voice.recording)

    def test_a_stop_stuck_past_the_limit_restarts_the_engine_once_idle(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        _stream, _release = self._hanging_mic(voice)
        voice.cancel_recording()
        before = voice._should_restart_for_microphone()  # a slow stop, not yet stuck

        with mock.patch.object(app, "MIC_STUCK_S", 0.0):
            voice.processing = True
            while_busy = voice._should_restart_for_microphone()
            voice.processing = False
            when_idle = voice._should_restart_for_microphone()
            with mock.patch.object(app.os, "execv") as execv:
                voice._restart_for_microphone()

        self.assertEqual((before, while_busy, when_idle), (False, False, True))
        execv.assert_called_once_with(sys.executable, sys.orig_argv)

    def test_a_reload_waits_until_nothing_is_in_hand_then_refuses_new_recordings(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        unrequested = voice._begin_reload()
        voice.request_reload()
        busy = {}
        for name, arrange, undo in (
            ("recording", lambda: setattr(voice, "recording", True), lambda: setattr(voice, "recording", False)),
            ("processing", lambda: setattr(voice, "processing", True), lambda: setattr(voice, "processing", False)),
            ("queued", lambda: voice.jobs.put(("frames", 1.0)), lambda: voice.jobs.get_nowait()),
            ("undo window", lambda: setattr(voice, "cancelled_audio", ("frames", 1.0)), lambda: setattr(voice, "cancelled_audio", None)),
            ("double tap", lambda: setattr(voice, "last_tap_at", app.time.perf_counter()), lambda: setattr(voice, "last_tap_at", 0.0)),
            ("stream kept after a tap", lambda: setattr(voice, "parked", True), lambda: setattr(voice, "parked", False)),
        ):
            arrange()
            busy[name] = voice._begin_reload()
            undo()

        idle = voice._begin_reload()
        with mock.patch.object(app.sd, "InputStream") as input_stream:
            voice.start_recording(show=False)
        with mock.patch.object(app.os, "execv") as execv:
            voice._reload()

        self.assertEqual(
            (unrequested, busy, idle),
            (
                False,
                {
                    "recording": False,
                    "processing": False,
                    "queued": False,
                    "undo window": False,
                    "double tap": False,
                    "stream kept after a tap": False,
                },
                True,
            ),
        )
        input_stream.assert_not_called()
        execv.assert_called_once_with(sys.executable, sys.orig_argv)

    def test_the_run_loop_reloads_on_sighup_and_status_says_it_can(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        deadline = app.time.perf_counter() + 5  # a loop that never reloads fails, not hangs

        class Listener:
            def __init__(self, **_callbacks):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def is_alive(self):
                return app.time.perf_counter() < deadline

        handlers = {}
        reloads = []

        def reload():
            reloads.append(True)
            voice.stopping = True  # what exec would end: leave the loop

        def warmup():
            handlers[signal.SIGHUP](signal.SIGHUP, None)  # the menu app's signal arrives

        with (
            mock.patch.object(app, "_listener", return_value=Listener()),
            mock.patch.object(app, "_resolve_hotkey", return_value=object()),
            mock.patch.object(app.signal, "signal", side_effect=lambda signum, handler: handlers.__setitem__(signum, handler)),
            mock.patch.object(voice, "warmup", side_effect=warmup),
            mock.patch.object(voice, "_apply_settings", side_effect=reload),
            mock.patch.object(voice, "_reload") as restart,
            mock.patch.object(app.config, "write_status") as write_status,
            contextlib.suppress(RuntimeError),
        ):
            voice.run()

        self.assertEqual(reloads, [True])
        restart.assert_not_called()
        self.assertTrue(write_status.call_args_list[0].args[0]["reload"])
        self.assertEqual(write_status.call_args_list[0].args[0]["restart_signal"], "USR2")

    def test_restart_v2t_sigusr2_replaces_the_process_even_with_no_setting_changed(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        deadline = app.time.perf_counter() + 5

        class Listener:
            def __init__(self, **_callbacks):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def is_alive(self):
                return app.time.perf_counter() < deadline

        handlers = {}

        def restart():
            voice.stopping = True  # what exec would end: leave the loop

        with (
            mock.patch.object(app, "_listener", return_value=Listener()),
            mock.patch.object(app, "_resolve_hotkey", return_value=object()),
            mock.patch.object(app.signal, "signal", side_effect=lambda signum, handler: handlers.__setitem__(signum, handler)),
            mock.patch.object(voice, "warmup", side_effect=lambda: handlers[signal.SIGUSR2](signal.SIGUSR2, None)),
            mock.patch.object(voice, "_apply_settings") as apply,
            mock.patch.object(voice, "_reload", side_effect=restart) as reload,
            mock.patch.object(app.config, "write_status"),
            contextlib.suppress(RuntimeError),
        ):
            voice.run()

        reload.assert_called_once_with()
        apply.assert_not_called()

    def _running_voice(self, **settings):
        """An engine whose models loaded from config.toml written with `settings`,
        the way warmup leaves it; the loaders are fakes that record each call."""
        pairs = [(key, str(value).lower() if isinstance(value, bool) else str(value)) for key, value in settings.items()]
        if pairs:
            config.set_values(pairs)
        voice = app.VoiceToText(config.load())
        voice.startup_complete = True
        events = []

        class Model:
            def __init__(self, kind, *args):
                self.kind, self.args = kind, args
                self.streaming, self.sample_rate = True, 16000
                self.vocabulary = ()
                events.append(("load", kind, args))

            def decode(self, _audio):
                return ""

            def cleanup(self, text, _mode):
                return text, None, 0.0

        voice.stt = Model("stt", voice.cfg.backend, voice.cfg.stt_model)
        voice.cleaner = Model("cleanup", voice.cfg.cleanup_model) if voice.cfg.cleanup_enabled else None
        events.clear()
        states = []
        patches = [
            mock.patch.object(app.backends, "make_stt", side_effect=lambda backend, model="": Model("stt", backend, model)),
            mock.patch.object(app.backends, "make_cleanup", side_effect=lambda engine, model="", url="": Model("cleanup", model)),
            mock.patch.object(voice, "_free_models", side_effect=lambda: events.append(("free",))),
            mock.patch.object(voice, "_set_state", side_effect=lambda state, *a, **k: states.append(state)),
            mock.patch.object(app, "_resolve_hotkey", side_effect=lambda name: f"key:{name}"),
            mock.patch.object(app.os, "execv"),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        return voice, events, states

    def _apply(self, voice, **settings):
        config.set_values([(key, str(value).lower() if isinstance(value, bool) else str(value)) for key, value in settings.items()])
        voice.request_reload()
        self.assertTrue(voice._begin_reload())
        voice._apply_settings()

    def test_a_new_cleanup_model_replaces_only_the_cleaner_freeing_the_old_one_first(self):
        voice, events, states = self._running_voice(**{"cleanup.model": "mlx-community/Qwen3.5-2B-4bit"})
        stt = voice.stt
        voice.vocabulary = ["Claude"]

        self._apply(voice, **{"cleanup.model": "mlx-community/Qwen3.5-0.8B-4bit"})

        self.assertEqual(events, [("free",), ("load", "cleanup", ("mlx-community/Qwen3.5-0.8B-4bit",))])
        self.assertIs(voice.stt, stt)
        self.assertEqual(voice.cleaner.vocabulary, ("Claude",))
        self.assertEqual(states, ["loading-cleanup", "idle"])
        self.assertEqual(voice.status_details["cleanup"], "Qwen3.5-0.8B")
        self.assertFalse(voice.reloading)
        self.assertFalse(voice.reload_requested.is_set())
        app.os.execv.assert_not_called()

    def test_a_new_speech_model_replaces_only_speech(self):
        voice, events, states = self._running_voice()
        cleaner = voice.cleaner

        self._apply(voice, **{"transcription.backend": "parakeet"})

        self.assertEqual(events, [("free",), ("load", "stt", ("parakeet", ""))])
        self.assertIs(voice.cleaner, cleaner)
        self.assertEqual(states, ["loading-stt", "idle"])
        self.assertEqual(voice.status_details["stt"], "parakeet-v3")
        app.os.execv.assert_not_called()

    def test_cleanup_turned_off_drops_the_cleaner_and_loads_nothing(self):
        voice, events, states = self._running_voice()

        self._apply(voice, **{"cleanup.enabled": False})

        self.assertIsNone(voice.cleaner)
        self.assertEqual(events, [("free",)])
        self.assertEqual(states, ["idle"])
        self.assertEqual(voice.status_details["cleanup"], "off")

    def test_a_new_hotkey_or_mode_applies_without_touching_a_model(self):
        voice, events, states = self._running_voice()

        self._apply(voice, **{"hotkey.key": "cmd_r", "cleanup.mode": "strict", "transcription.live_transcript": True})

        self.assertEqual(events, [])
        self.assertEqual(voice.hotkey, "key:cmd_r")
        self.assertEqual((voice.cfg.mode, voice.cfg.live_transcript), ("strict", True))
        self.assertEqual(voice.status_details["mode"], "strict")
        self.assertEqual(states, ["idle"])
        app.os.execv.assert_not_called()

    def test_a_nemotron_preview_survives_a_speech_change_and_goes_when_turned_off(self):
        voice, events, _states = self._running_voice(**{"transcription.preview": "nemotron"})
        preview = voice.preview = object()

        with mock.patch.object(voice, "_load_preview") as load_preview:
            self._apply(voice, **{"transcription.backend": "parakeet"})
            kept = voice.preview
            self._apply(voice, **{"transcription.preview": "backend"})

        load_preview.assert_not_called()
        self.assertIs(kept, preview)
        self.assertIsNone(voice.preview)

    def test_what_cannot_change_in_place_restarts_the_engine(self):
        for name, write in (
            ("a new capture rate", lambda: config.set_values([("audio.sample_rate", "48000")])),
            ("a config that no longer validates", lambda: config.config_path().write_text('[cleanup]\nmode = "loud"\n')),
            ("unreadable TOML", lambda: config.config_path().write_text("[cleanup\n")),
        ):
            with self.subTest(name):
                config.config_path().unlink(missing_ok=True)
                voice, events, _states = self._running_voice()
                write()
                voice.request_reload()
                self.assertTrue(voice._begin_reload())
                voice._apply_settings()
                self.assertEqual(events, [])
                app.os.execv.assert_called_once_with(sys.executable, sys.orig_argv)
                app.os.execv.reset_mock()

    def test_a_model_that_fails_to_load_restarts_the_engine(self):
        voice, _events, _states = self._running_voice()
        app.backends.make_cleanup.side_effect = OSError("no such model")

        self._apply(voice, **{"cleanup.model": "mlx-community/missing"})

        app.os.execv.assert_called_once_with(sys.executable, sys.orig_argv)

    def test_an_engine_launched_with_overriding_flags_restarts_on_sighup_to_keep_them(self):
        voice, events, _states = self._running_voice()
        voice.reloadable = False

        self._apply(voice, **{"cleanup.mode": "strict"})

        self.assertEqual(events, [])
        app.os.execv.assert_called_once_with(sys.executable, sys.orig_argv)

    def test_turning_on_the_nemotron_preview_shows_loading_until_it_is_ready(self):
        voice, _events, states = self._running_voice()

        with mock.patch.object(voice, "_load_preview", side_effect=lambda: states.append("loaded") or "stream"):
            self._apply(voice, **{"transcription.preview": "nemotron"})

        self.assertEqual(states, ["loading-stt", "loaded", "idle"])
        self.assertEqual(voice.preview, "stream")

    def test_a_dropped_core_ml_model_keeps_its_inputs_until_core_ml_lets_go(self):
        from v2t import coreml

        model = coreml.CoreMLParakeet.__new__(coreml.CoreMLParakeet)
        array = np.zeros(4, np.float32)  # `array` stands in for Core ML's own reference
        address = id(array)
        model._held = {address: array}
        held = model._held
        del model  # a settings change drops the model before Core ML lets go
        coreml.release_orphaned()
        handed_over = any(d is held for d in coreml._orphaned)  # the dict itself, no copy
        while_core_ml_holds_it = address in held
        del array  # Core ML releases it on its queue
        coreml.release_orphaned()

        self.assertTrue(handed_over)
        self.assertTrue(while_core_ml_holds_it)
        self.assertNotIn(address, held)
        self.assertFalse(any(d is held for d in coreml._orphaned))

    def test_switching_to_whisper_drops_the_nemotron_preview_before_loading(self):
        voice, _events, _states = self._running_voice(**{"transcription.preview": "nemotron"})
        voice.preview = object()
        preview_at_load = []
        app.backends.make_stt.side_effect = lambda backend, model="": preview_at_load.append(voice.preview) or types.SimpleNamespace(streaming=False, sample_rate=16000)

        with mock.patch.object(voice, "_transcribe_whole"):
            self._apply(voice, **{"transcription.backend": "whisper"})

        self.assertEqual(preview_at_load, [None])
        self.assertIsNone(voice.preview)

    def test_leaving_whisper_frees_the_weights_mlx_whisper_keeps(self):
        holder = type("ModelHolder", (), {"model": "weights", "model_path": "/models/whisper"})
        module = types.SimpleNamespace(ModelHolder=holder)
        stt = app.backends.WhisperSTT.__new__(app.backends.WhisperSTT)
        stt.model_path = "/models/whisper"

        with mock.patch.dict(sys.modules, {"mlx_whisper.transcribe": module}):
            stt.close()

        self.assertEqual((holder.model, holder.model_path), (None, None))

    def test_a_hotkey_event_queued_before_a_hotkey_change_still_settles_its_count(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.hotkey = "fn"
        voice._queue_key("up", "fn", app.time.perf_counter())  # queued as the hotkey
        voice.hotkey = "cmd_r"  # a settings change lands before the hotkey thread runs

        voice._handle_key_event(*voice.key_events.get_nowait())

        self.assertEqual(voice.hotkey_pending, 0)

    def test_a_stop_during_a_settings_change_exits_at_once(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.startup_complete = True
        voice.reloading = True  # claimed: a model is loading

        with self.assertRaises(SystemExit):
            voice._handle_signal(signal.SIGTERM)

    def test_a_stop_during_a_reload_shuts_down_instead_of_restarting(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.startup_complete = True  # reloads happen only once the engine is up

        def stop_arrives(_timeout):
            voice._handle_signal(signal.SIGTERM)
            return True

        with (
            mock.patch.object(voice, "_await_mic_closed", side_effect=stop_arrives),
            mock.patch.object(app.os, "execv") as execv,
        ):
            voice._reload()

        execv.assert_not_called()

    def test_sighup_is_handled_before_the_instance_lock_is_taken(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        handlers = {}
        handled_at_lock = []

        def lock():
            handled_at_lock.append(signal.SIGHUP in handlers)
            raise BlockingIOError  # stop run() here, as a second engine would

        with (
            mock.patch.object(app.signal, "signal", side_effect=lambda signum, handler: handlers.__setitem__(signum, handler)),
            mock.patch.object(app.config, "acquire_instance_lock", side_effect=lock),
            self.assertRaises(SystemExit),
        ):
            voice.run()

        self.assertEqual(handled_at_lock, [True])

    def test_an_engine_launched_with_overriding_flags_does_not_offer_reload(self):
        reloadable = {}

        class Voice:
            def __init__(self, cfg):
                self.reloadable = True

            def run(self):
                reloadable[tuple(argv)] = self.reloadable

        for argv in ([], ["--config", str(Path(self.tempdir.name) / "other.toml")], ["--strict"]):
            with (
                mock.patch.dict(os.environ, {"V2T_LAUNCH_CONTEXT": "menubar"}),
                mock.patch.object(app, "VoiceToText", Voice),
            ):
                cli.cmd_run(list(argv))

        self.assertEqual(reloadable, {
            (): True,
            ("--config", str(Path(self.tempdir.name) / "other.toml")): True,  # the menu compares paths
            ("--strict",): False,
        })

    def test_the_run_loop_restarts_the_engine_when_the_mic_is_stuck(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        deadline = app.time.perf_counter() + 5  # a loop that never restarts fails, not hangs

        class Listener:
            def __init__(self, **_callbacks):
                pass

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def is_alive(self):
                return app.time.perf_counter() < deadline

        restarts = []

        def restart():
            restarts.append(True)
            voice.stopping = True  # what exec would end: leave the loop

        def stuck_mic():
            self._hanging_mic(voice, hold_s=30)  # still stuck when shutdown checks
            voice.cancel_recording()

        with (
            mock.patch.object(app, "MIC_STUCK_S", 0.0),
            mock.patch.object(app, "_listener", return_value=Listener()),
            mock.patch.object(app, "_resolve_hotkey", return_value=object()),
            mock.patch.object(app.signal, "signal"),
            mock.patch.object(voice, "warmup", side_effect=stuck_mic),
            mock.patch.object(voice, "_restart_for_microphone", side_effect=restart),
            mock.patch.object(app.os, "_exit") as hard_exit,
            contextlib.suppress(RuntimeError),  # the listener "died" at the deadline
        ):
            voice.run()

        self.assertEqual(restarts, [True])
        hard_exit.assert_called_once_with(0)  # shutdown skips PortAudio's exit hook

    def test_shutdown_with_a_healthy_mic_exits_normally(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        config.ensure_dirs()
        stream = voice.stream = mock.Mock()

        with mock.patch.object(app.os, "_exit") as hard_exit:
            voice.shutdown()

        hard_exit.assert_not_called()
        stream.close.assert_called_once()  # shutdown waited for the stop to finish

    def test_transcription_pipeline_pastes_cleanup_and_deletes_audio(self):
        voice = app.VoiceToText(config.Config(save_history=False))
        audio_path = None

        def transcribe(path):
            nonlocal audio_path
            audio_path = path
            return "raw words"

        voice.stt = mock.Mock(transcribe=transcribe)
        voice.cleaner = mock.Mock(model_id="cleaner")
        voice.cleaner.cleanup.return_value = ("Clean words.", 0.1, 0.2)
        voice.processing = True
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)

        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_audio([np.ones((8, 1), dtype=np.float32)], 1.0)

        paste.assert_called_once_with("Clean words.")
        self.assertIsNotNone(audio_path)
        self.assertFalse(Path(audio_path).exists())

    def test_a_stalled_cleanup_writes_every_thread_stack_and_a_fast_one_nothing(self):
        voice = app.VoiceToText(config.Config(save_history=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        pace = {"s": 0.0}

        def cleanup(text, mode):
            time.sleep(pace["s"])
            return "Clean words.", 0.01, pace["s"]

        voice.cleaner = types.SimpleNamespace(cleanup=cleanup, model_id="cleaner", last_stats={})
        lines: list[str] = []
        sink = app.logger.add(lambda m: lines.append(str(m)), format="{message}")
        self.addCleanup(app.logger.remove, sink)
        self.assertEqual(app.cleanup_stall_s("x" * 2177), 5.0 + 2177 / 200)
        with tempfile.TemporaryFile("w+") as stderr, \
                mock.patch.object(app, "CLEANUP_STALL_BASE_S", 0.2), \
                mock.patch.object(app, "CLEANUP_STALL_CHARS_PER_S", 1e9), \
                mock.patch.object(app.sys, "stderr", stderr), \
                mock.patch.object(voice, "paste_to_cursor"):
            voice._deliver("raw words", 1.0, 0.1, streamed=False)  # fast: the watchdog is cancelled
            time.sleep(0.4)
            stderr.seek(0)
            self.assertEqual(stderr.read(), "")
            pace["s"] = 0.6
            voice._deliver("raw words", 1.0, 0.1, streamed=False)  # past the 0.2 s mark
            stderr.seek(0)
            dumped = stderr.read()
        self.assertIn("Timeout (0:00:00.2", dumped)
        self.assertIn('in cleanup', dumped, "the stalled call is on a thread's stack")
        self.assertEqual(sum("past its 0.2s stall mark" in line for line in lines), 1)

    def test_spelled_acronyms_are_joined_after_cleanup_and_before_replacements(self):
        voice = app.VoiceToText(config.Config(save_history=False))
        voice.stt = mock.Mock(transcribe=lambda path: "raw words")
        voice.cleaner = mock.Mock(model_id="cleaner")
        voice.cleaner.cleanup.return_value = ("Ask the C L I.", 0.1, 0.2)
        config.write_dictionary([], [("CLI", "command line")])
        voice.processing = True
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)

        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_audio([np.ones((8, 1), dtype=np.float32)], 1.0)

        paste.assert_called_once_with("Ask the command line.")

    def test_whole_file_decoding_hands_parakeet_the_array_without_a_wav(self):
        voice = app.VoiceToText(config.Config(save_history=False))
        decoded = []
        voice.stt = types.SimpleNamespace(
            sample_rate=16000,
            decode=lambda audio: decoded.append(audio) or "raw words",
            transcribe=mock.Mock(side_effect=AssertionError("no WAV round trip")),
        )
        audio = np.ones((8, 1), dtype=np.float32)

        text = voice._transcribe_whole(audio)

        self.assertEqual(text, "raw words")
        self.assertEqual(len(decoded), 1)
        self.assertIs(decoded[0], audio)

    def test_whole_file_decoding_brings_the_audio_to_the_models_rate(self):
        voice = app.VoiceToText(config.Config(save_history=False, sample_rate=48000))
        heard = []
        voice.stt = types.SimpleNamespace(sample_rate=16000, decode=lambda audio: heard.append(audio.reshape(-1)) or "raw words")
        tone = np.sin(2 * np.pi * 440 * np.arange(48000) / 48000).astype(np.float32)

        text = voice._transcribe_whole(tone.reshape(-1, 1))

        self.assertEqual((text, len(heard[0])), ("raw words", 16000))
        same = np.sin(2 * np.pi * 440 * np.arange(16000) / 16000)
        self.assertLess(np.abs(heard[0] - same)[100:-100].max(), 0.01, "the same tone, at the same pitch")

    def test_audio_past_full_scale_saturates_in_wavs_instead_of_wrapping(self):
        # resample_poly overshoots ±1.0 on loud transients; int16 must clip, not wrap (#312)
        loud = np.array([[0.5], [1.15], [-1.15], [2.0], [-0.25]], dtype=np.float32)
        expected = [16383, 32767, -32767, 32767, -8191]
        voice = app.VoiceToText(config.Config(save_history=False, sample_rate=48000))
        seen = []
        voice.stt = types.SimpleNamespace(
            transcribe=lambda path: seen.append(wavfile.read(path)[1].tolist()) or "raw",
        )
        voice._transcribe_whole(loud)
        self.assertEqual(seen, [expected])

        voice._keep_audio(loud)
        self.assertEqual(wavfile.read(config.last_audio_path())[1].tolist(), expected)

    def test_parakeet_loads_its_model_quantized(self):
        loaded = mock.Mock(name="bf16")
        fake = types.SimpleNamespace(from_pretrained=mock.Mock(return_value=loaded))

        with (
            mock.patch.dict(sys.modules, {"parakeet_mlx": fake}),
            mock.patch.object(backends, "cached_locally", return_value=False),
            mock.patch.object(backends, "_quantized", return_value="q8") as quantize,
        ):
            stt = backends.ParakeetSTT("org/parakeet")

        fake.from_pretrained.assert_called_once_with("org/parakeet")
        quantize.assert_called_once_with(loaded)
        self.assertEqual(stt.model, "q8")

    def test_parakeet_quantizes_linear_layers_that_fit_the_group_outside_attention(self):
        class Linear:
            def __init__(self, inputs):
                self.weight = np.zeros((4, inputs))

        fake_nn = types.SimpleNamespace(Linear=Linear, quantize=mock.Mock())
        fake_mx = types.SimpleNamespace(eval=mock.Mock())
        model = mock.Mock()
        mlx = types.SimpleNamespace(core=fake_mx, nn=fake_nn)

        with mock.patch.dict(
            sys.modules, {"mlx": mlx, "mlx.core": fake_mx, "mlx.nn": fake_nn}
        ):
            self.assertIs(backends._quantized(model), model)

        kwargs = fake_nn.quantize.call_args.kwargs
        picks = kwargs.pop("class_predicate")
        self.assertEqual(
            (fake_nn.quantize.call_args.args, kwargs),
            ((model,), {"group_size": 64, "bits": backends.PARAKEET_BITS}),
        )
        self.assertEqual(
            [
                picks(path, m)
                for path, m in (
                    ("encoder.layers.0.feed_forward1.linear1", Linear(1024)),
                    ("joint.joint_net.2", Linear(80)),
                    ("encoder.layers.0.self_attn.linear_q", Linear(1024)),
                    ("encoder.layers.0.conv", object()),
                )
            ],
            [True, False, False, False],
        )
        fake_mx.eval.assert_called_once_with(model.parameters())

    def test_the_pill_hears_delivering_just_before_the_paste(self):
        voice = app.VoiceToText(config.Config(save_history=False))
        voice.stt = mock.Mock(transcribe=lambda path: "raw words")
        voice.cleaner = mock.Mock(model_id="cleaner")
        voice.cleaner.cleanup.return_value = ("Clean words.", 0.1, 0.2)
        voice.processing = True
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        sent = []

        with (
            mock.patch.object(
                voice, "_send_live", side_effect=lambda event: sent.append(event["state"])
            ),
            mock.patch.object(
                voice, "paste_to_cursor", side_effect=lambda _text: sent.append("paste")
            ),
        ):
            voice.process_audio([np.ones((8, 1), dtype=np.float32)], 1.0)

        self.assertEqual(
            sent, ["transcribing", "cleaning", "delivering", "paste", "idle"]
        )

    def _process_ones(self, cfg: config.Config, samples: int) -> None:
        voice = app.VoiceToText(cfg)
        voice.stt = mock.Mock(transcribe=lambda path: "raw words")
        voice.processing = True
        with mock.patch.object(voice, "paste_to_cursor"):
            voice.process_audio([np.ones((samples, 1), dtype=np.float32)], 1.0)

    # --- the wake phrase (v2t/wake.py) ---------------------------------------------------------------------

    def test_wake_phrase_matches_word_for_word_or_one_sound_misheard(self):
        cases = {
            "Start dictating.": True,
            "start, dictating! the meeting notes": True,  # the dictation said straight after it
            "Stop dictating.": True,  # one sound misheard: the measured misses were mostly this
            "Please start dictating": False,  # it must open the speech, not be mentioned in it
            "Start": False,
            "": False,
        }
        self.assertEqual({text: wake.matches(text, "start dictating") for text in cases}, cases)
        self.assertFalse(wake.matches("Hey boys.", "hey voice"), "two sounds off is another phrase")
        # a phrase in any script keeps every word: "hey" alone is not "hey 你好"
        self.assertEqual(wake.words("Hey 你好, café!"), ["hey", "你好", "café"])
        self.assertFalse(wake.matches("hey everyone", "hey 你好"))
        self.assertTrue(wake.matches("Hey 你好。记一下", "hey 你好"))
        self.assertEqual(wake.strip_phrase("Hey 你好, buy milk", "hey 你好"), "buy milk")
        # Chinese runs the phrase straight into the dictation, with no space: matched and taken off letter by letter
        self.assertTrue(wake.matches("开始听写记下", "开始听写"))
        self.assertEqual(wake.strip_phrase("开始听写记下", "开始听写"), "记下")
        self.assertEqual(wake.strip_phrase("开始听写，记下牛奶。", "开始听写"), "记下牛奶。")
        self.assertFalse(wake.matches("开始", "开始听写"))
        self.assertFalse(wake.matches("开始听", "开始听写"), "most of the phrase is not the phrase")
        # Korean writes spaces between words: a phrase is a whole word there, never the start of a longer one
        # one character misheard in a long Chinese phrase: still the phrase, and the dictation after it is kept
        self.assertTrue(wake.matches("开始帮我记录文子买奶", "开始帮我记录文字"))
        self.assertEqual(wake.strip_phrase("开始帮我记录文子买奶", "开始帮我记录文字"), "买奶")
        # the separators after the phrase go, a number's sign stays
        self.assertEqual(wake.strip_phrase("Dictate -5 degrees", "dictate"), "-5 degrees")
        self.assertEqual(wake.strip_phrase("Dictate - buy milk", "dictate"), "buy milk")
        self.assertEqual(wake.strip_phrase("Dictate, -0.5 percent", "dictate"), "-0.5 percent")
        # a mark written on the phrase's last letter goes with it (Devanagari's vowel signs)
        self.assertEqual(wake.words("लिखो दूध"), ["लिखो", "दूध"])
        self.assertEqual(wake.strip_phrase("लिखो दूध खरीदो", "लिखो"), "दूध खरीदो")
        self.assertFalse(wake.matches("시작하지 마세요", "시작"))
        self.assertTrue(wake.matches("시작 메모해 줘", "시작"))
        self.assertEqual(wake.strip_phrase("시작 메모해 줘", "시작"), "메모해 줘")

    def test_wake_segmenter_cuts_speech_out_of_room_noise(self):
        rng = np.random.default_rng(0)

        def noise(seconds):
            return (rng.standard_normal(int(seconds * 16000)) * 0.003).astype(np.float32)  # about -50 dBFS

        def speech(seconds):
            t = np.arange(int(seconds * 16000)) / 16000
            return (0.1 * np.sin(2 * np.pi * 220 * t) * (0.6 + 0.4 * np.sin(2 * np.pi * 3 * t))).astype(np.float32)

        audio = np.concatenate([noise(2), speech(0.8), noise(1), speech(0.06), noise(1), speech(4), noise(1)])
        segmenter, pieces = wake.Segmenter(), []
        for start in range(0, len(audio), 1600):  # 100 ms at a time, as the microphone
            pieces += segmenter.feed(audio[start:start + 1600])
        pieces += segmenter.flush()
        seconds = [round(len(p) / 16000, 1) for p in pieces]
        # the phrase, with its onset and the pause that ended it; the click dropped; long speech cut at 2.5 s
        self.assertEqual(len(seconds), 3, seconds)
        self.assertTrue(0.9 <= seconds[0] <= 1.4, seconds)
        self.assertEqual(seconds[1], 2.5)
        self.assertTrue(1.5 <= seconds[2] <= 2.0, seconds)

    def test_wake_listens_only_through_the_macs_own_microphone(self):
        devices = [
            {"name": "Microsoft Teams Audio", "max_input_channels": 2},
            {"name": "AirPods Pro", "max_input_channels": 1},
            {"name": "MacBook Pro Speakers", "max_input_channels": 0},
            {"name": "MacBook Pro Microphone", "max_input_channels": 1},
        ]
        self.assertEqual(wake.built_in_input(devices), 3)
        self.assertIsNone(wake.built_in_input(devices[:3]), "a headset's microphone is never opened")

    def _listener(self):
        heard, busy = [], {"on": False}
        listener = wake.Listener(heard=heard.append, busy=lambda: busy["on"], device=0,
                                 open_stream=lambda callback: mock.Mock())
        return listener, heard, busy

    def test_wake_listener_hands_on_speech_and_keeps_every_sample_after_it(self):
        listener, heard, busy = self._listener()
        rng = np.random.default_rng(1)
        quiet = lambda: (rng.standard_normal(1000) * 0.001).astype(np.float32)  # noqa: E731
        loud = lambda: (0.1 * np.sin(np.arange(1000) / 3) + rng.standard_normal(1000) * 0.001).astype(np.float32)  # noqa: E731
        fed = [quiet() for _ in range(40)] + [loud() for _ in range(60)]  # 3.75 s of speech: cut at 2.5 s, mid-block
        for block in fed:
            listener.feed(block)
        self.assertEqual(len(heard), 1)
        piece = heard[0]
        self.assertLess(piece.floor_db, -55, "the room's floor before the speech, not the speech")
        audio = np.concatenate(fed)
        start = piece.ended - len(piece.piece)
        np.testing.assert_array_equal(piece.piece, audio[start:piece.ended])
        taken = []
        self.assertTrue(listener.take(piece.ended, lambda after: taken.append(after) or True))
        # the piece and what was taken join with no sample lost or given twice, though the cut fell inside a block
        np.testing.assert_array_equal(np.concatenate([piece.piece, taken[0]]), audio[start:])
        self.assertNotEqual(piece.ended % 1000, 0, "the cut fell inside a block")

    def test_wake_listener_keeps_audio_until_the_engine_has_decided(self):
        listener, heard, busy = self._listener()
        quiet = np.full(1600, 0.001, dtype=np.float32)
        loud = (0.1 * np.sin(np.arange(1600) / 3)).astype(np.float32)
        for block in [quiet] * 20 + [loud] * 8 + [quiet] * 6:
            listener.feed(block)
        ended = heard[0].ended
        busy["on"] = True  # the model is slow, and the user goes on talking for 10 s
        for _ in range(100):
            listener.feed(loud)
        self.assertEqual(len(heard), 1, "nothing said during a dictation is handed on")
        taken = []
        self.assertTrue(listener.take(ended, lambda after: taken.append(after) or True))
        self.assertGreater(len(taken[0]), 10 * 16000, "every word since the phrase, beyond the usual 4 s")
        listener.decided(ended)
        listener.feed(quiet)
        self.assertLessEqual(sum(len(b) for _, b in listener.recent), (listener.KEEP_S + 0.2) * 16000,
                             "once decided, only the last few seconds")
        self.assertFalse(listener.take(ended, lambda after: True), "evicted: no dictation with words missing")

    def test_wake_listener_ignores_speech_from_a_call_even_once_it_ends(self):
        heard, call = [], {"on": True}
        listener = wake.Listener(heard=heard.append, busy=lambda: False, device=0, in_call=lambda: call["on"],
                                 open_stream=lambda callback: mock.Mock())
        quiet = np.full(1600, 0.001, dtype=np.float32)
        loud = (0.1 * np.sin(np.arange(1600) / 3)).astype(np.float32)
        for block in [quiet] * 20 + [loud] * 8:  # the phrase said on the call
            listener.feed(block)
        call["on"] = False  # hung up before the pause after it ended the piece
        for block in [quiet] * 10:
            listener.feed(block)
        self.assertEqual(heard, [], "speech that began during a call is never a phrase")
        call["on"] = True
        for block in [loud] * 4:  # "please ..." on the call
            listener.feed(block)
        call["on"] = False
        for block in [loud] * 8 + [quiet] * 6:  # "... start dictating", still talking as the call ends
            listener.feed(block)
        self.assertEqual(heard, [], "speech going on as a call ends is not a new phrase either")
        for block in [loud] * 8 + [quiet] * 6:  # said after the call
            listener.feed(block)
        self.assertEqual(len(heard), 1)

    def test_wake_listener_after_a_call_waits_for_real_quiet_however_long_the_talk(self):
        heard, call = [], {"on": True}
        listener = wake.Listener(heard=heard.append, busy=lambda: False, device=0, in_call=lambda: call["on"],
                                 open_stream=lambda callback: mock.Mock())
        # talk: syllables, loud and soft, as speech swings (never a pause down to the room)
        talk = [(a * np.sin(np.arange(1600) / 3)).astype(np.float32) for a in (0.1, 0.03, 0.15, 0.02, 0.08)]
        louder = (0.3 * np.sin(np.arange(1600) / 3)).astype(np.float32)
        quiet = np.full(1600, 0.001, dtype=np.float32)
        for block in talk[:3] * 2:  # the listener starts during a call
            listener.feed(block)
        call["on"] = False
        for block in talk * 24 + [louder] * 8 + [quiet] * 6:  # 12 s more talk, then a louder phrase, no pause
            listener.feed(block)
        self.assertEqual(heard, [], "speech that never paused after the call is never a phrase")

    def test_a_room_that_got_noisier_during_a_call_becomes_the_floor_after_it(self):
        heard, call = [], {"on": False}
        listener = wake.Listener(heard=heard.append, busy=lambda: False, device=0, in_call=lambda: call["on"],
                                 open_stream=lambda callback: mock.Mock())
        rng = np.random.default_rng(5)
        quiet = lambda: (rng.standard_normal(1600) * 0.001).astype(np.float32)  # noqa: E731  # about -60 dBFS
        noisy = lambda: (rng.standard_normal(1600) * 0.01).astype(np.float32)  # noqa: E731  # about -40 dBFS
        loud = lambda: (0.3 * np.sin(np.arange(1600) / 3) + rng.standard_normal(1600) * 0.01).astype(np.float32)  # noqa: E731
        for _ in range(40):  # a quiet room: its floor is established
            listener.feed(quiet())
        call["on"] = True
        for _ in range(6):  # a call; a fan comes on meanwhile
            listener.feed(noisy())
        call["on"] = False
        for _ in range(110):  # 11 s of the noisier room, quiet of speech
            listener.feed(noisy())
        for block in [loud() for _ in range(8)] + [noisy() for _ in range(6)]:
            listener.feed(block)
        self.assertEqual(len(heard), 1, "the noisier room became the floor, and the phrase is heard")

    def test_after_a_call_the_mics_tiny_blocks_never_pass_for_a_pause_or_the_room(self):
        heard, call = [], {"on": True}
        listener = wake.Listener(heard=heard.append, busy=lambda: False, device=0, in_call=lambda: call["on"],
                                 open_stream=lambda callback: mock.Mock())
        tiny = lambda audio: [audio[i:i + 15] for i in range(0, len(audio), 15)]  # noqa: E731  # a Mac's own mic
        talk = (0.1 * np.sin(np.arange(32000) / 3)).astype(np.float32)  # 2 s of steady talk
        louder = (0.3 * np.sin(np.arange(12800) / 3)).astype(np.float32)
        for block in tiny(talk[:9600]):  # the listener starts during a call
            listener.feed(block)
        call["on"] = False
        for block in tiny(np.concatenate([talk, louder, np.full(9600, 0.001, dtype=np.float32)])):
            listener.feed(block)
        self.assertEqual(heard, [], "two seconds of talk in 15-sample blocks is not ten seconds of a steady room")

    def test_switched_on_during_a_call_in_a_noisy_room_it_still_hears_a_phrase_after(self):
        heard, call = [], {"on": True}
        listener = wake.Listener(heard=heard.append, busy=lambda: False, device=0, in_call=lambda: call["on"],
                                 open_stream=lambda callback: mock.Mock())
        rng = np.random.default_rng(3)
        room = lambda: (rng.standard_normal(1600) * 0.01).astype(np.float32)  # noqa: E731  # about -40 dBFS
        loud = lambda: (0.3 * np.sin(np.arange(1600) / 3) + rng.standard_normal(1600) * 0.01).astype(np.float32)  # noqa: E731
        for _ in range(6):  # switched on during a call: no room level to go by
            listener.feed(loud())
        call["on"] = False
        for block in [room() for _ in range(110)]:  # the call is over; 11 s of a noisy room, quiet of speech
            listener.feed(block)
        for block in [loud() for _ in range(8)] + [room() for _ in range(6)]:
            listener.feed(block)
        self.assertEqual(len(heard), 1, "the room's own noise became the floor, and the phrase is heard")

    def test_a_phrase_in_the_middle_of_a_long_sentence_starts_nothing(self):
        heard = []
        listener = wake.Listener(heard=heard.append, busy=lambda: False, device=0, in_call=lambda: False,
                                 open_stream=lambda callback: mock.Mock())
        # syllables, loud and soft, with no pause between: speech stays louder than the room it is heard against
        talk = [(a * np.sin(np.arange(1600) / 3)).astype(np.float32) for a in (0.1, 0.03, 0.15, 0.02, 0.08)]
        room = np.full(1600, 0.001, dtype=np.float32)
        for block in [room] * 30 + talk * 9 + [room] * 15:  # 4.5 s without a pause: cut at 2.5 s, then runs on
            listener.feed(block)
        self.assertEqual(len(heard), 1, "only the piece that opened the sentence is a candidate")
        tail = wake.Segmenter()  # a file ending mid-sentence: the piece left in hand opens nothing either
        tail.pieces(np.concatenate([room] * 30 + talk * 7))
        self.assertEqual([piece.opens for piece in tail.flush_pieces()], [False])
        for block in talk * 2 + [room] * 6:  # after a pause, a new sentence opens
            listener.feed(block)
        self.assertEqual(len(heard), 2)

    def test_a_phrase_right_after_a_dictation_that_ran_on_opens_an_utterance(self):
        heard, busy = [], {"on": False}
        listener = wake.Listener(heard=heard.append, busy=lambda: busy["on"], device=0, in_call=lambda: False,
                                 open_stream=lambda callback: mock.Mock())
        talk = [(a * np.sin(np.arange(1600) / 3)).astype(np.float32) for a in (0.1, 0.03, 0.15, 0.02, 0.08)]
        room = np.full(1600, 0.001, dtype=np.float32)
        for block in [room] * 30 + talk * 6:  # "dictate" run straight into speech: cut at 2.5 s, still talking
            listener.feed(block)
        self.assertEqual(len(heard), 1)
        busy["on"] = True  # that piece started a dictation, which records and is transcribed
        for block in talk * 2:
            listener.feed(block)
        busy["on"] = False
        for block in talk * 2 + [room] * 6:  # "dictate" again the moment it is done
            listener.feed(block)
        self.assertEqual(len(heard), 2, "after a dictation, speech opens a new utterance")

    def test_a_recording_between_two_blocks_drops_a_half_heard_phrase(self):
        heard, generation = [], {"n": 0}
        listener = wake.Listener(heard=heard.append, busy=lambda: False, device=0,
                                 generation=lambda: generation["n"], open_stream=lambda callback: mock.Mock())
        quiet = np.full(1600, 0.001, dtype=np.float32)
        loud = (0.1 * np.sin(np.arange(1600) / 3)).astype(np.float32)
        for block in [quiet] * 20 + [loud] * 4:  # a phrase begins
            listener.feed(block)
        generation["n"] += 1  # fn pressed and released before the next block: busy() never saw it
        for block in [loud] * 4 + [quiet] * 6:
            listener.feed(block)
        self.assertTrue(heard and all(h.generation == 1 for h in heard))
        onset = 5 * wake.Segmenter.FRAME  # the 150 ms a piece keeps from before its first speech frame
        self.assertTrue(all(h.ended - len(h.piece) >= 24 * 1600 - onset for h in heard),
                        "a piece begins after the recording, never with what was heard before it")

    def test_wake_dictation_ends_after_the_set_silence_however_long_the_speech(self):
        silent = []
        meter = wake.SilenceMeter(-60.0, 3, lambda: silent.append(True))
        speech = (0.1 * np.sin(np.arange(1600) / 3)).astype(np.float32)
        quiet = np.full(1600, 0.001, dtype=np.float32)
        for block in [speech] * 300:  # 30 s of steady speech: the room's floor never rises to meet it
            meter.add(block)
        self.assertEqual(silent, [], "a long monologue never reads as quiet")
        for block in [quiet] * 29:
            meter.add(block)
        self.assertEqual(silent, [], "not yet: 2.9 s")
        for block in [quiet] * 10:
            meter.add(block)
        self.assertEqual(len(silent), 1, "once, after 3 s")

    def test_a_wake_dictation_goes_on_after_a_quiet_word_in_sound_that_came_late(self):
        silent = []
        meter = wake.SilenceMeter(-60.0, 3, lambda: silent.append(True))
        quiet = np.full(16000 * 2, 0.0001, dtype=np.float32)
        word = np.full(1600, 0.004, dtype=np.float32)  # as a whole block, the four seconds are below the threshold

        meter.add(np.concatenate([quiet, word, quiet]))
        self.assertEqual(silent, [], "2 s since the word")
        meter.add(quiet)

        self.assertEqual(silent, [True])

    def test_wake_resampler_keeps_a_streams_length_and_shape_in_odd_blocks(self):
        audio = np.sin(np.arange(16000 * 2) * 2 * np.pi * 220 / 16000).astype(np.float32)
        for to in (8000, 44100, 48000):
            resampler, out, at = wake.Resampler(16000, to), [], 0
            for size in [15, 7, 512, 1, 33] * 200:  # short, odd blocks, as callbacks deliver
                out.append(resampler(audio[at:at + size]))
                at += size
            out.append(resampler(audio[at:]))
            joined = np.concatenate(out)
            whole = wake.resample(audio, 16000, to)
            # a stream: the last few output samples wait for the next block's first input sample, never more
            self.assertLessEqual(abs(len(joined) - len(whole)), -(-to // 16000), to)
            n = min(len(joined), len(whole))
            np.testing.assert_allclose(joined[:n], whole[:n], atol=2e-3, err_msg=str(to))

    def test_wake_phrase_is_taken_off_the_dictation_it_starts(self):
        cases = {
            "Start dictating, buy milk.": "buy milk.",
            "Stop dictating. Send the report today": "Send the report today",
            "Start dictating.": "",
            "Buy milk.": "Buy milk.",  # no phrase heard: nothing taken
        }
        self.assertEqual({text: wake.strip_phrase(text, "start dictating") for text in cases}, cases)

    def _wake_voice(self, heard_text: str):
        voice, _tap = self._tapper()
        voice.cfg.wake_enabled = True
        voice.cfg.wake_phrase = "start dictating"
        voice.stt = mock.Mock(sample_rate=16000, decode=mock.Mock(return_value=heard_text))
        listener = wake.Listener(heard=lambda heard: None, busy=lambda: voice.recording or voice.processing,
                                 device=0, name="MacBook Pro Microphone", open_stream=lambda callback: mock.Mock())
        for step in range(10):  # the room, then what was said after the phrase, which ended at sample 8000
            listener.feed(np.full(1600, 0.001 if step < 5 else 0.25, dtype=np.float32))
        voice.wake, voice.wake_state = listener, "listening"
        others = mock.patch.object(app.wake, "others_recording", return_value=False)
        others.start()
        self.addCleanup(others.stop)
        return voice

    def _heard(self, voice, piece=None):
        piece = np.zeros(16000, dtype=np.float32) if piece is None else piece
        return wake.Heard(piece, 8000, -60.0, voice.wake_generation)

    def test_wake_phrase_starts_a_hands_free_dictation_from_the_phrase_and_what_follows(self):
        voice = self._wake_voice("Start dictating.")
        piece = np.full(16000, 0.5, dtype=np.float32)
        app.sd.InputStream.reset_mock()

        voice._check_wake(self._heard(voice, piece))

        self.assertTrue(voice.recording)
        self.assertTrue(voice.latched, "the hotkey stops it, as it stops a double-tap's dictation")
        self.assertEqual(voice.trigger, "wake")
        app.sd.InputStream.assert_not_called()  # no microphone to open: the listener's stream feeds it
        # "start dictating, buy milk" in one breath: the piece that held the phrase, then what followed it
        np.testing.assert_array_equal(voice.frames[0][:, 0],
                                      np.concatenate([piece, np.full(8000, 0.25, dtype=np.float32)]))
        self.assertEqual(voice.frames.wake_phrase, "start dictating")
        later = np.full(1600, 0.125, dtype=np.float32)
        voice.wake.feed(later)  # and every block after, with no gap
        np.testing.assert_array_equal(voice.frames[1][:, 0], later)
        voice.audio_callback(np.ones((16, 1), dtype=np.float32), 16, object(), None)  # late, from a stream before
        self.assertEqual(len(voice.frames), 2, "only the listener's blocks are this recording's")
        self.assertIsInstance(voice.wake_meter, wake.SilenceMeter)
        self.assertEqual(voice.wake_meter.threshold, -51.0, "against the room before the phrase, carried with it")
        status = config.read_status()
        self.assertEqual((status["state"], status["hands_free"], status["wake"]), ("recording", True, "listening"))

        voice._wake_silence(wake.SilenceMeter(-60.0, 3.0, lambda: None))  # a late call from an earlier meter
        self.assertTrue(voice.recording, "silence measured for another recording never ends this one")
        voice._wake_silence(voice.wake_meter)
        self.assertFalse(voice.recording)
        self.assertIsNone(voice.wake.forward, "after the dictation, its blocks go nowhere")

    def test_wake_at_a_48_khz_capture_rate_transcribes_and_records_at_that_rate(self):
        voice = self._wake_voice("Start dictating.")
        voice.cfg.sample_rate = 48000
        voice.stt.sample_rate = 48000

        voice._check_wake(self._heard(voice))
        voice.wake.feed(np.full(1600, 0.125, dtype=np.float32))

        self.assertEqual(len(voice.stt.decode.call_args.args[0]), 48000, "the listener's 16 kHz, resampled")
        recorded = len(voice.frames[0]) + len(voice.frames[1])
        self.assertLessEqual((16000 + 8000 + 1600) * 3 - recorded, 3, "one stream at 48 kHz: at most the last samples wait")

    def test_wake_ignores_speech_that_only_mentions_the_phrase(self):
        voice = self._wake_voice("Did you say start dictating?")

        voice._check_wake(self._heard(voice))

        self.assertFalse(voice.recording)
        self.assertIsNone(voice.wake.forward)

    def test_wake_waits_while_another_app_records_or_a_dictation_is_in_hand(self):
        voice = self._wake_voice("Start dictating.")
        with mock.patch.object(app.wake, "others_recording", return_value=True):
            voice._check_wake(self._heard(voice))
        voice.processing = True
        voice._check_wake(self._heard(voice))

        self.assertFalse(voice.recording)
        voice.stt.decode.assert_not_called()  # a call's speech is never even transcribed

    def test_a_phrase_heard_before_a_dictation_is_never_acted_on_after_it(self):
        voice = self._wake_voice("Start dictating.")
        heard = self._heard(voice)
        voice.start_recording(show=False)  # the hotkey, before the model thread got to the piece
        voice.cancel_recording()
        voice._check_wake(heard)
        self.assertFalse(voice.recording)
        voice.stt.decode.assert_not_called()

        # and a hotkey press while it is being transcribed, cancelled before the transcript is in
        racing = self._heard(voice)

        def decode_meanwhile(audio):
            voice.start_recording(show=False)
            voice.cancel_recording()
            return "Start dictating."

        voice.stt.decode.side_effect = decode_meanwhile
        voice._check_wake(racing)
        self.assertFalse(voice.recording)
        self.assertIsNone(voice.wake.forward)

    def test_a_backlog_behind_a_slow_model_drains_without_transcribing_old_pieces(self):
        voice = self._wake_voice("Start dictating.")
        old = self._heard(voice)
        for _ in range(60):  # 6 s more audio before the model gets to that piece
            voice.wake.feed(np.full(1600, 0.001, dtype=np.float32))

        voice._check_wake(old)

        voice.stt.decode.assert_not_called()
        self.assertFalse(voice.recording)
        self.assertNotIn(old.ended, voice.wake.pending, "and its audio is let go")

    def test_a_piece_heard_by_a_replaced_listener_is_dropped(self):
        voice = self._wake_voice("Start dictating.")
        old_listener = wake.Listener(heard=lambda heard: None, busy=lambda: False, device=0,
                                     open_stream=lambda callback: mock.Mock())
        heard = self._heard(voice)._replace(listener=old_listener)

        voice._check_wake(heard)

        voice.stt.decode.assert_not_called()
        self.assertFalse(voice.recording)

    def test_only_the_newest_wake_piece_waits_and_a_settings_change_goes_first(self):
        voice = self._wake_voice("Start dictating.")
        first = self._heard(voice)._replace(listener=voice.wake)
        second = self._heard(voice)._replace(ended=9600, listener=voice.wake)
        voice.wake.pending.update({first.ended, second.ended})

        voice._offer_wake(first)
        voice._offer_wake(second)  # room speech faster than the model: the older piece is let go
        self.assertIs(voice.wake_candidate, second)
        self.assertNotIn(first.ended, voice.wake.pending)
        self.assertTrue(voice.jobs.empty(), "never in the job queue, so a settings change never waits on it")

        voice.reload_requested.set()
        voice._take_wake_candidate()
        voice.stt.decode.assert_not_called()  # the change goes first
        self.assertIsNone(voice.wake_candidate)
        self.assertNotIn(second.ended, voice.wake.pending)

        voice.reload_requested.clear()
        voice._offer_wake(self._heard(voice)._replace(listener=voice.wake))
        voice._take_wake_candidate()
        self.assertTrue(voice.recording, "idle: the waiting piece is considered")

    def test_a_piece_the_model_cannot_transcribe_leaves_the_engine_running(self):
        voice = self._wake_voice("")
        voice.stt.decode.side_effect = RuntimeError("Core ML said no")

        voice._check_wake(self._heard(voice))  # no raise

        self.assertFalse(voice.recording)
        voice.stt.decode.side_effect = None
        voice.stt.decode.return_value = "Start dictating."
        voice._check_wake(self._heard(voice))
        self.assertTrue(voice.recording, "the next phrase still works")

    def test_silence_ends_a_wake_dictation(self):
        voice = self._wake_voice("Start dictating.")
        voice._check_wake(self._heard(voice))

        voice.wake_meter.silent()  # as its audio callback calls it, on a thread of its own
        deadline = time.monotonic() + 2
        while not voice.processing and time.monotonic() < deadline:  # set once the stop has queued the audio
            time.sleep(0.01)

        self.assertFalse(voice.recording)
        self.assertTrue(voice.processing)
        self.assertIsNone(voice.wake_meter)
        self.assertGreater(voice.current_audio[1], 0.4, "the phrase's piece and the words after it count")

    def test_the_hotkey_pressed_while_a_wake_dictation_starts_leaves_it_a_wake_dictation(self):
        voice, _tap = self._tapper()
        held, pressed = threading.Event(), threading.Event()

        def wake_start():  # _start_from_wake holds the lock from the claim to latched
            with voice.lifecycle_lock:
                voice.trigger = "wake"
                held.set()
                pressed.wait(0.3)  # the press arrives meanwhile
                voice.recording = voice.latched = True

        starter = threading.Thread(target=wake_start)
        starter.start()
        held.wait(5)
        presser = threading.Thread(target=lambda: voice.on_press("HOTKEY"))
        presser.start()
        pressed.set()
        starter.join(5)
        presser.join(5)
        self.assertEqual(voice.trigger, "wake", "silence still ends it: the press saw it latched")

    def test_the_hotkey_pressed_while_a_wake_dictation_is_transcribed_leaves_its_trigger(self):
        voice, _tap = self._tapper()
        voice.trigger, voice.processing = "wake", True  # stopped, being transcribed; history reads its trigger
        voice.on_press("HOTKEY")
        self.assertFalse(voice.recording)
        self.assertEqual(voice.trigger, "wake")

    def test_a_second_wake_phrase_right_after_a_long_dictation_is_heard_against_the_room(self):
        heard, busy = [], {"on": False}
        listener = wake.Listener(heard=heard.append, busy=lambda: busy["on"], device=0, in_call=lambda: False,
                                 open_stream=lambda callback: mock.Mock())
        talk = (0.1 * np.sin(np.arange(1600) / 3)).astype(np.float32)
        room = np.full(1600, 0.001, dtype=np.float32)
        for block in [room] * 30 + [talk] * 40:  # the phrase runs on into 4 s of speech
            listener.feed(block)
        self.assertTrue(heard)
        first = heard[0]
        self.assertTrue(listener.take(first.ended, lambda audio: True, floor_db=first.floor_db))
        busy["on"] = True  # the dictation records, then is transcribed
        for block in [talk] * 10 + [room] * 30:
            listener.feed(block)
        busy["on"] = False
        heard.clear()
        for block in [talk] * 8 + [room] * 6:  # "dictate" again as soon as it is done
            listener.feed(block)
        self.assertEqual(len(heard), 1, "heard against the room, not the speech before")

    def test_undo_of_a_wake_dictation_keeps_it_a_wake_dictation(self):
        voice, _tap = self._tapper()
        capture = app.Capture([np.ones((16, 1), dtype=np.float32)])
        capture.wake_phrase = "dictate"
        voice.cancelled_audio = (capture, 1.0)
        voice.wake = mock.Mock(name="listener", floor_db=lambda: -60.0)
        voice.wake.name = "MacBook Pro Microphone"

        with mock.patch.object(app.sd, "query_devices", return_value={"name": "MacBook Pro Microphone"}):
            voice.undo_cancelled()

        self.assertEqual(voice.trigger, "wake", "history records it as wake-started")
        self.assertTrue(voice.latched)
        self.assertEqual(voice.frames.wake_phrase, "dictate")
        self.assertIsInstance(voice.wake_meter, wake.SilenceMeter, "silence still ends it")
        voice._wake_silence(voice.wake_meter)
        self.assertFalse(voice.recording)

    def test_undo_of_a_wake_dictation_on_another_microphone_ends_on_the_hotkey(self):
        voice, _tap = self._tapper()
        capture = app.Capture([np.ones((16, 1), dtype=np.float32)])
        capture.wake_phrase = "dictate"
        voice.cancelled_audio = (capture, 1.0)
        voice.wake = mock.Mock(name="listener", floor_db=lambda: -60.0)
        voice.wake.name = "MacBook Pro Microphone"
        with mock.patch.object(app.sd, "query_devices", return_value={"name": "AirPods Pro"}):
            voice.undo_cancelled()
        self.assertTrue(voice.recording and voice.latched)
        self.assertIsNone(voice.wake_meter, "the headset's room was never measured: no guess at its silence")

    def test_a_wake_dictation_pastes_its_words_without_the_phrase_even_after_undo(self):
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.stt = mock.Mock(transcribe=lambda path: "Start dictating, buy milk.")
        voice.processing = True
        recorded = app.Capture([np.ones((8, 1), dtype=np.float32)])
        recorded.wake_phrase = "start dictating"
        restored = app.Capture(recorded)  # as Undo copies a cancelled recording
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_audio(restored, 1.0)
        paste.assert_called_once_with("buy milk.")

    def test_a_wake_dictations_history_row_says_wake_whatever_key_came_while_it_was_transcribed(self):
        voice, tap = self._tapper()
        voice.cfg.save_history = True
        recorded = app.Capture([np.full((16000, 1), 0.1, dtype=np.float32)])
        recorded.wake_phrase, recorded.trigger = "dictate", "wake"
        voice.processing = True
        tap(at=100.0, held=0.1)  # a double tap while it is transcribed: refused, but it set the trigger
        tap(at=100.3, held=0.1)
        voice.stt = mock.Mock(transcribe=lambda path: "Dictate, buy milk.")
        with mock.patch.object(voice, "paste_to_cursor"), mock.patch.object(app.config, "append_history") as row:
            voice.process_audio(recorded, 1.0)
        self.assertEqual(row.call_args[0][0]["trigger"], "wake")

    def test_silence_never_ends_a_double_taps_dictation(self):
        voice, tap = self._tapper()
        tap(at=100.0, held=0.1)
        tap(at=100.3, held=0.1)

        voice._wake_silence()

        self.assertTrue(voice.recording, "a double-tap's dictation ends on the hotkey only")
        self.assertIsNone(voice.wake_meter, "nor does it get a silence meter")

    def test_a_wake_phrase_must_fit_in_one_breath(self):
        self.assertIsNone(wake.phrase_problem("hey voice to text"))
        self.assertIsNone(wake.phrase_problem("开始帮我记录文字"))
        with self.assertRaisesRegex(SystemExit, "at most 4 words"):
            config.set_values([("wake.phrase", "please would you start the dictation now")])
        with self.assertRaisesRegex(SystemExit, "at most 8 characters"):
            config.set_values([("wake.phrase", "请现在开始帮我记录这段文字")])

    def test_wake_settings_parse_and_refuse_nonsense(self):
        cfg = config.set_values([("wake.enabled", "true"), ("wake.phrase", "take a note"), ("wake.silence_s", "5")])
        self.assertEqual((cfg.wake_enabled, cfg.wake_phrase, cfg.wake_silence_s), (True, "take a note", 5))
        self.assertEqual(config.settings()["wake.phrase"], "take a note")
        self.assertEqual(config.set_value("wake.phrase", "你好").wake_phrase, "你好")
        for setting, raw in (("wake.silence_s", "0"), ("wake.silence_s", "61"), ("wake.phrase", " ?! "), ("wake.phrase", "__")):
            with self.assertRaises(SystemExit, msg=setting):
                config.set_value(setting, raw)
        self.assertFalse(config.Config().wake_enabled, "off until switched on")

    def test_a_portaudio_reinit_waits_for_a_stuck_wake_stream(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, wake_enabled=True))
        voice.wake = mock.Mock(close_stream=mock.Mock(return_value=False))  # PortAudio#1174: its stop hangs
        with mock.patch.object(app.sd, "_terminate") as terminate, mock.patch.object(app.sd, "_initialize"):
            with self.assertRaises(RuntimeError):
                voice._refresh_audio_devices()
        terminate.assert_not_called()  # re-initialising now would hang the hotkey thread too
        self.assertTrue(voice.wake_reopen)

    def test_a_stuck_wake_stream_at_shutdown_skips_the_portaudio_teardown(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, wake_enabled=True))
        config.ensure_dirs()
        voice.wake = mock.Mock(close_stream=mock.Mock(return_value=False))  # its stop hangs (PortAudio#1174)
        with mock.patch.object(app.os, "_exit", side_effect=SystemExit(0)) as hard_exit:
            with self.assertRaises(SystemExit):
                voice.shutdown()
        hard_exit.assert_called_once_with(0)
        voice.wake.close_stream.assert_called_once_with(wait=app.MIC_STUCK_S)

    def test_a_healthy_listener_still_closing_at_shutdown_is_waited_for(self):
        closing = threading.Event()
        listener = wake.Listener(heard=lambda h: None, busy=lambda: False, device=0,
                                 open_stream=lambda callback: mock.Mock(stop=lambda: closing.wait(0.2)))
        listener.start()
        listener.stop()  # closing on its own thread, as shutdown starts it

        self.assertTrue(listener.close_stream(wait=2), "a close that ends within the wait counts as closed")

    def test_a_replaced_listener_still_stopping_holds_back_reinit_and_shutdown(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, wake_enabled=False))
        config.ensure_dirs()
        stuck = threading.Event()
        old = wake.Listener(heard=lambda h: None, busy=lambda: False, device=0,
                            open_stream=lambda callback: mock.Mock(stop=lambda: stuck.wait(5)))
        old.start()
        voice.wake = old
        voice._start_wake()  # wake switched off: the listener goes, its stream still stopping
        self.assertIsNone(voice.wake)
        self.assertEqual(voice.wake_retired, [old])
        with mock.patch.object(app.sd, "_terminate") as terminate, mock.patch.object(app.sd, "_initialize"):
            with self.assertRaises(RuntimeError):
                voice._refresh_audio_devices()
        terminate.assert_not_called()
        with mock.patch.object(app, "MIC_STUCK_S", 0.05), \
                mock.patch.object(app.os, "_exit", side_effect=SystemExit(0)) as hard_exit:
            with self.assertRaises(SystemExit):
                voice.shutdown()
        hard_exit.assert_called_once_with(0)
        stuck.set()

    def test_a_call_that_begins_while_the_phrase_is_checked_starts_nothing(self):
        voice = self._wake_voice("")
        calls = iter([False, True])  # no call when the check starts, one by the time the transcript is in

        with mock.patch.object(app.wake, "others_recording", side_effect=lambda pids: next(calls)):
            voice.stt.decode.return_value = "Start dictating."
            voice._check_wake(self._heard(voice))

        self.assertFalse(voice.recording)
        self.assertIsNone(voice.wake.forward)

    def test_a_portaudio_reinit_closes_the_wake_stream_and_opens_it_again_once_idle(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, wake_enabled=True))
        voice.wake = mock.Mock(close_stream=mock.Mock(return_value=True))
        with mock.patch.object(app.sd, "_terminate"), mock.patch.object(app.sd, "_initialize"):
            voice._refresh_audio_devices()
        voice.wake.close_stream.assert_called_once()
        self.assertTrue(voice.wake_reopen)

        voice.recording = True
        with mock.patch.object(voice, "_start_wake") as start:
            voice._reopen_wake()
            start.assert_not_called()  # not while a dictation records
            voice.recording = False
            voice._reopen_wake()
            start.assert_called_once()
        self.assertFalse(voice.wake_reopen)

    def test_holding_the_hotkey_is_not_hands_free_in_the_status(self):
        voice, tap = self._tapper()
        voice.on_press("HOTKEY")
        voice.hold_timer.fire()

        self.assertEqual(config.read_status()["state"], "recording")
        self.assertFalse(config.read_status()["hands_free"])

    def test_the_last_recording_is_kept_as_a_private_wav(self):
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        self._process_ones(config.Config(cleanup_enabled=False), 8)
        self._process_ones(config.Config(cleanup_enabled=False), 24)  # replaces it

        kept = config.last_audio_path()
        rate, pcm = wavfile.read(kept)
        self.assertEqual(
            (rate, pcm.shape, pcm.dtype), (16000, (24,), np.dtype("int16"))
        )
        self.assertEqual(kept.stat().st_mode & 0o777, 0o600)
        self.assertFalse(kept.with_suffix(".wav.tmp").exists())

    def test_turning_off_kept_recordings_deletes_them_at_once(self):
        config.ensure_dirs()
        for setting, value in (("behavior.keep_last_audio", False), ("behavior.keep_audio_count", 0)):
            voice, _events, _states = self._running_voice()
            voice._keep_audio(np.zeros((8, 1), dtype=np.float32))
            self._apply(voice, **{"behavior.save_history": False})
            self.assertEqual(len(config.kept_recordings()), 1, "another setting deletes nothing")

            self._apply(voice, **{setting: value})

            self.assertEqual((config.kept_recordings(), config.last_audio_path().exists()), ([], False), setting)
            config.set_value("behavior.keep_last_audio", "true")

    def test_turning_off_kept_recordings_deletes_them_with_no_engine_running(self):
        config.ensure_dirs()
        kept = config.recordings_dir() / "2026-12-24T10-00-00Z-1.wav"
        for setting, value in (("behavior.keep_last_audio", "false"), ("behavior.keep_audio_count", "0")):
            config.recordings_dir().mkdir(parents=True, exist_ok=True)
            for path in (kept, config.last_audio_path()):
                path.write_bytes(b"RIFF")
            with contextlib.redirect_stdout(io.StringIO()):
                cli.cmd_config(["set", "behavior.save_history", "false"])
                self.assertTrue(kept.exists(), "another setting deletes nothing")

                cli.cmd_config(["set", setting, value])

                self.assertEqual((kept.exists(), config.last_audio_path().exists()), (False, False), setting)
                cli.cmd_config(["set", "behavior.keep_last_audio", "true"])

    def test_keep_last_audio_off_writes_no_wav_and_removes_an_old_one(self):
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        config.ensure_dirs()
        config.last_audio_path().write_bytes(b"stale")
        config.recordings_dir().mkdir(parents=True, exist_ok=True, mode=0o700)
        (config.recordings_dir() / "2026-12-06T18-09-36Z-1.wav").write_bytes(b"stale")
        self._process_ones(
            config.Config(cleanup_enabled=False, keep_last_audio=False), 8
        )
        self.assertFalse(config.last_audio_path().exists())
        self.assertEqual(config.kept_recordings(), [])
        self.assertEqual(config.read_status()["state"], "idle")

        # keep_audio_count = 0 also disables retention and removes kept audio
        config.last_audio_path().write_bytes(b"stale")
        config.recordings_dir().mkdir(parents=True, exist_ok=True, mode=0o700)
        (config.recordings_dir() / "2026-12-06T18-09-36Z-2.wav").write_bytes(b"stale")
        self._process_ones(
            config.Config(cleanup_enabled=False, keep_last_audio=True, keep_audio_count=0), 8
        )
        self.assertFalse(config.last_audio_path().exists())
        self.assertEqual(config.kept_recordings(), [])

    def test_recent_recordings_are_kept_up_to_keep_audio_count_and_matched_to_history(self):
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        cfg = config.Config(cleanup_enabled=False, keep_audio_count=3)
        for samples in (8, 16, 24, 32):
            self._process_ones(cfg, samples)

        rows = config.read_history()
        self.assertEqual(len(rows), 4)
        kept = config.kept_recordings()
        self.assertEqual(len(kept), 3)
        self.assertEqual(stat.S_IMODE(config.recordings_dir().stat().st_mode), 0o700)
        self.assertIsNone(config.recording_for_id(rows[0]["id"]))

        for row, expected_samples in zip(rows[1:], (16, 24, 32)):
            path = config.recording_for_id(row["id"], row["ts"])
            self.assertIsNotNone(path)
            self.assertEqual(
                path.name,
                f"{config.recording_stamp(row['ts'])}-{row['id']}.wav",
            )
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            rate, pcm = wavfile.read(path)
            self.assertEqual((rate, pcm.shape), (16000, (expected_samples,)))

        # A stale file sharing only the row id (e.g. from a rebuilt history.sqlite)
        # must not match a newer row with a different timestamp.
        stale = config.recordings_dir() / f"2020-01-01T00-00-00Z-{rows[0]['id']}.wav"
        stale.write_bytes(b"old")
        self.assertIsNone(config.recording_for_id(rows[0]["id"], rows[0]["ts"]))

        last = config.last_audio_path()
        self.assertEqual(wavfile.read(last)[1].shape, (32,))
        self.assertEqual(last.stat().st_ino, config.recording_for_id(rows[-1]["id"], rows[-1]["ts"]).stat().st_ino)

        code, out, _err = self._history_output([])
        self.assertEqual(code, 0)
        self.assertIn(config.recording_for_id(rows[-1]["id"], rows[-1]["ts"]).name, out)
        self.assertNotIn(stale.name, out)

    def test_recent_recordings_keep_last_n_when_history_is_off(self):
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        cfg = config.Config(cleanup_enabled=False, save_history=False, keep_audio_count=3)
        # 6 recordings in one UTC second (> 2 * keep_audio_count): pruned names must not
        # be reused and mis-sorted ahead of newer recordings.
        for samples in (8, 16, 24, 32, 40, 48):
            self._process_ones(cfg, samples)

        kept = config.kept_recordings()
        self.assertEqual([wavfile.read(p)[1].shape[0] for p in kept], [32, 40, 48])
        self.assertEqual(wavfile.read(config.last_audio_path())[1].shape, (48,))

    def test_keep_audio_count_config_defaults_sets_and_validates(self):
        self.assertEqual(config.load().keep_audio_count, 10)
        config.set_value("behavior.keep_audio_count", "5")
        self.assertEqual(config.load().keep_audio_count, 5)
        for bad in ("-1", "ten"):
            with self.assertRaises(SystemExit):
                config.set_value("behavior.keep_audio_count", bad)
        config.write_config("[behavior]\nkeep_audio_count = true\n")
        with self.assertRaises(SystemExit):
            config.load()
        # --path still prints all four paths even when config.toml is invalid
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = cli.cmd_config(["--path"])
        self.assertEqual(code, 0)
        for label in ("home:", "config:", "history:", "audio:"):
            self.assertIn(label, output.getvalue())

    def _fake_parakeet_stt(self):
        """A ParakeetSTT wired to fake mlx/parakeet_mlx modules; returns (stt, sizes, clear_cache, modules)."""
        sizes: list[int] = []
        model = mock.Mock()
        model.preprocessor_config.sample_rate = 16000
        model.preprocessor_config.hop_length = 160
        model.generate.side_effect = lambda mel: (
            sizes.append(mel[1]) or [mock.Mock(text=f" part{len(sizes)} ")]
        )
        fake_mx = types.SimpleNamespace(array=np.asarray, clear_cache=mock.Mock())
        audio_module = types.SimpleNamespace(
            get_logmel=mock.Mock(side_effect=lambda pcm, cfg: ("mel", pcm.size))
        )
        stt = object.__new__(backends.ParakeetSTT)  # no model download
        stt.model = model
        modules = {
            "mlx": mock.Mock(core=fake_mx),
            "mlx.core": fake_mx,
            "parakeet_mlx": mock.Mock(audio=audio_module),
            "parakeet_mlx.audio": audio_module,
        }
        return stt, sizes, fake_mx.clear_cache, modules

    def test_parakeet_decode_runs_the_model_frees_its_buffers_and_skips_a_sub_hop_piece(self):
        model = mock.Mock()
        model.preprocessor_config.sample_rate = 16000
        model.preprocessor_config.hop_length = 160
        model.generate.return_value = [mock.Mock(text=" piece words ")]
        fake_mx = types.SimpleNamespace(array=np.asarray, clear_cache=mock.Mock())
        audio_module = types.SimpleNamespace(
            get_logmel=mock.Mock(side_effect=lambda pcm, cfg: ("mel", pcm.size))
        )
        stt = object.__new__(backends.ParakeetSTT)  # no model download
        stt.model = model

        with mock.patch.dict(
            sys.modules,
            {
                "mlx": mock.Mock(core=fake_mx),
                "mlx.core": fake_mx,
                "parakeet_mlx": mock.Mock(audio=audio_module),
                "parakeet_mlx.audio": audio_module,
            },
        ):
            text = stt.decode(np.ones((16000, 1), dtype=np.float32))
            short = stt.decode(np.ones(100, dtype=np.float32))

        self.assertEqual((text, short), ("piece words", ""))
        model.generate.assert_called_once_with(("mel", 16000))
        model.transcribe_stream.assert_not_called()
        fake_mx.clear_cache.assert_called_once()  # after the decode: freed buffers go back

    def test_parakeet_decode_and_transcribe_cut_long_audio_into_pieces(self):
        stt, sizes, clear_cache, modules = self._fake_parakeet_stt()
        long_audio = self._speech_with_pauses(70, (27.0, 58.0))
        short_audio = np.full(16000 * 59, 0.5, dtype=np.float32)

        with (
            mock.patch.dict(sys.modules, modules),
            mock.patch.object(backends, "read_audio", return_value=long_audio) as read,
        ):
            empty = stt.decode(np.zeros((0, 1), dtype=np.float32))
            short_text = stt.decode(short_audio)
            sizes_after_short = list(sizes)
            sizes.clear()
            long_text = stt.decode(long_audio)
            sizes_after_decode = list(sizes)
            sizes.clear()
            file_text = stt.transcribe("long.wav")

        self.assertEqual(empty, "")
        self.assertEqual((short_text, sizes_after_short), ("part1", [16000 * 59]))
        self.assertEqual(long_text, "part1 part2 part3")
        self.assertEqual(sizes_after_decode, list(self._PIECE_SIZES))
        self.assertEqual(file_text, "part1 part2 part3")
        self.assertEqual(sizes, list(self._PIECE_SIZES))
        read.assert_called_once_with("long.wav", 16000)
        stt.model.transcribe.assert_not_called()
        self.assertEqual(clear_cache.call_count, 1 + 3 + 3)

    @staticmethod
    def _speech_with_pauses(seconds: float, pauses_at: tuple[float, ...]) -> np.ndarray:
        """Steady 'speech' with one 100 ms silence starting at each of `pauses_at`."""
        audio = np.full(int(16000 * seconds), 0.5, dtype=np.float32)
        for at in pauses_at:
            audio[int(16000 * at) : int(16000 * at) + 1600] = 0.0
        return audio

    def test_pieces_are_cut_at_the_pause_nearest_each_mark_once_the_cut_is_known(self):
        audio = self._speech_with_pauses(70, (27.0, 58.0))
        decoded: list[int] = []
        pieces = backends.PieceDecoder(
            lambda piece: decoded.append(piece.size) or f"p{len(decoded)}", 16000
        )
        stepped_at: list[int] = []

        for second in range(70):
            pieces.add(audio[second * 16000 : (second + 1) * 16000])
            if pieces.step():
                stepped_at.append(second + 1)
        text = pieces.finish()

        # cut 1: the pause in 25-35 s, at 27.05 s, known at 35 s; cut 2: the pause
        # within 5 s of 27.05 + 30 s, at 58.05 s, known at 62.05 s; the rest on finish
        self.assertEqual(stepped_at, [35, 63])
        self.assertEqual(decoded, [432800, 496000, 1120000 - 928800])
        self.assertEqual(text, "p1 p2 p3")
        self.assertEqual(
            (pieces.pieces, pieces.decoded_samples, pieces.pending_samples),
            (3, 1120000, 0),
        )

    def test_a_cut_finds_the_quietest_moment_of_a_faint_pause_after_loud_speech(self):
        # the pause's energy is a billionth of the speech's before it, too little for float32 sums to hold
        rng = np.random.default_rng(1)
        audio = rng.normal(0, 0.2, 40 * 16000).astype(np.float32)
        audio[26 * 16000 : 29 * 16000] = rng.normal(0, 0.0005, 3 * 16000)
        audio[28 * 16000 : 28 * 16000 + 1600] = 0.0
        decoded: list[int] = []
        pieces = backends.PieceDecoder(lambda piece: decoded.append(piece.size) or "", 16000)
        pieces.add(audio)

        pieces.finish()

        self.assertEqual(decoded, [28 * 16000 + 800, 12 * 16000 - 800])

    def test_a_piece_with_no_words_leaves_no_gap_in_the_text(self):
        replies = iter(["first", "  ", "third"])
        pieces = backends.PieceDecoder(lambda piece: next(replies), 16000)
        pieces.add(self._speech_with_pauses(70, (27.0, 58.0)))

        self.assertEqual(pieces.finish(), "first third")
        self.assertEqual(pieces.pieces, 3)

    @staticmethod
    def _coreml_with_window(window) -> coreml.CoreMLParakeet:
        """A CoreMLParakeet whose one-window decode is `window`; no model files."""
        model = object.__new__(coreml.CoreMLParakeet)
        model.window = window
        return model

    def test_coreml_cuts_long_audio_at_the_pause_nearest_each_12_s_mark(self):
        audio = self._speech_with_pauses(40, (10.0, 21.0, 31.5))
        sizes: list[int] = []
        model = self._coreml_with_window(
            lambda piece: sizes.append(piece.size) or f"w{len(sizes)}"
        )

        text = model.decode(audio)

        # each cut: the middle of the silent 0.1 s within 9-15 s of the last cut
        self.assertEqual(sizes, [160800, 176000, 168000, 135200])
        self.assertEqual(text, "w1 w2 w3 w4")

    def test_coreml_never_hands_a_window_more_than_15_s(self):
        noise = np.random.default_rng(0).uniform(-1, 1, 16000 * 100).astype(np.float32)
        for samples in (coreml.WINDOW, coreml.WINDOW + 1, noise.size):
            sizes: list[int] = []
            model = self._coreml_with_window(lambda piece: sizes.append(piece.size) or "")

            model.decode(noise[:samples])

            self.assertLessEqual(max(sizes), coreml.WINDOW, samples)
            self.assertEqual(sum(sizes), samples)

    def test_coreml_decodes_audio_under_one_window_in_one_piece(self):
        sizes: list[int] = []
        model = self._coreml_with_window(lambda piece: sizes.append(piece.size) or "hi")

        text = model.decode(np.full((16000 * 14, 1), 0.5, dtype=np.float32))

        self.assertEqual((text, sizes), ("hi", [16000 * 14]))

    @staticmethod
    def _tdt_fakes(script: list[tuple[int, int]]):
        """A joint replying from `script` in order and a prediction network whose
        output and state name the token and step; both record their calls."""
        replies = iter(script)
        joint_calls: list[tuple[int, str]] = []
        predict_calls: list[tuple[int, str]] = []

        def joint(t, out):
            joint_calls.append((t, out))
            return next(replies)

        def predict(token, state):
            predict_calls.append((token, state))
            return f"out:{token}", f"s{len(predict_calls)}"

        return joint, predict, joint_calls, predict_calls

    def test_tdt_greedy_follows_durations_and_steps_past_a_zero_length_blank(self):
        blank = coreml.BLANK
        joint, predict, joint_calls, predict_calls = self._tdt_fakes(
            [(5, 0), (6, 2), (blank, 0), (7, 1)]
        )

        tokens = coreml.tdt_greedy(4, joint, predict, "s0")

        self.assertEqual(tokens, [5, 6, 7])
        # 5 with duration 0 stays on frame 0; 6 jumps two frames; the blank's 0 is one
        self.assertEqual(
            joint_calls,
            [(0, f"out:{blank}"), (0, "out:5"), (2, "out:6"), (3, "out:6")],
        )
        # the blank starts the network off and is never fed back
        self.assertEqual(
            predict_calls, [(blank, "s0"), (5, "s1"), (6, "s2"), (7, "s3")]
        )

    def test_tdt_greedy_moves_on_after_max_symbols_tokens_on_one_frame(self):
        joint, predict, joint_calls, _ = self._tdt_fakes([(9, 0)] * 6 + [(1, 0)] * 20)

        tokens = coreml.tdt_greedy(2, joint, predict, None, max_symbols=3)

        self.assertEqual(tokens, [9] * 6)
        self.assertEqual([t for t, _ in joint_calls], [0, 0, 0, 1, 1, 1])

    def test_detokenize_joins_word_pieces_and_drops_unknown_ids(self):
        vocab = {1: "\u2581hel", 2: "lo", 3: "\u2581world"}

        self.assertEqual(coreml.detokenize([1, 2, 99, 3], vocab), "hello world")

    def test_coreml_window_feeds_each_model_its_inputs_and_threads_the_decoder_state(self):
        blank = coreml.BLANK
        seen: dict[str, list] = {"pre": [], "enc": [], "dec": [], "joint": []}

        def fake(name, reply):
            def predict(inputs):
                seen[name].append(inputs)
                return reply(inputs)

            return types.SimpleNamespace(predict=predict)

        frames = np.arange(4, dtype=np.float32).reshape(1, 1, 4)  # frame t holds t
        script = {0: (10, 1), 1: (blank, 1), 2: (11, 2)}  # frame 3 is skipped
        model = self._bare_coreml()
        mel = np.full((1, 2, 3), 7.0, dtype=np.float32)
        model.pre = fake("pre", lambda i: {"mel": mel, "mel_length": np.array([7])})
        model.enc = fake(
            "enc", lambda i: {"encoder": frames, "encoder_length": np.array([4])}
        )
        model.dec = fake(
            "dec",
            lambda i: {
                "decoder": i["targets"],
                "h_out": i["h_in"] + 1,
                "c_out": i["c_in"] + 2,
            },
        )
        model.joint = fake(
            "joint", lambda i: dict(zip(("token_id", "duration"), map(
                np.array, script[int(i["encoder_step"].item())]
            )))
        )
        model.vocab = {10: "\u2581hello", 11: "\u2581world"}
        pcm = np.full(16000, 0.25, dtype=np.float32)

        text = model.window(pcm)

        self.assertEqual(text, "hello world")
        (pre,) = seen["pre"]
        self.assertEqual(pre["audio_signal"].shape, (1, coreml.WINDOW))
        self.assertEqual(float(pre["audio_signal"][0, :16000].min()), 0.25)
        self.assertEqual(float(np.abs(pre["audio_signal"][0, 16000:]).max()), 0.0)
        self.assertEqual(pre["audio_length"].tolist(), [16000])
        (enc,) = seen["enc"]
        self.assertEqual((enc["mel"].tolist(), enc["mel_length"].dtype), (mel.tolist(), np.int32))
        self.assertEqual(
            [(int(d["targets"].item()), float(d["h_in"].max()), float(d["c_in"].max()))
             for d in seen["dec"]],
            [(blank, 0.0, 0.0), (10, 1.0, 2.0), (11, 2.0, 4.0)],
        )
        self.assertEqual(seen["dec"][0]["h_in"].shape, coreml.DECODER_STATE)
        self.assertEqual(
            [(int(j["encoder_step"].item()), int(j["decoder_step"].item()))
             for j in seen["joint"]],
            [(0, blank), (1, 10), (2, 10)],
        )

    @staticmethod
    def _bare_coreml() -> coreml.CoreMLParakeet:
        """A CoreMLParakeet with no model files loaded; set its four models yourself."""
        model = object.__new__(coreml.CoreMLParakeet)
        model._held = {}
        return model

    def test_coreml_holds_each_input_until_core_ml_lets_go_of_it(self):
        # coremltools 9.0 releases NumPy inputs on Core ML's queue without the GIL a
        # second after predict(); if that drops the last reference, Python 3.12+
        # segfaults (#66). v2t hands predict() copies it keeps until Core ML is done.
        retained: list[np.ndarray] = []  # what Core ML still holds

        def predict(inputs):
            retained.extend(inputs.values())
            return {"out": np.zeros(1, np.float32)}

        model = self._bare_coreml()
        mine = np.ones((1, 4), np.float32)
        view = np.arange(8, dtype=np.float32).reshape(2, 4)[:, 1:3]  # not contiguous

        model._predict(types.SimpleNamespace(predict=predict), {"a": mine, "b": view})

        self.assertEqual(len(retained), 2)
        self.assertTrue(all(any(a is h for h in model._held.values()) for a in retained))
        self.assertFalse(any(a is mine or a is view for a in retained), "private copies")
        self.assertTrue(all(a.flags.c_contiguous for a in retained))
        self.assertEqual(retained[1].tolist(), view.tolist())
        self.assertEqual(retained[1].dtype, np.float32)

        del retained[0]  # Core ML let go of the first, still holds the second
        model._release_held()
        self.assertEqual(len(model._held), 1)
        self.assertIs(next(iter(model._held.values())), retained[0])
        retained.clear()
        model._release_held()
        self.assertEqual(model._held, {})

    def _coreml_load_logs(
        self, clock: list[float], runtime_name: str = "libcoremlpython"
    ) -> list[str]:
        """The lines CoreMLParakeet logs while loading, with `clock` as perf_counter's
        readings: before and after loading the Core ML runtime, then before and after each model."""
        logged: list[str] = []
        sink = app.logger.add(lambda m: logged.append(str(m).strip()), format="{message}")
        self.addCleanup(app.logger.remove, sink)
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in coreml.FILES[:4]:
                (folder / name).mkdir()
            (folder / coreml.FILES[4]).write_text("{}")
            with (
                mock.patch.object(
                    coreml,
                    "_import_coreml_runtime",
                    return_value=(mock.Mock(), runtime_name),
                ),
                mock.patch.object(coreml.time, "perf_counter", side_effect=clock),
            ):
                coreml.CoreMLParakeet(folder)
        return logged

    def test_coreml_load_logs_the_import_and_each_model_and_names_one_prepared(self):
        logged = self._coreml_load_logs(
            [0.0, 25.4, 30.0, 30.1, 31.0, 43.6, 44.0, 44.1, 45.0, 45.2],
            runtime_name="coremltools",
        )

        self.assertEqual(logged, [
            "import coremltools 25.4s",
            "Core ML models: Preprocessor 0.1s, Encoder_v2 12.6s, Decoder 0.1s, JointDecisionv3 0.2s",
            "Core ML prepared Encoder_v2 for the Neural Engine instead of reading its cache: "
            "a first load, or macOS had cleared that cache",
        ])

    def test_coreml_slow_cpu_only_preprocessor_is_not_called_neural_engine_preparation(self):
        logged = self._coreml_load_logs([0.0, 0.01, 2.0, 6.0, 7.0, 7.1, 8.0, 8.1, 9.0, 9.2])

        self.assertEqual(logged, [
            "import libcoremlpython 0.0s",
            "Core ML models: Preprocessor 4.0s, Encoder_v2 0.1s, Decoder 0.1s, JointDecisionv3 0.2s",
        ])

    def test_coreml_load_with_its_cache_warm_says_nothing_was_prepared_again(self):
        logged = self._coreml_load_logs([0.0, 0.01, 2.0, 2.1, 3.0, 3.09, 4.0, 4.1, 5.0, 5.2])

        self.assertEqual(logged, [
            "import libcoremlpython 0.0s",
            "Core ML models: Preprocessor 0.1s, Encoder_v2 0.1s, Decoder 0.1s, JointDecisionv3 0.2s",
        ])

    def test_coreml_direct_proxy_loads_models_and_converts_float16_inputs(self):
        init_calls: list[tuple] = []
        predict_calls: list[tuple[dict, object]] = []

        class FakeProxy:
            def __init__(self, path, compute_units, function_name, hints, asset):
                init_calls.append((path, compute_units, function_name, hints, asset))

            def predict(self, data, state):
                predict_calls.append((data, state))
                return {"out": np.zeros(1, np.float32)}

        fake_native = types.SimpleNamespace(_MLModelProxy=FakeProxy)
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in coreml.FILES[:4]:
                (folder / name).mkdir()
            (folder / coreml.FILES[4]).write_text("{}")

            with (
                mock.patch.object(coreml, "_import_libcoremlpython", return_value=fake_native),
                mock.patch.object(
                    coreml, "_import_coremltools", side_effect=AssertionError("should not import coremltools")
                ),
            ):
                model = coreml.CoreMLParakeet(folder)

        self.assertEqual(
            init_calls,
            [
                (str(folder / coreml.FILES[0]), "CPU_ONLY", "", {}, None),
                (str(folder / coreml.FILES[1]), "CPU_AND_NE", "", {}, None),
                (str(folder / coreml.FILES[2]), "CPU_AND_NE", "", {}, None),
                (str(folder / coreml.FILES[3]), "CPU_AND_NE", "", {}, None),
            ],
        )

        # Through _predict: float16 becomes a private C-contiguous float32 array kept in _held.
        f16 = np.array([1.5, -2.0], dtype=np.float16)
        i32 = np.array([7], dtype=np.int32)
        model._predict(model.pre, {"a": f16, "b": i32})
        sent, state = predict_calls[-1]
        self.assertIsNone(state)
        self.assertEqual(sent["a"].dtype, np.float32)
        self.assertEqual(sent["b"].dtype, np.int32)
        self.assertEqual(sent["a"].tolist(), [1.5, -2.0])
        self.assertIs(model._held[id(sent["a"])], sent["a"])

        # Directly on _ProxyCompiledModel.predict: float16 is also cast without mutating caller's dict.
        raw = {"x": np.array([0.5], dtype=np.float16)}
        model.pre.predict(raw)
        sent_direct, state_direct = predict_calls[-1]
        self.assertIsNone(state_direct)
        self.assertEqual(sent_direct["x"].dtype, np.float32)
        self.assertEqual(raw["x"].dtype, np.float16)

        with self.assertRaises(TypeError):
            model.pre.predict(["not-a-dict"])

    def test_coreml_falls_back_to_full_coremltools_when_so_is_missing_or_incompatible(self):
        fake_ct = mock.Mock()
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in coreml.FILES[:4]:
                (folder / name).mkdir()
            (folder / coreml.FILES[4]).write_text("{}")

            # 1. Missing .so -> falls back to _import_coremltools()
            with (
                mock.patch.dict(sys.modules),
                mock.patch.object(coreml, "_find_libcoremlpython", return_value=None),
                mock.patch.object(coreml, "_import_coremltools", return_value=fake_ct) as full_import,
            ):
                sys.modules.pop("coremltools.libcoremlpython", None)
                runtime, label = coreml._import_coreml_runtime()
            self.assertIs(runtime, fake_ct)
            self.assertEqual(label, "coremltools")
            full_import.assert_called_once_with()

            # 2. Incompatible _MLModelProxy constructor -> falls back to ct.models.CompiledMLModel
            def bad_proxy(*_args):
                raise TypeError("signature changed")

            fake_native = types.SimpleNamespace(_MLModelProxy=bad_proxy)
            with (
                mock.patch.object(coreml, "_import_libcoremlpython", return_value=fake_native),
                mock.patch.object(coreml, "_import_coremltools", return_value=fake_ct) as full_import2,
            ):
                runtime2, label2 = coreml._import_coreml_runtime()
                self.assertEqual(label2, "libcoremlpython")
                with self.assertRaises(TypeError):
                    runtime2.models.CompiledMLModel(123, compute_units="CPU_ONLY")
                full_import2.assert_not_called()
                runtime2.models.CompiledMLModel("/m.mlmodelc", compute_units="CPU_AND_NE")
                full_import2.assert_called_once_with()
                fake_ct.models.CompiledMLModel.assert_called_once_with(
                    "/m.mlmodelc", compute_units=fake_ct.ComputeUnit.CPU_AND_NE
                )

    def test_coreml_direct_load_skips_coremltools_and_allows_later_full_import(self):
        # Fresh subprocess: real libcoremlpython loads without importing coremltools,
        # and a subsequent full import (e.g. Bark 3.0 Pro compile) reuses the same module.
        if coreml._find_libcoremlpython() is None:
            self.skipTest("coremltools native library not installed in this environment")
        probe = (
            "import sys; from v2t import coreml; "
            "rt, label = coreml._import_coreml_runtime(); "
            "assert label == 'libcoremlpython', label; "
            "assert 'coremltools' not in sys.modules; "
            "assert 'coremltools.libcoremlpython' in sys.modules; "
            "first = sys.modules['coremltools.libcoremlpython']._MLModelProxy; "
            "ct = coreml._import_coremltools(); "
            "assert ct.models.model._MLModelProxy is first; "
            "print('OK')"
        )
        run = subprocess.run([sys.executable, "-c", probe], capture_output=True, text=True, check=False)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.strip().splitlines()[-1], "OK")

    def test_coreml_without_its_model_files_names_the_missing_ones(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in coreml.FILES[:3]:
                (folder / name).mkdir()

            with self.assertRaises(SystemExit) as caught:
                coreml.CoreMLParakeet(folder)

        message = str(caught.exception)
        self.assertIn("missing: JointDecisionv3.mlmodelc, parakeet_v3_vocab.json", message)
        self.assertIn("FluidInference/parakeet-tdt-0.6b-v3-coreml", message)

    def test_coreml_without_coremltools_says_to_reinstall(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in coreml.FILES:
                (folder / name).touch()

            with (
                mock.patch.dict(sys.modules, {"coremltools": None}),
                self.assertRaises(SystemExit) as caught,
            ):
                coreml.CoreMLParakeet(folder)

        self.assertIn("reinstall voice2text", str(caught.exception))

    def test_coreml_without_its_native_library_says_to_reinstall_on_python_3_13(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in coreml.FILES:
                (folder / name).touch()

            with (
                mock.patch.dict(
                    sys.modules,
                    {
                        "coremltools": types.ModuleType("coremltools"),
                        "coremltools.libcoremlpython": None,
                    },
                ),
                self.assertRaises(SystemExit) as caught,
            ):
                coreml.CoreMLParakeet(folder)

        self.assertIn("uv tool install --reinstall --python 3.13 --compile-bytecode voice2text", str(caught.exception))

    def test_parakeet_coreml_decodes_and_cuts_held_pieces_on_core_ml_without_mlx(self):
        windows: list[tuple[tuple, np.dtype]] = []
        core_ml = self._coreml_with_window(
            lambda pcm: windows.append((pcm.shape, pcm.dtype)) or "core ml words"
        )

        with (
            mock.patch.object(coreml, "CoreMLParakeet", return_value=core_ml) as load,
            mock.patch.object(coreml, "model_folder", return_value=Path("/models")) as folder,
            mock.patch.dict(sys.modules, {"parakeet_mlx": None, "mlx": None}),
        ):
            stt = backends.make_stt("parakeet-coreml")
            text = stt.decode(np.ones((16000, 1), dtype=np.float64))
            pieces = stt.pieces()
            pieces.add(np.ones(16000 * 20, dtype=np.float32))
            stepped = pieces.step()

        folder.assert_called_once_with(None)
        load.assert_called_once_with(Path("/models"), 0.0, short_windows=False)
        self.assertEqual(text, "core ml words")
        # the whole-file decode as one window; then one piece cut within 3 s of the
        # 12 s mark, known once 15 s are in
        self.assertEqual(stepped, True)
        self.assertEqual(
            windows, [((16000,), np.float32), ((16000 * 9 + 800,), np.float32)]
        )
        self.assertEqual(
            (stt.streaming, stt.sample_rate), (True, 16000)
        )
        self.assertFalse(hasattr(stt, "stream"))

    def test_coreml_model_folder_prefers_fluidaudio_then_downloads_only_its_files(self):
        with tempfile.TemporaryDirectory() as directory:
            fluid = Path(directory) / "fluid"
            fluid.mkdir()
            snapshot = Path(directory) / "snapshot"
            for name in coreml.FILES:
                if name.endswith(".mlmodelc"):
                    (snapshot / name).mkdir(parents=True)
                    (snapshot / name / "coremldata.bin").touch()
                else:
                    snapshot.mkdir(exist_ok=True)
                    (snapshot / name).touch()
            download = mock.Mock(return_value=str(snapshot))
            hub = mock.Mock(snapshot_download=download)
            with (
                mock.patch.object(coreml, "COREML_DIR", fluid),
                mock.patch.dict(sys.modules, {"huggingface_hub": hub}),
                mock.patch.object(backends, "load_cache_first", lambda repo, fetch: fetch()),
            ):
                configured = coreml.model_folder(Path("/mine"))
                fetched = coreml.model_folder()
                for name in coreml.FILES:
                    (fluid / name).touch()
                fluid_folder = coreml.model_folder()

        self.assertEqual(configured, Path("/mine"))
        self.assertEqual(fetched, Path(directory) / "snapshot")
        self.assertEqual(fluid_folder, fluid)
        download.assert_called_once()
        repo, patterns = download.call_args.args[0], download.call_args.kwargs["allow_patterns"]
        self.assertEqual(repo, coreml.COREML_REPO)
        self.assertEqual(len(patterns), len(coreml.FILES))
        self.assertTrue(all(p.endswith("/*") for p in patterns if ".mlmodelc" in p))

    def test_coreml_model_folder_retries_online_after_a_partial_download(self):
        with tempfile.TemporaryDirectory() as directory:
            partial, whole = Path(directory) / "partial", Path(directory) / "whole"
            for folder in (partial, whole):
                for name in coreml.FILES:
                    if name.endswith(".mlmodelc"):
                        (folder / name).mkdir(parents=True)
                        # the partial download has every folder but one model's contents
                        if folder is whole or name != coreml.FILES[0]:
                            (folder / name / "coremldata.bin").touch()
                    else:
                        (folder / name).touch()
            hub = mock.Mock(snapshot_download=mock.Mock(side_effect=[str(partial), str(whole)]))

            def cache_first(repo, fetch):  # load_cache_first: offline, then online on OSError
                try:
                    return fetch()
                except OSError:
                    return fetch()

            with (
                mock.patch.object(coreml, "COREML_DIR", Path(directory) / "none"),
                mock.patch.dict(sys.modules, {"huggingface_hub": hub}),
                mock.patch.object(backends, "load_cache_first", cache_first),
            ):
                self.assertEqual(coreml.model_folder(), whole)

    def test_parakeet_coreml_reads_its_files_from_a_configured_folder(self):
        with mock.patch.object(coreml, "CoreMLParakeet") as load:
            backends.ParakeetCoreMLSTT("~/models/parakeet-coreml")

        load.assert_called_once_with(Path.home() / "models/parakeet-coreml", 0.0, short_windows=True)

    def test_parakeet_coreml_reads_bark_pro_from_its_compiled_copy_with_lead_silence(self):
        with (
            mock.patch.object(coreml, "CoreMLParakeet") as load,
            mock.patch.object(coreml, "model_folder", return_value=Path("/bark")) as folder,
        ):
            backends.ParakeetCoreMLSTT("ConwayResearch/Underdog-Bark-3.0-Pro")

        folder.assert_called_once_with(repo="ConwayResearch/Underdog-Bark-3.0-Pro")
        load.assert_called_once_with(Path("/bark"), 0.25, short_windows=True)

    def test_parakeet_coreml_reads_its_own_repo_name_as_the_default(self):
        with (
            mock.patch.object(coreml, "CoreMLParakeet") as load,
            mock.patch.object(coreml, "model_folder", return_value=Path("/fluid")) as folder,
        ):
            backends.ParakeetCoreMLSTT("FluidInference/parakeet-tdt-0.6b-v3-coreml")

        folder.assert_called_once_with(None)
        load.assert_called_once_with(Path("/fluid"), 0.0, short_windows=True)

    def test_coreml_lead_silence_goes_before_the_recording_once(self):
        sizes: list[int] = []
        firsts: list[float] = []
        model = self._coreml_with_window(
            lambda piece: sizes.append(piece.size) or firsts.append(float(piece[:4000].max())) or "w"
        )
        model.lead = 4000  # 0.25 s at 16 kHz

        text = model.decode(np.full(16000 * 20, 0.5, dtype=np.float32))

        # 20.25 s in two pieces, cut on the padded audio; only the first starts silent
        self.assertEqual(text, "w w")
        self.assertEqual(sum(sizes), 16000 * 20 + 4000)
        self.assertEqual(firsts, [0.0, 0.5])

    def test_coreml_held_pieces_cut_where_the_whole_file_decode_cuts(self):
        audio = self._speech_with_pauses(40, (10.0, 21.0, 31.5))
        whole: list[int] = []
        held: list[int] = []
        model = self._coreml_with_window(lambda piece: whole.append(piece.size) or "w")
        model.lead = 4000
        model.decode(audio)
        model.window = lambda piece: held.append(piece.size) or "w"

        pieces = model.pieces()
        for second in range(40):  # arriving a second at a time, as while the key is held
            pieces.add(audio[second * 16000 : (second + 1) * 16000])
            pieces.step()
        pieces.finish()

        self.assertEqual(held, whole)
        self.assertEqual(sum(held), audio.size + 4000)

    def _bark_pro_hub(self, compiled: list[tuple[str, str]], fail_on: str = ""):
        """Stand-ins for huggingface_hub (snapshot_download fills its local_dir with
        Bark Pro's packages and vocab), coreml_windows.quantize_multifunction_int8, and
        coremltools (compile_model makes a compiled folder, or raises for `fail_on`)."""
        from v2t import coreml_windows

        def snapshot_download(repo, revision, allow_patterns, local_dir):
            folder = Path(local_dir)
            for package in coreml.BARK_PRO_PACKAGES.values():
                (folder / package).mkdir(parents=True, exist_ok=True)
            (folder / coreml.BARK_PRO_VOCAB).write_text('{"0": "x"}')
            return str(folder)

        def quantize_int8(src_pkg, dst_pkg, *, work_dir=None, **kwargs):
            if fail_on == "quantize":
                raise RuntimeError("quantize failed")
            if work_dir is not None:
                Path(work_dir).mkdir(parents=True, exist_ok=True)
            Path(dst_pkg).mkdir(parents=True, exist_ok=True)
            return Path(dst_pkg)

        def compile_model(source, destination):
            if fail_on and source.endswith(fail_on):
                raise RuntimeError("compile failed")
            compiled.append((Path(source).name, Path(destination).name))
            (Path(destination) / "coremldata.bin").parent.mkdir(parents=True)
            (Path(destination) / "coremldata.bin").touch()
            return destination

        download = mock.Mock(side_effect=snapshot_download)
        quantize = mock.Mock(side_effect=quantize_int8)
        ct = mock.Mock()
        ct.utils.compile_model = compile_model
        return download, ct, quantize, coreml_windows

    def test_bark_pro_downloads_its_packages_and_compiles_them_once(self):
        compiled: list[tuple[str, str]] = []
        download, ct, quantize, coreml_windows = self._bark_pro_hub(compiled)
        home = Path(self.tempdir.name)

        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=download)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
        ):
            first = coreml.model_folder(repo=coreml.BARK_PRO_REPO)
            second = coreml.model_folder(repo=coreml.BARK_PRO_REPO)

        self.assertEqual(first, home / "models/underdog-bark-3.0-pro-coreml")
        self.assertEqual(second, first)
        download.assert_called_once_with(
            "ConwayResearch/Underdog-Bark-3.0-Pro",
            revision="4b5c51e04aa8d16dda9ecdff71bc29f7360149e4",
            allow_patterns=[
                "coreml/Preprocessor.mlpackage/*",
                "coreml/Encoder.mlpackage/*",
                "coreml/Decoder.mlpackage/*",
                "coreml/JointDecisionv3.mlpackage/*",
                "coreml/parakeet_v3_vocab.json",
            ],
            local_dir=home / "models/underdog-bark-3.0-pro-coreml-download",
        )
        quantize.assert_called_once()
        self.assertEqual(
            quantize.call_args.args[0],
            home / "models/underdog-bark-3.0-pro-coreml-download/coreml/Encoder.mlpackage",
        )
        int8_pkg_name = quantize.call_args.args[1].name
        self.assertTrue(int8_pkg_name.endswith("-encoder-int8.mlpackage"))
        self.assertEqual(
            compiled,
            [
                ("Preprocessor.mlpackage", "Preprocessor.mlmodelc"),
                (int8_pkg_name, "Encoder_v2.mlmodelc"),
                ("Decoder.mlpackage", "Decoder.mlmodelc"),
                ("JointDecisionv3.mlpackage", "JointDecisionv3.mlmodelc"),
            ],
        )
        # the compiled copy and its lock file are left: no download, no partial folder, no int8 staging
        self.assertEqual(
            sorted(p.name for p in (home / "models").iterdir()),
            ["underdog-bark-3.0-pro-coreml", "underdog-bark-3.0-pro-coreml.lock"],
        )
        self.assertEqual(
            sorted(p.name for p in first.iterdir()),
            [
                "Decoder.mlmodelc",
                "Encoder_v2.mlmodelc",
                "JointDecisionv3.mlmodelc",
                "Preprocessor.mlmodelc",
                "encoder_format",
                "parakeet_v3_vocab.json",
                "revision",
            ],
        )
        self.assertEqual((first / "encoder_format").read_text(), coreml.BARK_PRO_ENCODER_FORMAT + "\n")
        self.assertTrue(coreml.bark_pro_ready())

    def test_bark_pro_compiled_from_another_revision_is_compiled_again(self):
        compiled: list[tuple[str, str]] = []
        download, ct, quantize, coreml_windows = self._bark_pro_hub(compiled)
        old = coreml.bark_pro_folder()
        old.mkdir(parents=True)
        for name in coreml.FILES:
            (old / name).mkdir()
        (old / "encoder_format").write_text(coreml.BARK_PRO_ENCODER_FORMAT + "\n")
        (old / "revision").write_text("an older revision\n")
        self.assertFalse(coreml.bark_pro_ready())

        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=download)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
        ):
            folder = coreml.model_folder(repo=coreml.BARK_PRO_REPO)

        self.assertEqual(len(compiled), 4)
        self.assertEqual((folder / "revision").read_text(), coreml.BARK_PRO_REVISION + "\n")
        self.assertEqual((folder / "encoder_format").read_text(), coreml.BARK_PRO_ENCODER_FORMAT + "\n")
        self.assertTrue((folder / "Encoder_v2.mlmodelc/coremldata.bin").exists())

    def test_bark_pro_legacy_fp16_folder_upgrades_online_and_falls_back_offline(self):
        compiled: list[tuple[str, str]] = []
        download, ct, quantize, coreml_windows = self._bark_pro_hub(compiled)
        legacy = coreml.bark_pro_folder()
        legacy.mkdir(parents=True)
        for name in coreml.FILES:
            (legacy / name).mkdir()
        (legacy / "revision").write_text(coreml.BARK_PRO_REVISION + "\n")
        # Stale scratch left by a killed startup helper must also be cleaned under the lock.
        stale_partial = legacy.with_name(f"{legacy.name}-partial-999999")
        stale_partial.mkdir()
        stale_old = legacy.with_name(f"{legacy.name}-old-999999")
        stale_old.mkdir()
        self.assertFalse(coreml.bark_pro_ready())

        offline = mock.Mock(side_effect=OSError("offline"))
        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=offline)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
        ):
            fallback = coreml.model_folder(repo=coreml.BARK_PRO_REPO)
        self.assertEqual(fallback, legacy)
        self.assertEqual(compiled, [])
        self.assertFalse(stale_partial.exists())
        self.assertFalse(stale_old.exists())

        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=download)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(
                coreml_windows, "quantize_multifunction_int8", side_effect=RuntimeError("boom")
            ),
            self.assertRaises(RuntimeError),
        ):
            coreml.model_folder(repo=coreml.BARK_PRO_REPO)
        # Failed upgrade leaves the existing fp16 copy intact and removes partial scratch.
        self.assertTrue(coreml._bark_pro_has_revision(legacy))
        self.assertEqual(
            sorted(p.name for p in legacy.parent.iterdir()),
            [
                "underdog-bark-3.0-pro-coreml",
                "underdog-bark-3.0-pro-coreml-download",
                "underdog-bark-3.0-pro-coreml.lock",
            ],
        )

        compiled.clear()
        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=download)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
        ):
            upgraded = coreml.model_folder(repo=coreml.BARK_PRO_REPO)
        self.assertEqual(upgraded, legacy)
        self.assertEqual(len(compiled), 4)
        self.assertTrue(coreml.bark_pro_ready())
        self.assertEqual((upgraded / "encoder_format").read_text(), coreml.BARK_PRO_ENCODER_FORMAT + "\n")

    def test_bark_pro_recovers_completed_partial_or_backup_after_interrupted_swap(self):
        import shutil

        home = Path(self.tempdir.name)
        target = coreml.bark_pro_folder()

        # Case 1: killed between target.rename(backup) and partial.rename(target) with a
        # completed int8 partial -> promotes partial without re-downloading or recompiling.
        partial = target.with_name(f"{target.name}-partial-111")
        backup = target.with_name(f"{target.name}-old-111")
        for folder in (partial, backup):
            for name in coreml.FILES:
                (folder / name).mkdir(parents=True)
            (folder / "revision").write_text(coreml.BARK_PRO_REVISION + "\n")
        (partial / "encoder_format").write_text(coreml.BARK_PRO_ENCODER_FORMAT + "\n")
        (partial / "marker").write_text("from-partial")

        compiled: list[tuple[str, str]] = []
        download, ct, quantize, coreml_windows = self._bark_pro_hub(compiled)
        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=download)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
        ):
            recovered = coreml.model_folder(repo=coreml.BARK_PRO_REPO)
        self.assertEqual(recovered, target)
        self.assertEqual((target / "marker").read_text(), "from-partial")
        self.assertTrue(coreml.bark_pro_ready())
        download.assert_not_called()
        quantize.assert_not_called()
        self.assertEqual(
            sorted(p.name for p in (home / "models").iterdir()),
            ["underdog-bark-3.0-pro-coreml", "underdog-bark-3.0-pro-coreml.lock"],
        )

        # Case 2: target absent, partial incomplete, valid legacy backup present, offline ->
        # restores backup and returns it cleanly.
        shutil.rmtree(target)
        bad_partial = target.with_name(f"{target.name}-partial-222")
        bad_partial.mkdir(parents=True)
        old_backup = target.with_name(f"{target.name}-old-222")
        for name in coreml.FILES:
            (old_backup / name).mkdir(parents=True)
        (old_backup / "revision").write_text(coreml.BARK_PRO_REVISION + "\n")
        (old_backup / "marker").write_text("from-backup")

        offline = mock.Mock(side_effect=OSError("offline"))
        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=offline)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
        ):
            restored = coreml.model_folder(repo=coreml.BARK_PRO_REPO)
        self.assertEqual(restored, target)
        self.assertEqual((target / "marker").read_text(), "from-backup")
        self.assertFalse(bad_partial.exists())
        self.assertFalse(old_backup.exists())

        # Case 3: killed after partial.rename(target) while target is already ready,
        # leaving a backup and download folder behind -> acquires lock and cleans both.
        (target / "encoder_format").write_text(coreml.BARK_PRO_ENCODER_FORMAT + "\n")
        leftover_old = target.with_name(f"{target.name}-old-333")
        leftover_old.mkdir()
        leftover_dl = target.with_name(f"{target.name}-download")
        leftover_dl.mkdir()
        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=download)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
        ):
            cleaned = coreml.model_folder(repo=coreml.BARK_PRO_REPO)
        self.assertEqual(cleaned, target)
        self.assertFalse(leftover_old.exists())
        self.assertFalse(leftover_dl.exists())
        download.assert_not_called()
        quantize.assert_not_called()

    def test_bark_pro_compile_failure_leaves_no_compiled_copy_and_keeps_the_download(self):
        import shutil

        for fail_on in ("Decoder.mlpackage", "quantize"):
            with self.subTest(fail_on=fail_on):
                home = Path(self.tempdir.name)
                shutil.rmtree(home / "models", ignore_errors=True)
                compiled: list[tuple[str, str]] = []
                download, ct, quantize, coreml_windows = self._bark_pro_hub(compiled, fail_on=fail_on)

                with (
                    mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=download)}),
                    mock.patch.object(coreml, "_import_coremltools", return_value=ct),
                    mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
                    self.assertRaises(RuntimeError),
                ):
                    coreml.model_folder(repo=coreml.BARK_PRO_REPO)

                # the download stays for the next try (Hugging Face resumes it); nothing half-compiled
                self.assertEqual(
                    sorted(p.name for p in (home / "models").iterdir()),
                    ["underdog-bark-3.0-pro-coreml-download", "underdog-bark-3.0-pro-coreml.lock"],
                )
                self.assertFalse(coreml.bark_pro_ready())

    def test_bark_pro_compiled_by_another_process_while_waiting_is_not_compiled_again(self):
        compiled: list[tuple[str, str]] = []
        download, ct, quantize, coreml_windows = self._bark_pro_hub(compiled)
        locks: list[int] = []

        def other_process_finishes(handle, operation):  # the lock is granted once it is done
            locks.append(operation)
            folder = coreml.bark_pro_folder()
            for name in coreml.FILES:
                (folder / name).mkdir(parents=True)
            (folder / "encoder_format").write_text(coreml.BARK_PRO_ENCODER_FORMAT + "\n")
            (folder / "revision").write_text(coreml.BARK_PRO_REVISION + "\n")

        with (
            mock.patch.dict(sys.modules, {"huggingface_hub": mock.Mock(snapshot_download=download)}),
            mock.patch.object(coreml, "_import_coremltools", return_value=ct),
            mock.patch.object(coreml_windows, "quantize_multifunction_int8", quantize),
            mock.patch("fcntl.flock", side_effect=other_process_finishes),
        ):
            folder = coreml.model_folder(repo=coreml.BARK_PRO_REPO)

        self.assertEqual(folder, coreml.bark_pro_folder())
        self.assertEqual(locks, [fcntl.LOCK_EX])
        download.assert_not_called()
        quantize.assert_not_called()
        self.assertEqual(compiled, [])

    def test_config_accepts_the_parakeet_coreml_backend(self):
        config._validate(config.Config(backend="parakeet-coreml"))  # no SystemExit

    @staticmethod
    def _mlx_audio(model) -> tuple[mock.Mock, dict]:
        """Stand-ins for mlx_audio.stt (whose load returns `model`) and mlx.core."""
        stt_module = mock.Mock(load=mock.Mock(return_value=model))
        mx = mock.Mock()
        mlx = mock.Mock(core=mx)
        return stt_module, {
            "mlx_audio": mock.Mock(stt=stt_module),
            "mlx_audio.stt": stt_module,
            "mlx": mlx,
            "mlx.core": mx,
        }

    def test_qwen3_asr_loads_cache_first_and_decodes_float32_audio_in_30_s_pieces(self):
        heard: list[np.ndarray] = []
        model = mock.Mock(sample_rate=16000)
        model.generate.side_effect = lambda pcm: heard.append(pcm) or mock.Mock(text=" qwen words ")
        stt_module, modules = self._mlx_audio(model)

        with (
            mock.patch.dict(sys.modules, modules),
            mock.patch.object(backends, "load_cache_first", side_effect=lambda repo, loader: loader()) as cache_first,
        ):
            stt = backends.make_stt("qwen3-asr")
            text = stt.decode(np.ones((16000, 1), dtype=np.float64))
            pieces = stt.pieces()
            pieces.add(np.ones(16000 * 34, dtype=np.float32))
            early = pieces.step()
            pieces.add(np.ones(16000, dtype=np.float32))
            on_time = pieces.step()

        self.assertEqual(cache_first.call_args.args[0], "mlx-community/Qwen3-ASR-1.7B-8bit")
        stt_module.load.assert_called_once_with("mlx-community/Qwen3-ASR-1.7B-8bit")
        self.assertEqual(text, "qwen words")
        self.assertEqual((heard[0].shape, heard[0].dtype), ((16000,), np.float32))
        # a piece is cut once PIECE_S + PIECE_SEARCH_S are in, within 5 s of the 30 s mark
        self.assertEqual((early, on_time), (False, True))
        self.assertTrue(16000 * 25 <= heard[1].size <= 16000 * 35, heard[1].size)
        self.assertEqual((stt.streaming, stt.sample_rate), (True, 16000))
        self.assertFalse(hasattr(stt, "stream"))
        self.assertEqual(modules["mlx.core"].clear_cache.call_count, 2, "MLX cache handed back per decode")

    def test_qwen3_asr_decodes_nothing_for_empty_audio_and_reads_files_at_its_rate(self):
        model = mock.Mock(sample_rate=16000)
        model.generate.return_value = mock.Mock(text="from a file")
        _stt_module, modules = self._mlx_audio(model)

        with (
            mock.patch.dict(sys.modules, modules),
            mock.patch.object(backends, "cached_locally", return_value=False),
            mock.patch.object(backends, "read_audio", return_value=np.ones(8000, dtype=np.float32)) as read,
        ):
            stt = backends.QwenASRSTT("mlx-community/Qwen3-ASR-1.7B-bf16")
            empty = stt.decode(np.zeros((0, 1), dtype=np.float32))
            text = stt.transcribe("clip.m4a")

        self.assertEqual(empty, "")
        self.assertEqual(text, "from a file")
        read.assert_called_once_with("clip.m4a", 16000)
        model.generate.assert_called_once()
        self.assertEqual(backends.short_model("mlx-community/Qwen3-ASR-1.7B-8bit"), "qwen3-asr")

    def test_qwen3_asr_decodes_a_long_file_whole_in_pieces_each_with_its_own_budget(self):
        heard: list[int] = []
        model = mock.Mock(sample_rate=16000)
        model.generate.side_effect = lambda pcm: heard.append(pcm.size) or mock.Mock(text=f"part{len(heard)}")
        _stt_module, modules = self._mlx_audio(model)

        with (
            mock.patch.dict(sys.modules, modules),
            mock.patch.object(backends, "cached_locally", return_value=False),
        ):
            stt = backends.QwenASRSTT()
            text = stt.decode(np.ones(16000 * 100, dtype=np.float32))

        # mlx-audio would take 100 s as one chunk with one shared token budget
        self.assertEqual(sum(heard), 16000 * 100, "every sample decoded once")
        self.assertTrue(all(size <= 16000 * 35 for size in heard), heard)
        self.assertEqual(text, " ".join(f"part{n}" for n in range(1, len(heard) + 1)))
        self.assertGreaterEqual(len(heard), 3)

    def test_qwen3_asr_without_mlx_audio_names_the_extra_to_install(self):
        with (
            mock.patch.dict(sys.modules, {"mlx_audio": None, "mlx_audio.stt": None}),
            self.assertRaises(SystemExit) as caught,
        ):
            backends.make_stt("qwen3-asr")

        self.assertIn("uv tool install --python 3.13 --compile-bytecode 'voice2text[qwen]'", str(caught.exception))

    def test_config_accepts_the_qwen3_asr_backend_and_its_template_names_it(self):
        config._validate(config.Config(backend="qwen3-asr"))  # no SystemExit
        self.assertIn("qwen3-asr", config.DEFAULT_TOML)
        self.assertIn("voice2text[qwen]", config.DEFAULT_TOML)

    def _held_stt(self, decode=None):
        """An STT shaped like Parakeet on MLX: pieces() whole-file under
        WHOLE_FILE_S, cut from there up, through decode(audio); decode answers
        'heard <samples>' unless `decode` is given, and the sizes it was given are
        on `stt.decoded`."""
        stt = mock.Mock(
            spec=["streaming", "sample_rate", "pieces", "decode", "transcribe"],
            streaming=True, sample_rate=16000,
        )
        stt.decoded = []

        def run(audio):
            stt.decoded.append(audio.size)
            return decode(audio) if decode else f"heard {audio.size}"

        stt.decode.side_effect = run
        stt.pieces.side_effect = lambda: backends.PieceDecoder(
            stt.decode, 16000, whole_s=backends.WHOLE_FILE_S
        )
        return stt

    def test_a_held_recording_is_previewed_and_decoded_whole_on_release(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()
        step = int(16000 * backends.PARTIAL_STEP_S)

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
        self.assertTrue(voice.can_stream())
        self.assertIsNotNone(voice.live)
        worker = app.threading.Thread(target=voice.process_next)
        worker.start()
        self.addCleanup(worker.join)
        try:
            voice.audio_callback(
                np.full((step, 1), 0.5, dtype=np.float32), step, None, None
            )
            for _ in range(50):
                partial_status = config.read_status() or {}
                if "words" in partial_status:  # written after the first preview
                    break
                app.time.sleep(0.05)
            voice.audio_callback(
                np.full((8000, 1), 0.5, dtype=np.float32), 8000, None, None
            )
            with mock.patch.object(voice, "paste_to_cursor") as paste:
                voice.stop_recording()
                worker.join(timeout=5)
        finally:
            voice.live = None

        self.assertFalse(worker.is_alive(), "processing thread finished after release")
        self.assertEqual(
            voice.stt.decoded, [step, step + 8000], "one preview, then one decode of it all"
        )
        self.assertEqual(
            {k: partial_status[k] for k in ("state", "words", "partial")},
            {"state": "recording", "words": 2, "partial": f"heard {step}"},
        )
        paste.assert_called_once_with(f"heard {step + 8000}")
        self.assertFalse(voice.processing)
        self.assertEqual(config.read_status()["state"], "idle")
        record = config.read_history()[-1]
        self.assertEqual((record["raw"], record["streamed"]), (f"heard {step + 8000}", False))
        self.assertLess(record["stt_s"], 1.0)
        self.assertEqual(
            wavfile.read(config.last_audio_path())[1].shape, (step + 8000,)
        )  # the held recording's audio is kept too

    def _hold_and_feed(self, voice, seconds_after_chunk: list[float]):
        """Start a held recording on a worker thread, feed PARTIAL_STEP_S of audio,
        then each extra stretch, waiting for the worker to drain each."""
        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
        worker = app.threading.Thread(target=voice.process_next)
        worker.start()
        self.addCleanup(worker.join)
        chunk = int(16000 * backends.PARTIAL_STEP_S)
        statuses = []
        for samples in [chunk] + [int(16000 * s) for s in seconds_after_chunk]:
            voice.audio_callback(
                np.full((samples, 1), 0.5, dtype=np.float32), samples, None, None
            )
            for _ in range(50):
                if voice.live.fed == len(voice.live.frames):
                    break
                app.time.sleep(0.02)
            app.time.sleep(0.25)  # one more pass of the worker's 0.1 s loop
            statuses.append(config.read_status().get("partial"))
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.stop_recording()
            worker.join(timeout=5)
        voice.live = None
        self.assertFalse(worker.is_alive())
        return statuses, paste

    def test_with_the_live_transcript_on_a_preview_runs_every_second(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, live_transcript=True))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()

        statuses, paste = self._hold_and_feed(voice, [1.0, 0.5, 0.5])

        self.assertEqual(
            voice.stt.decoded,
            [80000, 96000, 112000, 112000],
            "a preview after each second of new audio, never sooner; then the decode",
        )
        self.assertEqual(
            statuses, ["heard 80000", "heard 96000", "heard 96000", "heard 112000"]
        )
        paste.assert_called_once_with("heard 112000")

    def test_with_the_live_transcript_off_the_partial_is_refreshed_every_five_seconds(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()

        statuses, paste = self._hold_and_feed(voice, [1.0, 1.0])

        self.assertEqual(voice.stt.decoded, [80000, 112000])
        self.assertEqual(statuses, ["heard 80000"] * 3)
        paste.assert_called_once_with("heard 112000")

    def test_before_the_first_cut_a_preview_decodes_all_the_audio_so_far(self):
        # MLX under WHOLE_FILE_S: no cut yet, so the menu's word count must see it all
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()

        statuses, paste = self._hold_and_feed(voice, [20.0, 20.0])

        self.assertEqual(voice.stt.decoded, [80000, 400000, 720000, 720000])
        self.assertEqual(statuses, ["heard 80000", "heard 400000", "heard 720000"])
        paste.assert_called_once_with("heard 720000")

    def _fake_preview(self, texts: list[str], fail: bool = False):
        """A NemotronStream stand-in: each step() that finds a new 0.56 s chunk added
        takes the next of `texts` (or raises with `fail`)."""
        stream = types.SimpleNamespace(
            text="", added=0, step_s=[], retries=0, started=0,
            windower=types.SimpleNamespace(consumed=0),
        )
        chunk = nemotron.CHUNK * nemotron.FRAME
        answers = iter(texts)

        def add(audio):
            stream.added += np.asarray(audio).size

        def step(stop=None):
            if stream.added - stream.windower.consumed < chunk:
                return False
            if fail:
                raise RuntimeError("ANE op async execution has timed out")
            stream.windower.consumed = stream.added
            stream.step_s.append(0.04)
            stream.text = next(answers, stream.text)
            return True

        def start():
            stream.started += 1
            stream.added = stream.windower.consumed = 0
            stream.text, stream.step_s = "", []

        stream.add, stream.step, stream.start = add, step, start
        return stream

    def test_the_nemotron_preview_replaces_the_backend_previews_but_not_the_text(self):
        voice = app.VoiceToText(
            config.Config(cleanup_enabled=False, live_transcript=True, preview="nemotron")
        )
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()
        voice.preview = self._fake_preview(["one", "one two", "one two three", "one two three four"])
        lines: list[str] = []
        sink = app.logger.add(lambda m: lines.append(str(m)), format="{message}")
        self.addCleanup(app.logger.remove, sink)

        statuses, paste = self._hold_and_feed(voice, [1.0, 1.0, 1.0])

        self.assertEqual(voice.preview.started, 1)
        self.assertEqual(voice.stt.decoded, [128000], "no backend preview: only the final decode")
        self.assertEqual(statuses, ["one", "one two", "one two three", "one two three four"])
        paste.assert_called_once_with("heard 128000")
        self.assertIn("Nemotron preview: 4 steps, median 40 ms, max 40 ms\n", lines)

    def test_with_the_live_transcript_off_nemotron_feeds_the_menu_bar_every_five_seconds(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, preview="nemotron"))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()
        voice.preview = self._fake_preview(["one", "one two", "one two three"])
        lines: list[str] = []
        sink = app.logger.add(lambda m: lines.append(str(m)), format="{message}")
        self.addCleanup(app.logger.remove, sink)

        statuses, _paste = self._hold_and_feed(voice, [1.0, 4.0])

        self.assertEqual(statuses, ["one", "one", "one two three"])
        self.assertEqual(
            [line.strip() for line in lines if line.startswith("Heard so far")],
            ["Heard so far: 1 words in 5s", "Heard so far: 3 words in 10s"],
        )

    def test_a_failing_nemotron_step_turns_the_preview_off_but_not_the_recording(self):
        voice = app.VoiceToText(
            config.Config(cleanup_enabled=False, live_transcript=True, preview="nemotron")
        )
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()
        voice.preview = self._fake_preview([], fail=True)
        lines: list[str] = []
        sink = app.logger.add(lambda m: lines.append(str(m)), format="{message}")
        self.addCleanup(app.logger.remove, sink)

        statuses, paste = self._hold_and_feed(voice, [1.0])

        self.assertIn(
            "Live preview off for this recording: ANE op async execution has timed out\n", lines
        )
        self.assertEqual(statuses, [None, None])
        self.assertEqual(voice.stt.decoded, [96000], "the backend previews stay off too")
        paste.assert_called_once_with("heard 96000")

    def test_a_nemotron_preview_that_cannot_load_leaves_the_backend_previews(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, preview="nemotron"))
        lines: list[str] = []
        sink = app.logger.add(lambda m: lines.append(str(m)), format="{message}")
        self.addCleanup(app.logger.remove, sink)

        with mock.patch.object(
            nemotron, "NemotronStream", side_effect=FileNotFoundError("no model files")
        ):
            self.assertIsNone(voice._load_preview())

        self.assertIn("Nemotron preview off, the backend previews instead: no model files\n", lines)

    def test_preview_and_its_language_are_read_from_config_and_validated(self):
        self.assertEqual((config.Config().preview, config.Config().preview_language), ("backend", "auto"))
        config.write_config('[transcription]\npreview = "nemotron"\npreview_language = "es"\n')
        self.assertEqual((config.load().preview, config.load().preview_language), ("nemotron", "es"))
        for bad in ('preview = "parakeet"', 'preview_language = "xx"'):
            config.write_config(f"[transcription]\n{bad}\n")
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                config.load()

    def test_nemotron_windows_wait_for_chunk_and_right_then_a_chunk_each(self):
        w = nemotron.Windower()
        chunk, right, window = 7 * 1280, 7 * 1280, 84 * 1280

        self.assertIsNone(w.next(chunk + right - 1))
        first = w.next(chunk + right)
        self.assertEqual(first, (0, chunk + right, 7))
        self.assertEqual(w.frames(14, 0, 7), range(0, 7), "the right context waits")
        self.assertIsNone(w.next(chunk + right + chunk - 1))
        self.assertEqual(w.next(2 * chunk + right), (0, 2 * chunk + right, 7))
        self.assertEqual(w.frames(21, 0, 7), range(7, 14))
        # far into a recording the window slides, frame-aligned, and the frames follow it
        w.consumed, w.decoded = 20 * chunk + right, 140
        start, end, hold = w.next(21 * chunk + right)
        self.assertEqual((end - start, start % 1280, hold), (window, 0, 7))
        self.assertEqual(w.frames(84, start, 7), range(140 - start // 1280, 77))
        # release mid-chunk: one last window to the end, nothing held back, then none
        self.assertEqual(w.next(21 * chunk + right + 100, final=True)[2], 0)
        self.assertIsNone(w.next(10**9, final=True))

    def test_nemotron_release_on_a_chunk_boundary_still_flushes_the_right_context(self):
        w = nemotron.Windower()
        self.assertIsNotNone(w.next(14 * 1280))
        self.assertEqual(w.next(14 * 1280, final=True), (0, 14 * 1280, 0))

    def test_nemotron_rnnt_carries_the_last_token_and_the_state_before_it(self):
        calls = []

        def predict(token, state):
            calls.append((token, state))
            return f"out{token}", state + 1

        script = {(0, "out-1"): 5, (0, "out5"): 4095, (1, "out5"): 6, (1, "out6"): 4095}
        tokens, last, state = nemotron.rnnt_greedy(
            range(2), lambda t, out: script[(t, out)], predict, token=-1, state=0
        )

        self.assertEqual((tokens, last, state), ([5, 6], 6, 2))
        self.assertEqual(calls, [(-1, 0), (5, 1), (6, 2)], "each token fed once, on the state after the last")

    def test_a_timed_out_nemotron_encoder_is_loaded_again_and_retried_once(self):
        stream = object.__new__(nemotron.NemotronStream)  # no model files
        stream.prompt, stream.retries = np.array([0], np.int32), 0
        calls = []

        def predict(model, inputs):
            calls.append(model)
            if model == "timed out":
                raise RuntimeError("ANE op async execution has timed out")
            return {"encoder": model}

        stream._predict, stream.enc = predict, "timed out"
        stream._load_encoder = lambda: "fresh"

        out = stream._encode(np.zeros(1), np.zeros(1))

        self.assertEqual((out, calls, stream.retries, stream.enc), ({"encoder": "fresh"}, ["timed out", "fresh"], 1, "fresh"))
        stream._load_encoder = lambda: "timed out"
        stream.enc = "timed out"
        with self.assertRaises(RuntimeError):  # twice in a row: the app turns the preview off
            stream._encode(np.zeros(1), np.zeros(1))

    def test_nemotron_loads_the_int8_encoder_on_cpu_and_ne_and_decoder_joint_on_cpu(self):
        loaded: list[tuple[str, str]] = []

        class _FakeCompiled:
            def __init__(self, path, compute_units=None):
                loaded.append((Path(path).name, compute_units))

        fake_ct = types.SimpleNamespace(
            ComputeUnit=types.SimpleNamespace(ALL="ALL", CPU_AND_NE="CPU_AND_NE", CPU_ONLY="CPU_ONLY"),
            models=types.SimpleNamespace(CompiledMLModel=_FakeCompiled),
        )
        with tempfile.TemporaryDirectory() as td:
            folder = Path(td)
            for name in nemotron.FILES:
                p = folder / name
                if name.endswith(".mlmodelc"):
                    p.mkdir()
                else:
                    p.write_text("{}")
            with mock.patch("v2t.coreml._import_coreml_runtime", return_value=(fake_ct, False)):
                stream = nemotron.NemotronStream(folder=folder, language="auto")
                stream._load_encoder()

        self.assertEqual(nemotron.ENCODER, "nemotron_unified_encoder_streaming_70_7_7_int8.mlmodelc")
        self.assertEqual(
            loaded,
            [
                ("nemotron_unified_encoder_streaming_70_7_7_int8.mlmodelc", "CPU_AND_NE"),
                ("nemotron_unified_decoder.mlmodelc", "CPU_ONLY"),
                ("nemotron_unified_joint_decision_single_step.mlmodelc", "CPU_ONLY"),
                ("nemotron_unified_encoder_streaming_70_7_7_int8.mlmodelc", "CPU_AND_NE"),
            ],
        )

    def test_a_nemotron_step_stops_running_windows_once_the_recording_ends(self):
        stream = object.__new__(nemotron.NemotronStream)  # no model files
        stream.windower, stream._samples = nemotron.Windower(), 60 * 16000  # a backlog
        stream.tokens, stream.step_s = [], []
        windows = []
        stream._window = lambda *plan: windows.append(plan)
        stream._trim = lambda: None

        stream.step(stop=lambda: len(windows) >= 2)

        self.assertEqual(len(windows), 2, "released mid-backlog: no more preview windows")
        stream.step()
        self.assertGreater(len(windows), 100, "without a stop it drains the backlog")

    def test_nemotron_log_mel_matches_the_encoder_contract(self):
        rng = np.random.default_rng(0)
        window = np.zeros(84 * 1280, np.float32)
        window[:16000] = rng.standard_normal(16000).astype(np.float32) * 0.1

        mel, length = nemotron.log_mel(window, 16000)

        self.assertEqual((mel.shape, mel.dtype, length.tolist()), ((1, 128, 673), np.float32, [100]))
        self.assertTrue(np.allclose(mel[0, :, :100].mean(axis=1), 0, atol=1e-4), "per-feature normalised")
        self.assertFalse(mel[0, :, 100:].any(), "frames past the audio are zero")
        self.assertEqual(nemotron.detokenize([2, 4], {2: "\u2581s", 4: "er"}), " ser")

    def test_live_transcript_is_read_from_config_and_validated(self):
        self.assertFalse(config.Config().live_transcript)
        config.write_config("[transcription]\nlive_transcript = true\n")
        self.assertTrue(config.load().live_transcript)
        config.write_config('[transcription]\nlive_transcript = "yes"\n')
        with self.assertRaises(SystemExit):
            config.load()

    def test_a_failing_preview_stops_previews_but_not_the_recording(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, live_transcript=True))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        answers = iter([RuntimeError("metal out of memory"), "final words"])

        def decode(audio):
            answer = next(answers)
            if isinstance(answer, Exception):
                raise answer
            return answer

        voice.stt = self._held_stt(decode)

        lines: list[str] = []
        sink = app.logger.add(lambda m: lines.append(str(m)), format="{message}")
        self.addCleanup(app.logger.remove, sink)

        statuses, paste = self._hold_and_feed(voice, [1.0, 1.0])

        self.assertEqual(len(voice.stt.decoded), 2, "one preview, off for the rest; the decode")
        self.assertIn(
            "Live preview off for this recording: metal out of memory\n", lines
        )
        self.assertEqual(statuses, [None, None, None])
        paste.assert_called_once_with("final words")

    # 70 s with pauses at 27 s and 58 s: pieces end at 27.05 s and 58.05 s
    _PIECE_SIZES = (432800, 496000, 1120000 - 928800)

    def _hold_long(self, voice, expect: list, *, settle: bool = False):
        """Hold a 70 s recording, fed as 0-5 s, 5-60 s and 60-70 s; after each slice
        wait for the worker to drain it and, where `expect` names a partial string or
        predicate `(partial, lines) -> bool`, for that evidence. With `settle`, also
        wait for one full extra pass of the worker loop after the evidence lands so
        tests asserting no follow-up preview ran observe that pass. Returns the
        partial seen after each slice, the paste mock and the log lines."""
        lines: list[str] = []
        sink = app.logger.add(lambda m: lines.append(str(m)), format="{message}")
        self.addCleanup(app.logger.remove, sink)
        audio = self._speech_with_pauses(70, (27.0, 58.0))
        ticks = [0]
        check_input = voice._check_input

        def count_tick():
            check_input()
            ticks[0] += 1

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
        with mock.patch.object(voice, "_check_input", side_effect=count_tick):
            worker = app.threading.Thread(target=voice.process_next)
            worker.start()
            self.addCleanup(worker.join)
            statuses = []
            for (lo, hi), wanted in zip(((0, 5), (5, 60), (60, 70)), expect):
                frame = audio[lo * 16000 : hi * 16000].reshape(-1, 1)
                voice.audio_callback(frame, len(frame), None, None)
                for _ in range(250):
                    partial = config.read_status().get("partial")
                    drained = voice.live.fed == len(voice.live.frames)
                    ready = (
                        wanted is None
                        or (wanted(partial, lines) if callable(wanted) else partial == wanted)
                    )
                    if drained and ready:
                        break
                    app.time.sleep(0.02)
                if settle:
                    target = ticks[0] + 2
                    for _ in range(250):
                        if ticks[0] >= target:
                            break
                        app.time.sleep(0.02)
                statuses.append(config.read_status().get("partial"))
            with mock.patch.object(voice, "paste_to_cursor") as paste:
                voice.stop_recording()  # a moment of wall clock: the audio decides
                worker.join(timeout=5)
        voice.live = None
        self.assertFalse(worker.is_alive())
        return statuses, paste, lines

    def test_a_whole_file_backend_cuts_pieces_once_the_recording_reaches_the_mark(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()
        order: list = []
        self._pieces_or_tail(voice, lambda audio: "tail", pieces=order)

        statuses, paste, lines = self._hold_long(
            voice,
            [None, "piece tail", lambda _p, ls: any(line.startswith("Heard so far") and "70s" in line for line in ls)],
        )

        self.assertEqual(order, list(self._PIECE_SIZES), "each piece once, the first at 60 s")
        self.assertEqual(statuses[1], "piece tail", "the first piece plus a preview of the rest")
        self.assertTrue(
            any(line.startswith("Heard so far") and "70s" in line for line in lines),
            "with the live transcript off, a preview of the tail is logged as heard",
        )
        self.assertTrue(
            any("after release, 3 pieces, 2 decoded while recording)" in line for line in lines)
        )
        paste.assert_called_once_with("piece piece piece")
        record = config.read_history()[-1]
        self.assertEqual((record["raw"], record["streamed"]), ("piece piece piece", True))

    def _pieces_only_stt(self, voice, decoded: list, previews: list | None = None):
        """A Core ML-shaped STT: pieces() of the default 30 s rule whose
        decode answers 'p' for a piece (its size lands on `decoded`) and 'tail' for a
        preview of the audio after the last piece (its size lands on `previews`).
        The last preview while held sees exactly the audio the last piece will, so
        that size is a piece only after release."""
        stt = mock.Mock(
            spec=["streaming", "sample_rate", "pieces", "decode"],
            streaming=True, sample_rate=16000,
        )
        first, second, _last = self._PIECE_SIZES
        held = {}  # the recording, kept: release detaches it from voice.live

        def decode(piece):
            live = held.setdefault("live", voice.live)
            if piece.size in (first, second) or live is None or live.done.is_set():
                decoded.append(piece.size)
                return "p"
            if previews is not None:
                previews.append(piece.size)
            return "tail"

        stt.pieces.side_effect = lambda: backends.PieceDecoder(decode, 16000)
        voice.stt = stt
        return stt

    def test_a_pieces_backend_decodes_in_pieces_from_the_start(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        decoded: list[int] = []
        previews: list[int] = []
        stt = self._pieces_only_stt(voice, decoded, previews)

        statuses, paste, lines = self._hold_long(voice, [None, "p tail", "p p tail"])

        self.assertEqual(decoded, list(self._PIECE_SIZES), "each piece once, the last on release")
        self.assertEqual(statuses[1], "p tail", "the pieces so far plus a preview of the rest")
        # previews decode through the pieces' own decode, not stt.decode (Bark's lead
        # silence would go in twice), each under one piece's worth of audio
        stt.decode.assert_not_called()
        self.assertTrue(previews)
        self.assertLess(max(previews), 16000 * 35)
        self.assertTrue(
            any("after release, 3 pieces, 2 decoded while recording)" in line for line in lines)
        )
        paste.assert_called_once_with("p p p")
        record = config.read_history()[-1]
        self.assertEqual((record["raw"], record["streamed"]), ("p p p", True))

    def test_a_backend_without_previews_shows_only_its_pieces(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, live_transcript=True))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        decoded: list[int] = []
        stt = mock.Mock(
            spec=["streaming", "previews", "sample_rate", "pieces", "decode"],
            streaming=True, previews=False, sample_rate=16000,
        )
        stt.pieces.side_effect = lambda: backends.PieceDecoder(
            lambda piece: decoded.append(piece.size) or "p", 16000
        )
        voice.stt = stt

        statuses, paste, _lines = self._hold_long(voice, [None, "p", "p p"], settle=True)

        stt.decode.assert_not_called()  # Qwen3-ASR: a preview would be a full decode
        self.assertEqual(decoded, list(self._PIECE_SIZES))
        self.assertEqual(statuses[1], "p", "the partial grows a piece at a time")
        paste.assert_called_once_with("p p p")

    # Three pieces: the first ends with a sentence end inside it after 86 words, the
    # second only at its own end, the third comes after release.
    _EARLY_PIECES = ("word " * 85 + "stop. after", "more " * 10 + "done.", "last bit.")

    def _texts_stt(self, voice, texts: list[str]):
        """A Core ML-shaped STT whose pieces decode to `texts` in order; a preview of
        the audio after the last piece decodes to 'tail'."""
        stt = mock.Mock(
            spec=["streaming", "sample_rate", "pieces", "decode"],
            streaming=True, sample_rate=16000,
        )
        first, second, _last = self._PIECE_SIZES
        held = {}
        queue_ = list(texts)

        def decode(piece):
            live = held.setdefault("live", voice.live)
            if piece.size in (first, second) or live is None or live.done.is_set():
                return queue_.pop(0)
            return "tail"

        stt.pieces.side_effect = lambda: backends.PieceDecoder(decode, 16000)
        voice.stt = stt

    def _recording_cleaner(self, voice, calls: list, fail_while_held: bool = False):
        """A cleaner that capitalises 'word' and notes (text, still recording?); with
        `fail_while_held`, its first call while recording raises."""
        cleaner = mock.Mock(model_id="fake-cleaner")

        def cleanup(text, mode):
            held = voice.live is not None and not voice.live.done.is_set()
            calls.append((text, held))
            if held and fail_while_held and len(calls) == 1:
                raise RuntimeError("model busy")
            cleaner.last_stats = {"chunks": 1, "guarded": 0, "limited": 0}
            return text.replace("word", "Word"), None, 0.25

        cleaner.cleanup.side_effect = cleanup
        voice.cleaner = cleaner

    def test_settled_sentences_are_cleaned_while_recording_and_only_the_rest_after(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        self._texts_stt(voice, list(self._EARLY_PIECES))
        calls: list = []
        self._recording_cleaner(voice, calls)

        _statuses, paste, lines = self._hold_long(
            voice, [None, lambda _p, _l: len(calls) >= 1, lambda p, _l: bool(p and "done." in p)]
        )

        segment = "word " * 85 + "stop."
        rest = "after " + "more " * 10 + "done. last bit."
        self.assertEqual(calls, [(segment, True), (rest, False)])
        paste.assert_called_once_with(segment.replace("word", "Word") + " " + rest)
        record = config.read_history()[-1]
        self.assertEqual(
            {k: record[k] for k in ("cleanup_chunks", "cleanup_s", "cleaned_while_recording", "early_cleanup_s")},
            {"cleanup_chunks": 2, "cleanup_s": 0.25, "cleaned_while_recording": 86, "early_cleanup_s": 0.25},
        )
        self.assertTrue(
            any("86 words cleaned while recording" in line for line in lines), lines
        )

    def test_a_wake_dictation_cleans_while_recording_without_the_phrase_and_reuses_it(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        first, second, last = self._EARLY_PIECES
        self._texts_stt(voice, ["Dictate, " + first, second, last])
        calls: list = []
        self._recording_cleaner(voice, calls)
        start, stop = voice.start_recording, voice.stop_recording
        voice.cfg.save_history = True

        def start_from_wake(*args, **kwargs):  # as _start_from_wake marks its recording
            start(*args, **kwargs)
            voice.frames.wake_phrase, voice.trigger = "dictate", "wake"

        def stop_then_double_tap():  # a double tap while it is transcribed: refused, but it sets the trigger
            stop()
            voice.trigger = "latched"

        with (mock.patch.object(voice, "start_recording", side_effect=start_from_wake),
              mock.patch.object(voice, "stop_recording", side_effect=stop_then_double_tap),
              mock.patch.object(app.config, "append_history", return_value=1) as row):
            _statuses, paste, _lines = self._hold_long(
                voice, [None, lambda _p, _l: len(calls) >= 1, lambda p, _l: bool(p and "done." in p)]
            )
        self.assertEqual(row.call_args[0][0]["trigger"], "wake", "streamed, and its row still says how it started")

        segment = "word " * 85 + "stop."
        rest = "after " + "more " * 10 + "done. last bit."
        self.assertEqual(calls, [(segment, True), (rest, False)], "the phrase never reaches cleanup; nothing is cleaned twice")
        paste.assert_called_once_with(segment.replace("word", "Word") + " " + rest)

    def test_a_transcript_that_no_longer_starts_with_the_cleaned_sentences_is_cleaned_whole(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        self._texts_stt(voice, list(self._EARLY_PIECES))
        calls: list = []
        self._recording_cleaner(voice, calls)
        # the pieces' joined text with a word re-decoded differently at the start
        with mock.patch.object(
            backends.PieceDecoder, "finish",
            lambda decoder: "Word " + " ".join(decoder.texts[0].split()[1:]) + " more last bit.",
        ):
            _statuses, paste, _lines = self._hold_long(voice, [None, lambda _p, _l: len(calls) >= 1, None])

        whole = "Word " + "word " * 84 + "stop. after more last bit."
        self.assertEqual(calls[-1], (whole, False))
        paste.assert_called_once_with(whole.replace("word", "Word"))
        self.assertNotIn("cleaned_while_recording", config.read_history()[-1])

    def test_a_segment_that_fails_while_recording_leaves_everything_for_after_release(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        # the second piece holds a segment of its own, which must not be cleaned early
        pieces = ("word " * 85 + "stop. after", "more " * 85 + "done. again", "last bit.")
        self._texts_stt(voice, list(pieces))
        calls: list = []
        self._recording_cleaner(voice, calls, fail_while_held=True)

        _statuses, paste, lines = self._hold_long(
            voice,
            [
                None,
                lambda _p, ls: any("Cleanup while recording off" in line for line in ls),
                lambda p, _l: bool(p and "done." in p),
            ],
            settle=True,
        )

        raw = " ".join(pieces)
        self.assertEqual(calls, [("word " * 85 + "stop.", True), (raw, False)])
        paste.assert_called_once_with(raw.replace("word", "Word"))
        self.assertTrue(any("Cleanup while recording off" in line for line in lines))

    def test_cleanup_stream_takes_settled_text_up_to_a_sentence_end_inside_a_piece(self):
        stream = backends.CleanupStream(minimum_words=3)
        # under the minimum, then a sentence end only at a piece's own end
        self.assertIsNone(stream.next(["one two."]))
        self.assertIsNone(stream.next(["one two three four."]))
        # the latest sentence end inside a piece closes the segment
        self.assertEqual(
            stream.next(["one two. three four. five", "six."]), "one two. three four."
        )
        self.assertEqual(stream.taken, "one two. three four.".split())
        self.assertIsNone(stream.next(["one two. three four. five", "six."]), "nothing new")
        self.assertEqual(stream.rest("one two. three four. five six. seven"), "five six. seven")
        self.assertIsNone(stream.rest("One two. three four. five six."), "re-decoded")
        self.assertIsNone(stream.rest("one two."), "shorter than what was taken")

    def test_a_short_recording_is_one_decode_on_release(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        decoded: list[int] = []
        previews: list[int] = []
        stt = self._pieces_only_stt(voice, decoded, previews)
        lines: list[str] = []
        sink = app.logger.add(lambda m: lines.append(str(m)), format="{message}")
        self.addCleanup(app.logger.remove, sink)

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
        worker = app.threading.Thread(target=voice.process_next)
        worker.start()
        self.addCleanup(worker.join)
        audio = np.full((16000 * 3, 1), 0.5, dtype=np.float32)
        voice.audio_callback(audio, len(audio), None, None)
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.stop_recording()
            worker.join(timeout=5)
        voice.live = None

        self.assertEqual((decoded, previews), ([16000 * 3], []))  # no preview: under PARTIAL_STEP_S
        stt.decode.assert_not_called()
        self.assertTrue(any("whole-file: one piece)" in line for line in lines))
        paste.assert_called_once_with("p")
        self.assertFalse(config.read_history()[-1]["streamed"])

    def _pieces_or_tail(self, voice, tail, pieces: list | None = None):
        """decode() answers 'piece' for a piece (its size goes on `pieces`) and
        calls `tail` for a preview. The last preview while held sees exactly the
        audio the last piece will, so that size is a piece only after release."""
        first, second, last = self._PIECE_SIZES
        held = {}  # the recording, kept: release detaches it from voice.live

        def decode(audio):
            live = held.setdefault("live", voice.live)  # first decode: still held
            if audio.size in (first, second) or (
                audio.size == last and live.done.is_set()
            ):
                if pieces is not None:
                    pieces.append(audio.size)
                return "piece"
            return tail(audio)

        voice.stt.decode.side_effect = decode

    def test_past_the_mark_the_live_transcript_previews_the_audio_after_the_pieces(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, live_transcript=True))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()
        self._pieces_or_tail(voice, lambda audio: "tail")

        statuses, paste, lines = self._hold_long(
            voice, [None, "piece tail", "piece piece tail"]
        )

        self.assertEqual(statuses[1:], ["piece tail", "piece piece tail"])
        self.assertFalse(
            any(line.startswith("Heard so far") and "70s" in line for line in lines),
            "live-transcript previews go to the status only, not the log",
        )
        paste.assert_called_once_with("piece piece piece")

    def test_a_failing_preview_past_the_mark_stops_previews_but_not_the_pieces(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()
        previews: list[int] = []

        def tail(audio):
            previews.append(audio.size)
            raise RuntimeError("metal out of memory")

        self._pieces_or_tail(voice, tail)

        statuses, paste, lines = self._hold_long(
            voice,
            [
                lambda _p, ls: any("Live preview off for this recording" in line for line in ls),
                "piece",
                "piece piece",
            ],
            settle=True,
        )

        self.assertEqual(len(previews), 1, "off for the rest of the recording")
        self.assertIn("Live preview off for this recording: metal out of memory\n", lines)
        self.assertEqual(statuses[1:], ["piece", "piece piece"])
        paste.assert_called_once_with("piece piece piece")

    def test_a_short_held_recording_is_decoded_whole_file_on_release(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt(lambda audio: "whole-file words")

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
        voice.audio_callback(
            np.full((80000, 1), 0.5, dtype=np.float32), 80000, None, None
        )
        voice.audio_callback(
            np.full((8000, 1), 0.5, dtype=np.float32), 8000, None, None
        )
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.stop_recording()  # released before the worker took any of it
            self.assertTrue(voice.process_next(timeout=0))

        self.assertEqual(voice.stt.decoded, [88000], "no preview after release")
        paste.assert_called_once_with("whole-file words")
        record = config.read_history()[-1]
        self.assertEqual(
            (record["raw"], record["streamed"]), ("whole-file words", False)
        )

    def test_a_cancelled_held_recording_never_opens_a_piece_decoder(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
            voice.cancel_recording()
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            self.assertTrue(voice.process_next(timeout=0))

        self.assertIsNone(voice.live)
        voice.stt.pieces.assert_not_called()
        paste.assert_not_called()
        self.assertFalse(voice.processing)
        self.assertEqual(config.read_status()["state"], "idle")

    def test_a_streaming_failure_while_held_falls_back_to_whole_file_on_release(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = mock.Mock(
            streaming=True,
            sample_rate=16000,
            pieces=mock.Mock(side_effect=RuntimeError("metal out of memory")),
        )

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
            self.assertTrue(voice.process_next(timeout=0))  # the decoder fails to open
            self.assertIsNone(voice.live, "dead job detached from the recording")
            self.assertTrue(voice.recording)
            self.assertEqual(config.read_status()["state"], "recording")
            voice.audio_callback(np.ones((8, 1), dtype=np.float32), 8, None, None)
            voice.stop_recording()

        self.assertTrue(voice.processing)
        frames, _duration = voice.jobs.get_nowait()
        self.assertEqual(
            len(frames), 1, "release queued the frames for whole-file decoding"
        )

    def test_a_streaming_failure_at_release_decodes_the_recording_whole_file(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        answers = iter([RuntimeError("metal out of memory"), "whole-file words"])

        def decode(audio):
            answer = next(answers)
            if isinstance(answer, Exception):
                raise answer
            return answer

        voice.stt = self._held_stt(decode)

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
        voice.audio_callback(
            np.full((80000, 1), 0.5, dtype=np.float32), 80000, None, None
        )
        voice.audio_callback(
            np.full((8000, 1), 0.5, dtype=np.float32), 8000, None, None
        )
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.stop_recording()
            self.assertTrue(voice.process_next(timeout=0))

        self.assertEqual(
            [c.args[0].shape for c in voice.stt.decode.call_args_list],
            [(88000,), (88000, 1)],
            "the last piece, then the whole recording",
        )
        paste.assert_called_once_with("whole-file words")
        self.assertEqual(config.read_status()["state"], "idle")
        self.assertFalse(voice.processing)
        record = config.read_history()[-1]
        self.assertEqual(
            (record["raw"], record["streamed"]), ("whole-file words", False)
        )
        self.assertEqual(wavfile.read(config.last_audio_path())[1].shape, (88000,))

    def test_long_whole_file_paths_route_parakeet_through_piece_decoder(self):
        long_audio = self._speech_with_pauses(70, (27.0, 58.0))
        frame = long_audio.reshape(-1, 1)

        # 1a. process_audio at matching sample_rate -> ParakeetSTT.decode -> PieceDecoder
        stt, sizes, _clear, modules = self._fake_parakeet_stt()
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, save_history=False))
        voice.stt = stt
        voice.processing = True
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        with mock.patch.dict(sys.modules, modules), mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_audio([frame], 70.0)
        self.assertEqual(sizes, list(self._PIECE_SIZES), "process_audio decodes in pieces")
        paste.assert_called_once_with("part1 part2 part3")

        # 1b. process_audio at a different capture rate -> resampled -> ParakeetSTT.decode -> PieceDecoder
        stt, sizes, _clear, modules = self._fake_parakeet_stt()
        voice_48 = app.VoiceToText(
            config.Config(cleanup_enabled=False, save_history=False, sample_rate=48000)
        )
        voice_48.stt = stt
        voice_48.processing = True
        with (
            mock.patch.dict(sys.modules, modules),
            mock.patch.object(app, "resample_runs", return_value=long_audio) as resample,
            mock.patch.object(voice_48, "paste_to_cursor") as paste,
        ):
            voice_48.process_audio([np.full((48000, 1), 0.5, dtype=np.float32)], 70.0)
        self.assertEqual(sizes, list(self._PIECE_SIZES), "resampled audio decodes in pieces")
        self.assertEqual(resample.call_args.args[1:], ([(0, 48000, 48000)], 16000))
        paste.assert_called_once_with("part1 part2 part3")

        # 2. process_live fallback when streaming fails while the key is held
        stt, sizes, _clear, modules = self._fake_parakeet_stt()
        voice_held = app.VoiceToText(config.Config(cleanup_enabled=False, save_history=False))
        voice_held.stt = stt
        real_pieces = stt.pieces
        calls = {"n": 0}

        def fail_once_pieces():
            calls["n"] += 1
            if calls["n"] == 1:
                raise RuntimeError("stream failed while held")
            return real_pieces()

        with (
            mock.patch.dict(sys.modules, modules),
            mock.patch.object(stt, "pieces", side_effect=fail_once_pieces),
            mock.patch.object(app.sd, "InputStream"),
            mock.patch.object(voice_held, "paste_to_cursor") as paste,
        ):
            voice_held.start_recording()
            self.assertTrue(voice_held.process_next(timeout=0))  # fails while held, detaches
            self.assertIsNone(voice_held.live)
            voice_held.audio_callback(frame, len(frame), None, None)
            voice_held.stop_recording()  # queues (frames, duration) for process_audio
            self.assertTrue(voice_held.process_next(timeout=0))
        self.assertEqual(sizes, list(self._PIECE_SIZES), "while-held fallback decodes in pieces")
        paste.assert_called_once_with("part1 part2 part3")

        # 3. process_live fallback when streaming fails at release
        stt, sizes, _clear, modules = self._fake_parakeet_stt()
        voice_rel = app.VoiceToText(config.Config(cleanup_enabled=False, save_history=False))
        voice_rel.stt = stt
        real_finish = backends.PieceDecoder.finish
        finish_calls = {"n": 0}

        def fail_first_finish(decoder):
            finish_calls["n"] += 1
            if finish_calls["n"] == 1:
                raise RuntimeError("piece failed at release")
            return real_finish(decoder)

        with (
            mock.patch.dict(sys.modules, modules),
            mock.patch.object(backends.PieceDecoder, "finish", fail_first_finish),
            mock.patch.object(app.sd, "InputStream"),
            mock.patch.object(voice_rel, "paste_to_cursor") as paste,
        ):
            voice_rel.start_recording()
            voice_rel.audio_callback(frame, len(frame), None, None)
            voice_rel.stop_recording()
            self.assertTrue(voice_rel.process_next(timeout=0))
        # 1 live piece ran in the while loop before finish() raised; then the
        # at-release fallback re-decoded the whole 70 s recording in pieces
        self.assertEqual(sizes[:1], [self._PIECE_SIZES[0]])
        self.assertEqual(sizes[1:], list(self._PIECE_SIZES), "at-release fallback decodes in pieces")
        paste.assert_called_once_with("part2 part3 part4")

    def test_partials_reach_the_status_file_but_never_the_log(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        lines: list[str] = []
        sink = app.logger.add(
            lambda message: lines.append(str(message)), format="{message}"
        )
        self.addCleanup(app.logger.remove, sink)

        voice._show_partial("hello secret words", 16000 * 5)

        self.assertEqual(
            [line.strip() for line in lines], ["Heard so far: 3 words in 5s"]
        )
        self.assertEqual(config.read_status()["partial"], "hello secret words")

    def _pill_listener(self):
        """A datagram socket where the menu app's pill would listen."""
        config.ensure_dirs()
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        listener.bind(str(config.live_socket_path()))
        listener.setblocking(False)
        self.addCleanup(listener.close)
        return listener

    def _pill_events(self, listener) -> list[dict]:
        events = []
        while True:
            try:
                events.append(json.loads(listener.recv(4096)))
            except BlockingIOError:
                return events

    def test_status_changes_reach_the_menu_apps_pill(self):
        voice = app.VoiceToText(config.Config(backend="parakeet", cleanup_enabled=False, mode="casual"))
        listener = self._pill_listener()

        voice._set_state("recording", partial="hello there")

        self.assertEqual(
            self._pill_events(listener),
            [
                {
                    "pid": os.getpid(),
                    "state": "recording",
                    "stt": "parakeet-v3",
                    "cleanup": "off",
                    "mode": "casual",
                    "streaming": False,
                    "live_transcript": False,
                    "reload": True,
                    "restart_signal": "USR2",
                    "cleanup_loading": False,
                    "stt_loading": False,
                    "config": str(config.config_path()),
                    "error": "",
                    "warning": "",
                    "hands_free": False,
                    "words": 2,
                    "partial": "hello there",
                }
            ],
        )

    def test_status_changes_work_with_no_menu_app_listening(self):
        voice = app.VoiceToText(config.Config(backend="parakeet", cleanup_enabled=False, mode="casual"))
        config.ensure_dirs()

        voice._set_state("recording")

        self.assertEqual(
            json.loads((config.run_dir() / "status.json").read_text()),
            {
                "pid": os.getpid(),
                "state": "recording",
                "stt": "parakeet-v3",
                "cleanup": "off",
                "mode": "casual",
                "streaming": False,
                "live_transcript": False,
                "reload": True,
                "restart_signal": "USR2",
                "cleanup_loading": False,
                "stt_loading": False,
                "config": str(config.config_path()),
                "error": "",
                "warning": "",
                "hands_free": False,
            },
        )

    def test_status_advertises_live_transcript_only_when_enabled_and_capture_can_stream(self):
        voice = app.VoiceToText(config.Config(backend="parakeet", cleanup_enabled=False, mode="casual"))
        listener = self._pill_listener()
        voice.stt = self._held_stt()
        for rate, backend_streams, live, available in (
            (16000, True, True, True),
            (16000, True, False, True),  # decodes while held, but the transcript is off
            (48000, True, True, False),
            (16000, False, True, False),
        ):
            with self.subTest(rate=rate, backend_streams=backend_streams, live=live):
                voice.cfg.sample_rate = rate
                voice.stt.streaming = backend_streams
                voice.cfg.live_transcript = live

                voice._set_state("idle")

                expected = {
                    "pid": os.getpid(),
                    "state": "idle",
                    "stt": "parakeet-v3",
                    "cleanup": "off",
                    "mode": "casual",
                    "streaming": available,
                    "live_transcript": available and live,
                    "reload": True,
                    "restart_signal": "USR2",
                    "cleanup_loading": False,
                    "stt_loading": False,
                    "config": str(config.config_path()),
                    "error": "",
                    "warning": "",
                }
                self.assertEqual(self._pill_events(listener), [expected])
                self.assertEqual(
                    json.loads((config.run_dir() / "status.json").read_text()),
                    expected,
                )

    def test_input_level_reaches_the_pill_only_once_the_recording_shows(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        listener = self._pill_listener()
        voice.recording = True
        block = np.full((320, 1), 0.5, dtype=np.float32)

        voice.audio_callback(block, 320, None, None)  # still inside the hold
        hidden = self._pill_events(listener)
        voice.shown = True
        voice.audio_callback(block, 320, None, None)

        self.assertEqual(hidden, [])
        self.assertEqual(self._pill_events(listener), [{"level": 0.5}])

    def test_short_blocks_fold_into_the_loudest_level_per_interval(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        listener = self._pill_listener()
        voice.recording = voice.shown = True
        clock = [100.0]

        with mock.patch.object(app.time, "perf_counter", lambda: clock[0]):
            for value in (0.4, 0.1, 0.2):  # the first goes out; two held after it
                voice.audio_callback(
                    np.full((32, 1), value, dtype=np.float32), 32, None, None
                )
                clock[0] += app.LEVEL_INTERVAL_S / 4
            clock[0] += app.LEVEL_INTERVAL_S
            voice.audio_callback(
                np.full((32, 1), 0.3, dtype=np.float32), 32, None, None
            )

        self.assertEqual(self._pill_events(listener), [{"level": 0.4}, {"level": 0.3}])

    def test_a_streamed_recording_with_no_audio_returns_to_idle(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
            voice.record_start -= 1.0  # held, but the device produced no frames
            voice.stop_recording()
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            self.assertTrue(voice.process_next(timeout=0))

        self.assertEqual(config.read_status()["state"], "idle")
        self.assertFalse(voice.processing)
        self.assertEqual(voice.stt.decoded, [])
        voice.stt.transcribe.assert_not_called()
        paste.assert_not_called()

    def test_a_cancelled_streaming_job_does_not_touch_the_next_recording(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
            voice.cancel_recording()  # first tap of a double-tap
            voice.start_recording()  # second tap: hands-free recording begins
            stale = voice.jobs.get_nowait()
            self.assertTrue(stale.cancelled)
            voice.process_live(stale)

        self.assertTrue(voice.recording)
        self.assertEqual(config.read_status()["state"], "recording")
        self.assertFalse(voice.processing)

    def test_whisper_backend_keeps_the_whole_file_path(self):
        voice = app.VoiceToText(config.Config(backend="whisper", cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        # Same capture rate as Parakeet, so only the missing streaming path decides.
        voice.stt = mock.Mock(
            spec=["transcribe", "streaming", "sample_rate"],
            streaming=False,
            sample_rate=16000,
        )

        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
            self.assertIsNone(voice.live)
            voice.frames = [np.ones((8, 1), dtype=np.float32)]
            voice.stop_recording()
        with mock.patch.object(voice, "process_audio") as process:
            self.assertTrue(voice.process_next(timeout=0))

        self.assertFalse(voice.can_stream())
        frames, duration = process.call_args.args
        self.assertEqual(len(frames), 1)
        self.assertGreaterEqual(duration, 0)

    def test_streaming_is_off_when_the_capture_rate_is_not_the_models(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, sample_rate=48000))
        voice.stt = self._held_stt()

        self.assertFalse(voice.can_stream())

    def test_a_config_from_before_the_stream_was_removed_still_loads(self):
        config.write_config('[transcription]\nstreaming_mode = "hacky"\n')

        cfg = config.load()

        self.assertFalse(hasattr(cfg, "streaming_mode"))
        self.assertNotIn("transcription.streaming_mode", config.settings())
        with self.assertRaises(SystemExit):
            config.set_value("transcription.streaming_mode", "off")

    def test_clipboard_is_restored_when_paste_fails(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        original = mock.Mock()
        original.types.return_value = ["public.png", "public.utf8-plain-text"]
        original.dataForType_.side_effect = lambda kind: {
            "public.png": b"",
            "public.utf8-plain-text": b"text",
        }[kind]
        pasteboard = mock.Mock()
        pasteboard.pasteboardItems.return_value = [original]
        pasteboard.setString_forType_.return_value = True
        restored_item = mock.Mock()
        item_class = mock.Mock()
        item_class.alloc.return_value.init.return_value = restored_item
        fake_appkit = types.SimpleNamespace(
            NSPasteboard=mock.Mock(
                generalPasteboard=mock.Mock(return_value=pasteboard)
            ),
            NSPasteboardItem=item_class,
            NSPasteboardTypeString="public.utf8-plain-text",
        )
        fake_quartz = types.SimpleNamespace(
            CGEventCreateKeyboardEvent=lambda *_args: object(),
            CGEventPost=lambda *_args: None,
            CGEventSetFlags=mock.Mock(side_effect=RuntimeError("paste failed")),
            kCGEventFlagMaskCommand=1,
            kCGHIDEventTap=0,
        )

        with (
            mock.patch.dict(
                sys.modules, {"AppKit": fake_appkit, "Quartz": fake_quartz}
            ),
            self.assertRaisesRegex(RuntimeError, "paste failed"),
        ):
            voice.paste_to_cursor("dictated")

        self.assertEqual(
            [call.args for call in restored_item.setData_forType_.call_args_list],
            [(b"", "public.png"), (b"text", "public.utf8-plain-text")],
        )
        pasteboard.writeObjects_.assert_called_once_with([restored_item])

    def test_clipboard_is_not_restored_over_a_new_user_copy(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        pasteboard = mock.Mock()
        pasteboard.pasteboardItems.return_value = []
        pasteboard.setString_forType_.return_value = True
        pasteboard.changeCount.side_effect = [9, 9, 10, 11]
        fake_appkit = types.SimpleNamespace(
            NSPasteboard=mock.Mock(
                generalPasteboard=mock.Mock(return_value=pasteboard)
            ),
            NSPasteboardItem=mock.Mock(),
            NSPasteboardTypeString="public.utf8-plain-text",
        )
        fake_quartz = types.SimpleNamespace(
            CGEventCreateKeyboardEvent=lambda *_args: object(),
            CGEventPost=lambda *_args: None,
            CGEventSetFlags=lambda *_args: None,
            CGEventSetIntegerValueField=lambda *_args: None,
            kCGEventFlagMaskCommand=1,
            kCGEventSourceUserData=42,
            kCGHIDEventTap=0,
        )

        with mock.patch.dict(sys.modules, {"AppKit": fake_appkit, "Quartz": fake_quartz}):
            voice.paste_to_cursor("dictated")
            voice.restore_clipboard()

        pasteboard.prepareForNewContentsWithOptions_.assert_called_once()
        pasteboard.clearContents.assert_not_called()
        pasteboard.writeObjects_.assert_not_called()

    class _Item:
        """An NSPasteboardItem: alloc().init(), then data by type."""

        @classmethod
        def alloc(cls):
            return cls()

        def init(self):
            self.data = {}
            return self

        def setData_forType_(self, data, kind):
            self.data[kind] = data

        def types(self):
            return list(self.data)

        def dataForType_(self, kind):
            return self.data.get(kind)

    class _Pasteboard:
        """The general pasteboard: items, and a change count every write bumps."""

        TEXT = "public.utf8-plain-text"

        def __init__(self, item_class, text):
            self.item_class, self.changes, self.items = item_class, 0, []
            self.copy(text)

        def copy(self, text):  # what Cmd+C in another app does
            self.clearContents()
            self.setString_forType_(text, self.TEXT)

        def text(self):
            return self.items[0].dataForType_(self.TEXT) if self.items else None

        def changeCount(self):
            return self.changes

        def pasteboardItems(self):
            return list(self.items)

        def clearContents(self):
            self.items, self.changes, self.options = [], self.changes + 1, 0

        def prepareForNewContentsWithOptions_(self, options):
            self.clearContents()
            self.options = options

        def setString_forType_(self, text, kind):
            if not self.items:
                self.items = [self.item_class.alloc().init()]
            self.items[0].setData_forType_(text, kind)
            return True

        def writeObjects_(self, items):
            self.items = list(items)
            return True

    def _clipboard(self, text):
        board = self._Pasteboard(self._Item, text)
        appkit = types.SimpleNamespace(NSPasteboardItem=self._Item, NSPasteboardTypeString=board.TEXT)
        patch = mock.patch.dict(sys.modules, {"AppKit": appkit})
        patch.start()
        self.addCleanup(patch.stop)
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        self.addCleanup(voice.restore_clipboard)
        return voice, board

    def test_a_dictation_on_the_clipboard_is_not_for_clipboard_managers_or_other_devices(self):
        voice, board = self._clipboard("copied earlier")
        password, only_this_mac = "org.nspasteboard.ConcealedType", 1
        seen = []

        def press():
            seen.append((dict(board.items[0].data), board.options))

        voice._paste(board, "dictated", press)
        voice.restore_clipboard()
        seen.append((dict(board.items[0].data), board.options))
        board.copy("hunter2")
        board.setString_forType_("", password)
        voice._paste(board, "again", lambda: None)
        voice.restore_clipboard()
        seen.append((dict(board.items[0].data), board.options))

        self.assertEqual(list(seen[0][0])[0], "org.nspasteboard.TransientType", "the text is never there without it")
        self.assertEqual(seen, [
            ({"org.nspasteboard.TransientType": "", board.TEXT: "dictated"}, only_this_mac),
            ({board.TEXT: "copied earlier"}, 0),
            ({board.TEXT: "hunter2", password: ""}, only_this_mac),
        ])

    def test_an_app_slow_to_take_the_paste_still_gets_the_dictation(self):
        # #276: v2t put the old clipboard back 0.3 s after Cmd+V, so an app that read the
        # clipboard later pasted that instead of the dictation.
        voice, board = self._clipboard("copied earlier")
        pasted = []
        reader = threading.Timer(0.6, lambda: pasted.append(board.text()))

        t0 = time.perf_counter()
        voice._paste(board, "dictated", reader.start)
        returned_s = time.perf_counter() - t0
        timer = voice.pending_restore[0]
        reader.join(5)
        timer.join(5)

        self.assertEqual(pasted, ["dictated"])
        self.assertEqual(board.text(), "copied earlier")
        self.assertLess(returned_s, 0.25)  # the wait no longer holds up the next dictation

    def test_a_paste_before_the_last_restore_keeps_the_users_clipboard(self):
        voice, board = self._clipboard("copied earlier")

        voice._paste(board, "one", lambda: None)
        voice._paste(board, "two", lambda: None)
        voice.restore_clipboard()

        self.assertEqual(board.text(), "copied earlier")

    def test_a_timer_never_restores_a_later_paste(self):
        voice, board = self._clipboard("copied earlier")

        voice._paste(board, "one", lambda: None)
        first = voice.pending_restore
        voice._paste(board, "two", lambda: None)
        voice.restore_clipboard(only=first[1])  # the first paste's timer, firing late

        self.assertEqual(board.text(), "two")
        voice.restore_clipboard()
        self.assertEqual(board.text(), "copied earlier")

    def test_a_restart_brings_the_clipboard_back_first(self):
        voice, board = self._clipboard("copied earlier")
        voice._paste(board, "dictated", lambda: None)

        with (
            mock.patch.object(app, "CLIPBOARD_RESTORE_S", 0.05),
            mock.patch.object(voice, "_await_mic_closed"),
            mock.patch.object(voice, "_clear_status"),
            mock.patch.object(app.os, "execv") as execv,
        ):
            voice._reload()

        execv.assert_called_once()
        self.assertEqual(board.text(), "copied earlier")
        self.assertIsNone(voice.pending_restore)

    def test_a_stop_while_the_clipboard_settles_stops_rather_than_restarts(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))

        def stop_meanwhile():
            voice.stopping = True

        with (
            mock.patch.object(voice, "settle_clipboard", side_effect=stop_meanwhile),
            mock.patch.object(app.os, "execv") as execv,
        ):
            voice._restart_for_microphone()

        execv.assert_not_called()

    def test_a_copy_after_the_paste_is_kept(self):
        voice, board = self._clipboard("copied earlier")

        voice._paste(board, "dictated", lambda: None)
        board.copy("copied after")
        voice.restore_clipboard()

        self.assertEqual(board.text(), "copied after")

    def test_engine_paste_waits_for_shared_clipboard_lock_from_recent_menu(self):
        # #225: if the Mac menu app holds run/clipboard.lock while pasting a recent
        # dictation, the engine waits until it restores the original clipboard and
        # releases the lock before snapshotting, so neither paste loses the clipboard.
        import fcntl

        voice, board = self._clipboard("recent temporary paste")
        lock_path = config.run_dir() / "clipboard.lock"
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        holder = os.open(str(lock_path), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)

        def finish_native_restore():
            time.sleep(0.08)
            board.copy("user original clipboard")
            os.close(holder)

        t = threading.Thread(target=finish_native_restore)
        t.start()
        try:
            voice._paste(board, "engine dictation", lambda: None)
        finally:
            t.join(5)

        self.assertEqual(board.text(), "engine dictation")
        voice.restore_clipboard()
        self.assertEqual(board.text(), "user original clipboard")

    def test_engine_paste_waits_for_clipboard_lock_even_when_stopping_and_fails_on_timeout(self):
        import fcntl

        voice, board = self._clipboard("recent temporary paste")
        lock_path = config.run_dir() / "clipboard.lock"
        lock_path.parent.mkdir(parents=True, exist_ok=True)

        # (a) Graceful stop must still wait for the native lease to finish restoring.
        holder = os.open(str(lock_path), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        voice.stopping = True

        def finish_native_restore():
            time.sleep(0.08)
            board.copy("user original clipboard")
            os.close(holder)

        t = threading.Thread(target=finish_native_restore)
        t.start()
        try:
            voice._paste(board, "final dictation", lambda: None)
        finally:
            t.join(5)
        self.assertEqual(board.text(), "final dictation")
        voice.restore_clipboard()
        self.assertEqual(board.text(), "user original clipboard")

        # (b) Contention timeout raises without modifying the clipboard.
        stuck = os.open(str(lock_path), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(stuck, fcntl.LOCK_EX | fcntl.LOCK_NB)
        board.copy("untouched temp clipboard")
        try:
            with mock.patch.object(app, "CLIPBOARD_RESTORE_S", -0.95):
                with self.assertRaises(RuntimeError):
                    voice._paste(board, "should not overwrite", lambda: None)
        finally:
            os.close(stuck)
        self.assertEqual(board.text(), "untouched temp clipboard")

    def test_deliver_skips_paste_and_saves_history_if_app_changes_during_clipboard_wait(self):
        import fcntl

        voice = app.VoiceToText(config.Config(cleanup_enabled=False, save_history=True))
        voice.stt = mock.Mock(transcribe=lambda path: "dictated words")
        voice.processing = True
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)

        lock_path = config.run_dir() / "clipboard.lock"
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        holder = os.open(str(lock_path), os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)

        front_pid = [100]

        def switch_and_release():
            time.sleep(0.08)
            front_pid[0] = 200  # user switched apps during clipboard lease wait
            os.close(holder)

        sent = []
        pasted = []
        t = threading.Thread(target=switch_and_release)
        t.start()
        try:
            with (
                mock.patch.object(voice, "_frontmost_pid", side_effect=lambda: front_pid[0]),
                mock.patch.object(voice, "_send_live", side_effect=lambda e: sent.append(e["state"])),
                mock.patch.object(voice, "paste_to_cursor", side_effect=pasted.append),
            ):
                voice.process_audio([np.ones((8, 1), dtype=np.float32)], 1.0)
        finally:
            t.join(5)

        self.assertEqual(pasted, [])
        self.assertNotIn("delivering", sent)
        rows = config.read_history()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[-1]["clean"], "dictated words")
        self.assertIn("destination app changed", rows[-1]["outcome"])

    def test_paste_aborts_before_clear_if_clipboard_snapshot_keeps_changing(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        pasteboard = mock.Mock()
        pasteboard.pasteboardItems.return_value = []
        pasteboard.changeCount.side_effect = [1, 2, 3, 4]
        fake_appkit = types.SimpleNamespace(
            NSPasteboard=mock.Mock(
                generalPasteboard=mock.Mock(return_value=pasteboard)
            ),
            NSPasteboardItem=mock.Mock(),
            NSPasteboardTypeString="public.utf8-plain-text",
        )
        fake_quartz = types.SimpleNamespace(
            CGEventCreateKeyboardEvent=lambda *_args: object(),
            CGEventPost=lambda *_args: None,
            CGEventSetFlags=lambda *_args: None,
            CGEventSetIntegerValueField=lambda *_args: None,
            kCGEventFlagMaskCommand=1,
            kCGEventSourceUserData=42,
            kCGHIDEventTap=0,
        )

        with (
            mock.patch.dict(
                sys.modules, {"AppKit": fake_appkit, "Quartz": fake_quartz}
            ),
            self.assertRaisesRegex(RuntimeError, "clipboard changed"),
        ):
            voice.paste_to_cursor("dictated")

        pasteboard.clearContents.assert_not_called()

    def test_history_is_a_private_sqlite_table_with_one_row_per_entry(self):
        config.append_history({"raw": "hello", "clean": "Hello.", "streamed": True})
        config.append_history({"raw": "again", "clean": "Again.", "novel": "x"})

        path = config.history_path()
        rows = config.read_history()

        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
        self.assertEqual([r["clean"] for r in rows], ["Hello.", "Again."])
        self.assertIs(rows[0]["streamed"], True)
        self.assertEqual(rows[1]["novel"], "x", "unknown keys ride in the extra column")
        self.assertTrue(rows[0]["ts"].endswith("+00:00"))
        self.assertTrue(rows[0]["version"] and rows[0]["host"], "filled in by append")
        with sqlite3.connect(path) as con:
            names = [r[1] for r in con.execute("PRAGMA table_info(transcriptions)")]
        self.assertEqual(names[:2], ["id", "ts"])
        self.assertEqual(set(names[1:]), {name for name, _ in config.HISTORY_COLUMNS})

    def test_the_jsonl_history_is_imported_once_and_left_in_place(self):
        legacy = config.legacy_history_path()
        legacy.parent.mkdir(parents=True, exist_ok=True)
        legacy.write_text(
            json.dumps({"ts": "2026-01-01T00:00:00+00:00", "raw": "a", "clean": "A."})
            + "\n"
            + json.dumps(
                {
                    "ts": "2026-01-02T00:00:00+00:00",
                    "source": "/x.wav",
                    "raw": "b",
                    "clean": "B.",
                }
            )
            + "\nnot json\n"
        )

        first = config.read_history()
        config.append_history({"raw": "c", "clean": "C."})
        second = config.read_history()

        self.assertEqual([r["clean"] for r in first], ["A.", "B."])
        self.assertEqual((first[0]["trigger"], first[0]["outcome"]), ("hold", "pasted"))
        self.assertEqual(
            (first[1]["trigger"], first[1]["outcome"]), ("file", "printed")
        )
        self.assertEqual([r["clean"] for r in second], ["A.", "B.", "C."])
        self.assertTrue(legacy.exists(), "the JSONL is the user's; never removed")

        # A v2t from before the database is still running and appends a line.
        with legacy.open("a") as f:
            f.write(
                json.dumps(
                    {"ts": "2026-01-03T00:00:00+00:00", "raw": "d", "clean": "D."}
                )
                + "\n"
            )
            f.write('{"ts": "2026-01-04T00:00:00+00:00", "raw": "half')  # mid-write

        third = config.read_history()

        self.assertEqual([r["clean"] for r in third], ["A.", "B.", "C.", "D."])
        self.assertEqual(
            [r["clean"] for r in config.read_history()], ["A.", "B.", "C.", "D."]
        )

    def test_an_interrupted_import_leaves_nothing_and_is_retried(self):
        legacy = config.legacy_history_path()
        legacy.parent.mkdir(parents=True, exist_ok=True)
        legacy.write_text(
            json.dumps({"ts": "2026-01-01T00:00:00+00:00", "raw": "a", "clean": "A."})
            + "\n"
            + json.dumps({"ts": "2026-01-02T00:00:00+00:00", "raw": "b", "clean": "B."})
            + "\n"
        )
        real_insert = config._insert_history
        calls = []

        def crash_on_second(con, record):
            calls.append(record["raw"])
            if len(calls) == 2:
                raise sqlite3.OperationalError("disk I/O error")
            real_insert(con, record)

        with mock.patch.object(config, "_insert_history", side_effect=crash_on_second):
            with self.assertRaises(sqlite3.OperationalError):
                config.read_history()

        self.assertTrue(config.history_path().exists(), "the file alone is no marker")
        with sqlite3.connect(config.history_path()) as con:
            self.assertEqual(
                con.execute("select count(*) from transcriptions").fetchone()[0], 0
            )
            self.assertIsNone(
                con.execute(
                    "select value from meta where key='legacy_offset'"
                ).fetchone()
            )

        self.assertEqual([r["clean"] for r in config.read_history()], ["A.", "B."])
        self.assertEqual([r["clean"] for r in config.read_history()], ["A.", "B."])

    def test_a_new_history_column_is_added_to_an_existing_database(self):
        config.append_history({"raw": "a", "clean": "A."})
        with sqlite3.connect(config.history_path()) as con:
            con.execute("ALTER TABLE transcriptions DROP COLUMN loud_frac")

        config.append_history({"raw": "b", "clean": "B.", "loud_frac": 0.5})

        self.assertEqual(config.read_history()[-1]["loud_frac"], 0.5)

    def test_audio_levels_tell_speech_from_a_dead_input(self):
        sr = 16000
        t = np.arange(3 * sr) / sr
        speech = (0.1 * np.sin(2 * np.pi * 200 * t)).astype(np.float32)
        dead = np.zeros(3 * sr, dtype=np.float32)
        dead[sr // 2] = 1.0  # the pop of a Bluetooth link opening
        dead[sr:] = np.random.default_rng(0).normal(0, 0.001, 2 * sr)

        live = app.audio_levels(speech, sr)
        silent = app.audio_levels(dead, sr)

        self.assertEqual(live["loud_frac"], 1.0, "every frame of a long run counts")
        self.assertEqual(app.level_warning(live, 3.0, "Mic"), "")
        short_runs = np.zeros(20 * 1600, dtype=np.float32)
        short_runs[0:3200] = 0.1  # two loud frames: a click, not speech
        short_runs[8000:12800] = 0.1  # three loud frames: counts, all three
        self.assertEqual(app.audio_levels(short_runs, sr)["loud_frac"], 3 / 20)
        self.assertLess(silent["loud_frac"], 0.02)
        self.assertEqual(silent["peak"], 1.0)
        self.assertGreater(silent["zero_frac"], 0.3)
        self.assertIn("from LABLABLA", app.level_warning(silent, 3.0, "LABLABLA"))
        self.assertEqual(app.level_warning(silent, 0.5, "LABLABLA"), "", "too short")
        self.assertEqual(app.audio_levels(np.zeros(0), sr)["loud_frac"], 0.0)

    def test_a_near_silent_dictation_is_pasted_and_warned_about(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = mock.Mock(transcribe=mock.Mock(return_value="yeah yeah"))
        voice.input_device = "LABLABLA"
        voice.trigger = "latched"
        config.ensure_dirs()
        quiet = np.full((3 * 16000, 1), 0.002, dtype=np.float32)
        quiet[0, 0] = 0.9

        with (
            mock.patch.object(voice, "paste_to_cursor") as paste,
            mock.patch.object(app, "_notify") as notify,
        ):
            voice.process_audio([quiet], 3.0)

        paste.assert_called_once_with("yeah yeah")
        notify.assert_called_once()
        self.assertIn("from LABLABLA", notify.call_args.args[1])
        self.assertIn("from LABLABLA", config.read_status()["warning"])
        row = config.read_history()[-1]
        self.assertEqual(
            {
                k: row[k]
                for k in ("trigger", "device", "sample_rate", "outcome", "replacements")
            },
            {
                "trigger": "latched",
                "device": "LABLABLA",
                "sample_rate": 16000,
                "outcome": "pasted",
                "replacements": 0,
            },
        )
        self.assertIn("from LABLABLA", row["level_warning"])
        self.assertLess(row["loud_frac"], 0.02)

    def test_a_normal_dictation_records_levels_without_a_warning(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = mock.Mock(transcribe=mock.Mock(return_value="hello"))
        config.ensure_dirs()
        sr = 16000
        speech = (
            (0.1 * np.sin(np.arange(2 * sr) * 0.1)).astype(np.float32).reshape(-1, 1)
        )

        with (
            mock.patch.object(voice, "paste_to_cursor"),
            mock.patch.object(app, "_notify") as notify,
        ):
            voice.process_audio([speech], 2.0)

        notify.assert_not_called()
        row = config.read_history()[-1]
        self.assertNotIn("level_warning", row)
        self.assertGreaterEqual(row["loud_frac"], 0.9)
        self.assertEqual(config.read_status()["warning"], "")

    def test_a_near_silent_recording_with_no_transcript_still_warns(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = mock.Mock(transcribe=mock.Mock(return_value=""))
        voice.input_device = "LABLABLA"
        config.ensure_dirs()
        quiet = np.full((3 * 16000, 1), 0.002, dtype=np.float32)
        quiet[0, 0] = 0.9

        with mock.patch.object(app, "_notify") as notify:
            voice.process_audio([quiet], 3.0)

        notify.assert_called_once()
        self.assertIn("from LABLABLA", config.read_status()["warning"])
        row = config.read_history()[-1]
        self.assertEqual(row["outcome"], "error: no speech detected")
        self.assertIn("from LABLABLA", row["level_warning"])

    def test_a_transcription_crash_is_recorded_with_the_recording_facts(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = mock.Mock(transcribe=mock.Mock(side_effect=RuntimeError("metal")))
        voice.input_device = "MacBook Pro Microphone"
        config.ensure_dirs()
        speech = np.full((2 * 16000, 1), 0.1, dtype=np.float32)

        voice.process_audio([speech], 2.0)

        row = config.read_history()[-1]
        self.assertEqual(row["outcome"], "error: RuntimeError: metal")
        self.assertEqual(row["device"], "MacBook Pro Microphone")
        self.assertEqual(row["loud_frac"], 1.0)
        self.assertEqual(config.read_status()["state"], "error")

    def test_a_dictation_is_pasted_when_the_disk_is_full(self):
        full = OSError(28, "No space left on device")
        config.ensure_dirs()
        for rate in (16000, 48000):  # as the model takes it, and one it must be brought to its rate for
            voice = app.VoiceToText(config.Config(cleanup_enabled=False, sample_rate=rate))
            voice.stt = mock.Mock(sample_rate=16000, decode=mock.Mock(return_value="buy milk"))

            with (self.subTest(rate=rate), mock.patch.object(app.sd, "InputStream"),
                  mock.patch.object(app.config, "write_status", side_effect=full),
                  mock.patch.object(app.config, "append_history", side_effect=full),
                  mock.patch.object(app.wavfile, "write", side_effect=full),
                  mock.patch.object(voice, "paste_to_cursor") as paste, mock.patch.object(app.logger, "error") as error):
                voice.start_recording(show=False)
                voice._take_block(np.full((rate, 1), 0.1, dtype=np.float32))
                voice.stop_recording()
                voice.process_next(timeout=1)

                paste.assert_called_once()
                self.assertEqual(paste.call_args.args[0].strip(), "buy milk")
                self.assertEqual(voice.state, "idle")
                self.assertEqual([str(call.args[0]) for call in error.call_args_list],
                                 ["Could not write the status: [Errno 28] No space left on device"], "once, not at every change")

    def test_a_dead_input_error_is_recorded_too(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.input_device = "Microsoft Teams Audio"
        config.ensure_dirs()

        with mock.patch.object(app.subprocess, "run"):
            voice.process_audio([np.zeros((16000, 1), dtype=np.float32)], 1.0)

        row = config.read_history()[-1]
        self.assertEqual(row["outcome"], "error: no audio captured")
        self.assertEqual(row["device"], "Microsoft Teams Audio")
        self.assertNotIn("raw", row)
        self.assertEqual(config.read_status()["state"], "error")

    def test_notifications_go_through_osascript_with_quotes_escaped(self):
        with mock.patch.object(app.subprocess, "run") as run:
            self.real_notify('v2t: "check"', 'peak 1.00 from "LABLABLA"')

        argv = run.call_args.args[0]
        self.assertEqual(argv[:2], ["osascript", "-e"])
        self.assertEqual(
            argv[2],
            'display notification "peak 1.00 from \\"LABLABLA\\"" '
            'with title "v2t: \\"check\\""',
        )

    def test_recording_captures_the_input_device_name(self):
        voice, _tap = self._tapper()
        with mock.patch.object(
            app.sd, "query_devices", return_value={"name": "USB PnP Sound Device"}
        ):
            voice.on_press("HOTKEY")

        self.assertEqual(voice.input_device, "USB PnP Sound Device")
        self.assertEqual(voice.trigger, "hold")

    def test_a_recording_after_a_wake_dictation_names_its_own_microphone(self):
        voice, _tap = self._tapper()
        voice.input_device = "MacBook Pro Microphone"  # what a dictation the phrase started recorded from
        with (mock.patch.object(app.sd, "query_devices", return_value={"name": "AirPods Pro"}),
              mock.patch.object(voice, "_devices_current", return_value=True),  # PortAudio's list is current
              mock.patch.object(voice, "_nominal_rate_changed", return_value=False)):
            voice.on_press("HOTKEY")
        self.assertEqual(voice.input_device, "AirPods Pro")

    def test_a_tap_keeps_the_last_dictations_warning_but_a_dictation_clears_it(self):
        voice, tap = self._tapper()
        voice.warning = "Near-silent audio from LABLABLA"

        tap(at=100.0, held=0.1)
        self.assertEqual(voice.warning, "Near-silent audio from LABLABLA")

        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        self.assertEqual(voice.warning, "")

    def test_custom_config_keeps_existing_parent_permissions(self):
        parent = Path(self.tempdir.name) / "shared"
        parent.mkdir(mode=0o755)
        path = parent / "v2t.toml"

        config.write_config("[cleanup]\nenabled = false\n", path)

        self.assertEqual(stat.S_IMODE(parent.stat().st_mode), 0o755)
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_second_instance_lock_is_rejected(self):
        first = config.acquire_instance_lock()
        self.addCleanup(first.close)

        with self.assertRaises(BlockingIOError):
            config.acquire_instance_lock()

    def test_stale_status_cannot_reuse_an_unrelated_live_pid(self):
        config.ensure_dirs()
        config.write_status({"pid": os.getpid(), "state": "idle"})

        self.assertIsNone(config.read_status())
        self.assertFalse((config.run_dir() / "status.json").exists())

    def test_missing_optional_stt_is_rendered_as_not_available(self):
        samples = [("short", Path("short.wav"), 1.0)]
        with mock.patch.object(backends, "make_stt", side_effect=SystemExit("missing")):
            results = bench.bench_stt(["whisper:model"], samples, repeat=1)

        table = bench.md_stt_table(results, samples)

        self.assertIsNone(results["whisper:model"])
        self.assertIn("| load (cold) | n/a |", table)
        self.assertIn("| load (warm) | n/a |", table)
        self.assertIn("| peak memory | n/a |", table)
        self.assertIn("| short (1.0s) | n/a |", table)

    def test_bench_records_machine_hardware_cold_warm_load_and_peak_memory(self):
        info = {"chip": "Apple M1 Pro", "cores": 8, "memory_gb": 16, "os": "macOS 26.0", "arch": "arm64"}
        start_state = {"chip": "Apple M1 Pro", "cores": 8, "memory_gb": 16, "load5": 2.4, "mem_free_pct": 68, "disk_free_gb": 42.5}
        end_state = {**start_state, "load5": 3.1}

        live = bench.machine_info()
        self.assertTrue(live["chip"])
        self.assertGreater(live["cores"], 0)
        if sys.platform == "darwin":
            self.assertGreater(live["memory_gb"], 0)
            self.assertEqual(bench.host_label(info), "Apple-M1-Pro-16GB")
        self.assertEqual(bench.format_machine(info), "Apple M1 Pro · 8 cores · 16 GB")

        samples = [("short", Path("short.wav"), 2.0)]
        fake_stt = mock.Mock(transcribe=mock.Mock(return_value="hi"))
        fake_clean = mock.Mock(cleanup=mock.Mock(return_value=("Hi.", 0.05, 0.12)))
        with (
            mock.patch.object(backends, "make_stt", return_value=fake_stt),
            mock.patch.object(backends, "make_cleanup", return_value=fake_clean),
            mock.patch.object(bench, "peak_memory_gb", return_value=1.23),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            stt_res = bench.bench_stt(["parakeet-coreml:m"], samples, repeat=1)
            clean_res = bench.bench_cleanup(["mlx:m"], ["raw"], 1, "")

        self.assertEqual(stt_res["parakeet-coreml:m"]["peak_mem_gb"], 1.23)
        self.assertIsNone(stt_res["parakeet-coreml:m"]["load_cold"])
        self.assertIsNotNone(stt_res["parakeet-coreml:m"]["load_warm"])
        self.assertEqual(clean_res["mlx:m"]["peak_mem_gb"], 1.23)
        self.assertIsNotNone(clean_res["mlx:m"]["load_cold"])
        self.assertIsNotNone(clean_res["mlx:m"]["load_warm"])

        stt_md = bench.md_stt_table(stt_res, samples)
        clean_md = bench.md_cleanup_table(clean_res, ["raw"])
        self.assertIn("| load (cold) | n/a |", stt_md)
        self.assertIn("| peak memory | 1.23 GB |", stt_md)
        self.assertIn("| peak memory | 1.23 GB |", clean_md)

        out_path = Path(self.tempdir.name) / "bench.md"
        bench.write_results(stt_md + "\n\n" + clean_md, out_path, machine=info, start_state=start_state, end_state=end_state)
        written = out_path.read_text()
        self.assertIn("# v2t benchmark — Apple M1 Pro · 8 cores · 16 GB —", written)
        self.assertIn("- **Machine:** Apple M1 Pro · 8 cores · 16 GB · macOS 26.0 · arm64", written)
        self.assertIn("- **Start state:** load5 2.4 · memory free 68% · disk free 42.5 GB", written)
        self.assertIn("- **End state:** load5 3.1 · memory free 68% · disk free 42.5 GB", written)

    def test_cold_coreml_probe_isolates_cache_and_failed_probe_does_not_substitute_warm(self):
        from v2t import coreml

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            external = root / "outside.bin"
            external.write_bytes(b"weights")
            os.utime(external, (1_000_000, 1_000_000))
            model_dir = root / "model"
            model_dir.mkdir()
            (model_dir / "rel.bin").symlink_to("../outside.bin")
            captured: dict = {}

            def fake_run(cmd, *, env=None, **_kwargs):
                captured["env"] = env
                captured["src"] = cmd[-2]
                Path(cmd[-1]).write_text(json.dumps({"load_cold": 13.7}))
                return subprocess.CompletedProcess(cmd, 0, "", "")

            with (
                mock.patch.object(bench.platform, "system", return_value="Darwin"),
                mock.patch.object(coreml, "missing_files", return_value=[]),
                mock.patch.object(bench.subprocess, "run", side_effect=fake_run),
            ):
                cold = bench.cold_coreml_load_s(str(model_dir))

            self.assertEqual(cold, 13.7)
            self.assertEqual(captured["src"], str(model_dir))
            self.assertNotEqual(captured["env"]["HOME"], os.environ.get("HOME"))
            self.assertEqual(captured["env"]["CFFIXED_USER_HOME"], captured["env"]["HOME"])
            self.assertTrue(captured["env"]["TMPDIR"])
            self.assertEqual(int(external.stat().st_mtime), 1_000_000)

        samples = [("short", Path("short.wav"), 2.0)]
        fake_stt = mock.Mock(transcribe=mock.Mock(return_value="hi"))
        with (
            mock.patch.object(bench, "cold_coreml_load_s", return_value=None),
            mock.patch.object(backends, "make_stt", return_value=fake_stt),
            mock.patch.object(bench, "peak_memory_gb", return_value=0.14),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            res = bench.bench_stt(["parakeet-coreml:m"], samples, repeat=1, cold_coreml=True)
        self.assertIsNone(res["parakeet-coreml:m"]["load_cold"])
        self.assertIn("| load (cold) | n/a |", bench.md_stt_table(res, samples))

    def test_warm_load_initializers_load_whisper_weights_and_ollama_server(self):
        fake_whisper = backends.WhisperSTT.__new__(backends.WhisperSTT)
        fake_whisper.model_path = "/tmp/fake-whisper"
        get_model = mock.Mock()
        fake_mlx_core = types.SimpleNamespace(float16="f16")
        fake_mlx = types.SimpleNamespace(core=fake_mlx_core)
        fake_transcribe = types.SimpleNamespace(ModelHolder=types.SimpleNamespace(get_model=get_model))
        with mock.patch.dict(
            sys.modules,
            {"mlx": fake_mlx, "mlx.core": fake_mlx_core, "mlx_whisper.transcribe": fake_transcribe},
        ):
            bench._init_stt_model(fake_whisper)
        get_model.assert_called_once_with("/tmp/fake-whisper", "f16")

        fake_ollama = backends.OllamaCleanup("qwen3:4b", url="http://127.0.0.1:11434")
        seen_req = {}

        class FakeResp:
            def __enter__(self):
                return self

            def __exit__(self, *_a):
                return False

            def read(self):
                return b'{"done": true}'

        def fake_urlopen(req, timeout=0):
            seen_req["url"] = req.full_url
            seen_req["body"] = json.loads(req.data.decode())
            return FakeResp()

        with mock.patch.object(bench.urllib.request, "urlopen", side_effect=fake_urlopen):
            bench._init_cleanup_model(fake_ollama, "http://127.0.0.1:11434")
        self.assertEqual(seen_req["url"], "http://127.0.0.1:11434/api/generate")
        self.assertEqual(
            seen_req["body"],
            {
                "model": "qwen3:4b",
                "prompt": "",
                "stream": False,
                "options": {"num_ctx": backends.OLLAMA_NUM_CTX},
            },
        )

        # Ollama memory is scoped to the exact requested model on that server (/api/ps),
        # so another concurrently resident Ollama model never contaminates the reading,
        # and missing/unattributed models return None (never Python client memory).
        ps_models = [
            {"name": "qwen3:8b", "size": 5_000_000_000},
            {"name": "qwen3:latest", "size": 2_400_000_000},
            {"name": "qwen3:1.7b", "size": 1_850_000_000},
        ]
        with (
            mock.patch.object(bench, "_ollama_ps_models", return_value=ps_models),
            mock.patch.object(bench, "process_memory_gb", return_value=(0.05, 0.09)),
        ):
            self.assertEqual(
                bench.peak_memory_gb(
                    uses_mlx=False,
                    engine="ollama",
                    url="http://localhost:11434",
                    model_id="qwen3:1.7b",
                ),
                1.85,
            )
            # Untagged model resolves to :latest, never matching qwen3:8b listed earlier
            self.assertEqual(
                bench.peak_memory_gb(
                    uses_mlx=False,
                    engine="ollama",
                    url="http://localhost:11434",
                    model_id="qwen3",
                ),
                2.4,
            )
            self.assertIsNone(
                bench.peak_memory_gb(
                    uses_mlx=False,
                    engine="ollama",
                    url="http://localhost:11434",
                    model_id="other",
                )
            )
            self.assertIsNone(
                bench.peak_memory_gb(
                    uses_mlx=False,
                    engine="ollama",
                    url="http://localhost:11434",
                    model_id=None,
                )
            )
        with (
            mock.patch.object(bench, "_ollama_ps_models", return_value=None),
            mock.patch.object(bench, "process_memory_gb", return_value=(0.05, 0.09)),
        ):
            self.assertIsNone(
                bench.peak_memory_gb(
                    uses_mlx=False,
                    engine="ollama",
                    url="http://127.0.0.1:11434",
                    model_id="qwen3:1.7b",
                )
            )

        # MLXWhisper.close() delegates to WhisperSTT.close() so weights are freed before warm probes.
        from utils.asr_grid import grid

        wrapper = object.__new__(grid.MLXWhisper)
        wrapper.stt = mock.Mock()
        wrapper.close()
        wrapper.stt.close.assert_called_once_with()

        # _release_memory() empties PyTorch's MPS cache when torch is loaded and MPS is available.
        fake_torch = mock.Mock()
        fake_torch.backends.mps.is_available.return_value = True
        with mock.patch.dict(sys.modules, {"torch": fake_torch}):
            bench._release_memory()
        fake_torch.mps.synchronize.assert_called_once_with()
        fake_torch.mps.empty_cache.assert_called_once_with()

        # Subprocess probe env includes repo root on PYTHONPATH for out-of-checkout launches.
        env = bench._probe_env()
        self.assertEqual(env["PYTHONPATH"].split(os.pathsep)[0], bench._REPO_ROOT)

    def test_grid_run_records_machine_load_and_peak_memory_in_sidecar_and_report(self):
        from utils.asr_grid import grid

        class FakeCoreML:
            uses_mlx = False

            def __init__(self, repo, mode):
                pass

            def run(self, clip):
                return {"offline": "hello world", "offline_s": 0.2}

        fake_info = {"chip": "Apple M1 Pro", "cores": 8, "memory_gb": 16, "os": "macOS 26.0", "arch": "arm64"}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "sets").mkdir()
            (root / "results").mkdir()
            clip = {"id": "c1", "text": "hello world", "lang": "en", "duration_s": 5.0, "path": "x.wav"}
            (root / "sets" / "fixture.jsonl").write_text(json.dumps(clip) + "\n")
            words = lambda text, lang: (text or "").lower().split()  # noqa: E731
            errors = lambda ref, hyp, lang="en": 0 if ref == hyp else 1  # noqa: E731
            with (
                mock.patch.object(grid, "GRID", root),
                mock.patch.object(grid, "SETS", root / "sets"),
                mock.patch.object(grid, "RESULTS", root / "results"),
                mock.patch.object(grid, "normalise", words),
                mock.patch.object(grid, "edits", errors),
                mock.patch.dict(grid.RUNTIMES, {"parakeet-coreml": FakeCoreML}),
                mock.patch.object(grid, "_coreml_model_folder", return_value=root / "model"),
                mock.patch.object(bench, "machine_info", return_value=fake_info),
                mock.patch.object(bench, "process_memory_gb", return_value=(0.12, 0.34)),
                mock.patch.object(bench, "cold_coreml_load_s", return_value=14.2),
                mock.patch.object(grid, "_measure_warm_load", return_value=None),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                grid.run("parakeet-v3-coreml", "fixture", limit=None, cold_load=True)
                # Sidecar .runs.jsonl must not confuse incomplete_cells or score_set
                self.assertEqual(grid.incomplete_cells("fixture"), {})
                scored = grid.score_set("fixture")
                grid.report()

            runs = grid.read_jsonl(root / "results" / "fixture" / "parakeet-v3-coreml.runs.jsonl")
            self.assertEqual(len(runs), 1)
            self.assertEqual(runs[0]["machine"], fake_info)
            self.assertEqual(runs[0]["start"]["chip"], "Apple M1 Pro")
            self.assertEqual(runs[0]["start"]["cores"], 8)
            self.assertEqual(runs[0]["start"]["memory_gb"], 16)
            self.assertEqual(runs[0]["load_cold_s"], 14.2)
            # Initial constructor duration is never mislabelled as load_warm_s
            self.assertIsNone(runs[0]["load_warm_s"])
            self.assertEqual(runs[0]["peak_mem_gb"], 0.34)
            self.assertEqual(runs[0]["process_peak_mem_gb"], 0.34)

            # Per-clip row records scoped current footprint (0.12), not lifetime high-water mark (0.34)
            clip_rows = grid.read_jsonl(root / "results" / "fixture" / "parakeet-v3-coreml.jsonl")
            self.assertEqual(clip_rows[0]["peak_mem_gb"], 0.12)

            self.assertEqual(len(scored), 1)
            # Summary peak keeps the recorded physical-footprint run peak (0.34), never discarding it to 0.12
            self.assertEqual(scored[0]["peak_gb"], 0.34)
            self.assertEqual(scored[0]["load_cold_s"], 14.2)
            self.assertIsNone(scored[0]["load_warm_s"])
            self.assertEqual(scored[0]["machine"], "Apple M1 Pro · 8 cores · 16 GB")

            report_text = next(root.glob("*-report.md")).read_text()
            self.assertIn("Apple M1 Pro · 8 cores · 16 GB", report_text)
            self.assertIn("14.2s / –", report_text)
            self.assertIn("0.34 GB", report_text)

        # Grid warm-load probe is valid Python, and Bark Core ML resolves to grid-models.
        compile(grid._GRID_WARM_LOAD_PROBE, "<grid-warm-probe>", "exec")
        bark_repo = "ConwayResearch/Underdog-Bark-3.0-Pro"
        expected_bark_dir = grid.EVAL / "grid-models" / "underdog-bark-3.0-pro-coreml"
        self.assertEqual(grid._coreml_model_folder(bark_repo), expected_bark_dir)
        with mock.patch.object(bench, "_measure_fresh_warm_load_stt", return_value=0.77) as warm_stt:
            self.assertEqual(grid._measure_warm_load("parakeet-coreml", bark_repo, "offline"), 0.77)
        warm_stt.assert_called_once_with(f"parakeet-coreml:{expected_bark_dir}")

        # FluidAudio (external child process): chunked retains helper peak_mem_gb,
        # and measured_engine never substitutes the Python parent footprint when absent.
        class FakeExternal:
            uses_mlx = False
            external_memory = True

            def __init__(self, peaks):
                self._peaks = iter(peaks)
                self.last_peak_mem_gb = None

            def decode(self, _audio):
                self.last_peak_mem_gb = next(self._peaks)
                return "piece"

        audio = np.zeros(grid.SAMPLE_RATE * (grid.CHUNK_S + grid.CHUNK_SEARCH_S + 2), dtype=np.float32)
        with mock.patch.object(bench, "process_memory_gb", return_value=(0.05, 0.08)):
            ext_with = FakeExternal([1.15, 1.42])
            with_peaks = grid.measured_engine(ext_with, lambda: grid.chunked(ext_with, audio))
            self.assertEqual(with_peaks["pieces"], 2)
            self.assertEqual(with_peaks["peak_mem_gb"], 1.42)
            ext_none = FakeExternal([None, None])
            no_peaks = grid.measured_engine(ext_none, lambda: grid.chunked(ext_none, audio))
            self.assertEqual(no_peaks["pieces"], 2)
            self.assertNotIn("peak_mem_gb", no_peaks)

    def test_bench_ollama_cold_load_verifies_unloaded_server_state_or_reports_none(self):
        from v2t import backends, bench

        fake_ollama = backends.OllamaCleanup(model="qwen3:1.7b", url="http://localhost:11434")

        # 1) Resident model successfully unloaded (`keep_alive: 0` + `/api/ps` confirms absent) -> numeric load_cold
        with (
            mock.patch.object(backends, "make_cleanup", return_value=fake_ollama),
            mock.patch.object(bench, "_ollama_model_resident", side_effect=[True, False]),
            mock.patch.object(bench.urllib.request, "urlopen") as mock_open,
            mock.patch.object(bench, "_init_cleanup_model"),
            mock.patch.object(fake_ollama, "cleanup", return_value=("clean", 0.05, 0.1)),
            mock.patch.object(bench, "peak_memory_gb", return_value=2.1),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            mock_open.return_value.__enter__.return_value.read.return_value = b"{}"
            row = bench._bench_one_cleanup("ollama:qwen3:1.7b", ["hi there"], 1, "http://localhost:11434")
        self.assertIsNotNone(row)
        self.assertIsNotNone(row["load_cold"])
        self.assertGreaterEqual(row["load_cold"], 0.0)
        sent_req = mock_open.call_args.args[0]
        self.assertEqual(json.loads(sent_req.data.decode())["keep_alive"], 0)

        # 2) Resident model cannot be verified cold -> load_cold is None (never mislabels warm hit as cold)
        with (
            mock.patch.object(backends, "make_cleanup", return_value=fake_ollama),
            mock.patch.object(bench, "_ensure_ollama_cold", return_value=False),
            mock.patch.object(bench, "_init_cleanup_model"),
            mock.patch.object(fake_ollama, "cleanup", return_value=("clean", 0.05, 0.1)),
            mock.patch.object(bench, "peak_memory_gb", return_value=2.1),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            row_warm = bench._bench_one_cleanup("ollama:qwen3:1.7b", ["hi there"], 1, "http://localhost:11434")
        self.assertIsNotNone(row_warm)
        self.assertIsNone(row_warm["load_cold"])

    def test_cleanup_eval_writers_include_machine_load_and_peak_memory(self):
        from utils.asr_grid import cleanup_bench
        from utils.cleanup_speed import bench_cleanup, bench_streaming

        fake_info = {"chip": "Apple M1 Pro", "cores": 8, "memory_gb": 16, "os": "macOS 26.0", "arch": "arm64"}
        with mock.patch.object(bench, "machine_info", return_value=fake_info):
            m = cleanup_bench._machine()
        self.assertEqual((m["chip"], m["cores"], m["memory_gb"]), ("Apple M1 Pro", 8, 16))
        self.assertEqual(
            cleanup_bench._machine_cell([{"machine": fake_info}]),
            "Apple M1 Pro · 8 cores · 16 GB",
        )
        self.assertEqual(
            cleanup_bench._load_cell([{"load_cold_s": 3.4, "load_warm_s": 1.2}]),
            "3.4s / 1.2s",
        )
        # Explicit null load_cold_s (e.g. unverified Ollama server state) must never fall back to loaded.load_s
        self.assertEqual(
            cleanup_bench._load_cell(
                [{"load_cold_s": None, "load_warm_s": 0.9, "loaded": {"load_s": 0.4, "load_cold_s": None}}]
            ),
            "– / 0.9s",
        )
        self.assertEqual(
            cleanup_bench._load_cell(
                [{"load_cold_s": None, "load_warm_s": None, "loaded": {"load_s": 0.4, "load_cold_s": None}}]
            ),
            "–",
        )
        # Legacy records without load_cold_s display their init duration separately, not as cold
        self.assertEqual(
            cleanup_bench._load_cell([{"loaded": {"load_s": 2.3}}]),
            "2.3s (init)",
        )
        # Remote Ollama run with no local runner measurement renders as unavailable, never 0.0 GB.
        self.assertEqual(
            cleanup_bench._memory_cell([{"engine": "ollama", "loaded": {}, "after": {}}]),
            "–",
        )
        self.assertEqual(
            cleanup_bench._memory_cell([
                {"engine": "ollama", "loaded": {"ollama_runner_mb": 2048}, "after": {"ollama_runner_mb": 2560}}
            ]),
            "2.0 / 2.5 GB (Ollama runner)",
        )

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            row = {
                "config": {
                    "model": "qwen",
                    "mode": "casual",
                    "n_terms": 5,
                    "machine": fake_info,
                    "load_cold_s": 2.5,
                    "load_warm_s": 1.1,
                    "peak_mem_gb": 1.85,
                },
                "baseline_chunks": 1,
                "prefix_same": True,
                "lookup_same": True,
                "baseline_s": 1.0,
                "baseline_last_chunk_s": 1.0,
                "prefix_s": 0.5,
                "prefix_last_chunk_s": 0.5,
                "lookup_s": 0.3,
                "lookup_last_chunk_s": 0.3,
            }
            with mock.patch.object(bench_cleanup, "OUT", root), contextlib.redirect_stdout(io.StringIO()):
                bench_cleanup.report([row])
            text = next(root.glob("*-report.md")).read_text()
            self.assertIn("Apple M1 Pro · 8 cores · 16 GB", text)
            self.assertIn("2.50s / 1.10s", text)
            self.assertIn("1.85 GB", text)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            srow = {
                "id": 1, "audio_s": 40.0, "words": 100, "pieces": 3,
                "batch_s": 1.2, "batch_chunks": 2,
                "stream_during_s": 0.8, "stream_after_s": 0.4, "stream_total_s": 1.2,
                "stream_chunks": 2, "early_words": 70, "identical": True,
                "similarity": 1.0, "load": 3.0, "machine": fake_info,
            }
            with mock.patch.object(bench_streaming, "OUT", root), contextlib.redirect_stdout(io.StringIO()):
                bench_streaming.report([srow], "qwen", machine=fake_info, load_cold_s=3.1, load_warm_s=1.4, peak_mem_gb=2.1)
            stext = next(root.glob("*-report.md")).read_text()
            self.assertIn("Apple M1 Pro · 8 cores · 16 GB", stext)
            self.assertIn("3.10s / 1.40s", stext)
            self.assertIn("2.10 GB", stext)

    def test_setup_recommends_the_real_parakeet_install(self):
        output = io.StringIO()
        with (
            mock.patch("builtins.input", side_effect=["", "n"]),
            contextlib.redirect_stdout(output),
        ):
            cli.cmd_setup([])

        self.assertIn("uv tool install --python 3.13 --compile-bytecode voice2text", output.getvalue())
        self.assertNotIn("voice2text[parakeet]", output.getvalue())
        self.assertEqual(stat.S_IMODE(config.config_path().stat().st_mode), 0o600)

    def test_config_set_without_a_file_starts_from_the_template_and_changes_one_line(self):
        config.set_value("cleanup.mode", "strict")

        written = config.config_path().read_text().splitlines()
        template = config.DEFAULT_TOML.splitlines()
        changed = [(old, new) for old, new in zip(template, written) if old != new]
        self.assertEqual(len(written), len(template))
        self.assertEqual(changed, [(
            'mode = "casual"        # casual (punctuation + fillers only, default) | strict (restructures)',
            'mode = "strict"        # casual (punctuation + fillers only, default) | strict (restructures)',
        )])
        self.assertEqual(stat.S_IMODE(config.config_path().stat().st_mode), 0o600)

    def test_config_set_adds_a_missing_key_to_its_section_and_a_missing_section_at_the_end(self):
        config.write_config('[cleanup]\nenabled = true\n\n[hotkey]\nkey = "fn"\n')

        config.set_value("cleanup.mode", "strict")
        config.set_value("behavior.keep_last_audio", "false")

        self.assertEqual(
            config.config_path().read_text(),
            '[cleanup]\nenabled = true\nmode = "strict"\n\n[hotkey]\nkey = "fn"\n\n'
            "[behavior]\nkeep_last_audio = false\n",
        )

    def test_config_set_parses_booleans_and_integers(self):
        config.set_value("transcription.live_transcript", "true")
        config.set_value("audio.sample_rate", "48000")

        self.assertEqual(
            {k: v for k, v in config.settings().items() if k in ("transcription.live_transcript", "audio.sample_rate")},
            {"transcription.live_transcript": True, "audio.sample_rate": 48000},
        )

    def test_config_set_refuses_bad_values_and_leaves_the_file_alone(self):
        config.write_config('[hotkey]\nkey = "fn"\n')
        for setting, value, message in (
            ("hotkey.key", "bogus", "invalid hotkey 'bogus'"),
            ("cleanup.enabled", "yes", "cleanup.enabled must be true or false"),
            ("audio.sample_rate", "fast", "audio.sample_rate must be an integer"),
            ("nope.key", "1", "unknown setting 'nope.key'"),
        ):
            with self.subTest(setting=setting), self.assertRaises(SystemExit) as refused:
                config.set_value(setting, value)
            self.assertIn(message, str(refused.exception))
        self.assertEqual(config.config_path().read_text(), '[hotkey]\nkey = "fn"\n')

    def test_config_set_finds_quoted_sections_and_keys(self):
        config.write_config('["cleanup"]\n\'enabled\' = true  # on\n"model" = \'my model # v1\'  # local\n')

        config.set_value("cleanup.enabled", "false")
        config.set_value("cleanup.model", "qwen")

        self.assertEqual(
            config.config_path().read_text(),
            '["cleanup"]\n\'enabled\' = false  # on\n"model" = "qwen"  # local\n',
        )

    def test_config_set_refuses_layouts_it_cannot_edit_and_leaves_the_file_alone(self):
        for text in ('cleanup.mode = "casual"\n', '[cleanup]\nmodel = """multi\nline"""\n'):
            config.write_config(text)
            setting = "cleanup.mode" if text.startswith("cleanup.") else "cleanup.model"
            with self.subTest(text=text), self.assertRaises(SystemExit) as refused:
                config.set_value(setting, "strict")
            self.assertIn(f"could not write {setting}", str(refused.exception))
            self.assertEqual(config.config_path().read_text(), text)

    def test_config_set_writes_any_unicode_path(self):
        config.set_value("transcription.model", "/models/whisper-🎙️-ünï")

        self.assertEqual(config.settings()["transcription.model"], "/models/whisper-🎙️-ünï")

    def test_config_setters_take_turns_so_neither_change_is_lost(self):
        config.write_config('[cleanup]\nmode = "casual"\n\n[hotkey]\nkey = "fn"\n')
        first_read, release = threading.Event(), threading.Event()
        real_set_line = config._set_line

        def slow_first_writer(text, section, key, literal):
            if section == "cleanup":  # the first setter has read the file; hold it there
                first_read.set()
                release.wait(2)
            return real_set_line(text, section, key, literal)

        with mock.patch.object(config, "_set_line", side_effect=slow_first_writer):
            first = threading.Thread(target=config.set_value, args=("cleanup.mode", "strict"))
            first.start()
            first_read.wait(2)
            second = threading.Thread(target=config.set_value, args=("hotkey.key", "cmd_r"))
            second.start()
            second.join(0.3)  # without the lock it reads the old file and finishes here
            release.set()
            first.join(2)
            second.join(2)

        self.assertEqual(
            {k: v for k, v in config.settings().items() if k in ("cleanup.mode", "hotkey.key")},
            {"cleanup.mode": "strict", "hotkey.key": "cmd_r"},
        )

    def test_config_set_writes_through_a_symlinked_config(self):
        target = Path(self.tempdir.name) / "dotfiles-config.toml"
        target.write_text('[hotkey]\nkey = "fn"\n')
        config.config_path().symlink_to(target)

        config.set_value("hotkey.key", "cmd_r")

        self.assertTrue(config.config_path().is_symlink())
        self.assertEqual(target.read_text(), '[hotkey]\nkey = "cmd_r"\n')

    def test_config_json_prints_paths_and_every_setting_after_a_set(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output), mock.patch.object(
            models, "pickers", return_value={"transcription": [], "cleanup": []}
        ):
            code = cli.cmd_config(["set", "hotkey.key", "alt_r", "--json"])

        self.assertEqual(code, 0)
        self.assertEqual(json.loads(output.getvalue()), {
            "home": self.tempdir.name,
            "config": str(config.config_path()),
            "models": {"transcription": [], "cleanup": []},
            "processing": config.processing_metadata(),
            "settings": {
                "transcription.backend": "parakeet-coreml", "transcription.model": "",
                "transcription.favour_dictionary": True, "transcription.live_transcript": False,
                "transcription.preview": "backend", "transcription.preview_language": "auto",
                "cleanup.enabled": True, "cleanup.engine": "mlx", "cleanup.model": "",
                "cleanup.mode": "casual", "cleanup.per_app": True, "cleanup.apps": {},
                "hotkey.key": "alt_r", "audio.sample_rate": 16000, "audio.device": "",
                "behavior.pause_music": False, "behavior.save_history": True,
                "behavior.keep_last_audio": True, "behavior.keep_audio_count": 10,
                "ollama.url": "http://localhost:11434",
                "wake.enabled": False, "wake.phrase": "dictate", "wake.silence_s": 3,
            },
        })

    def test_per_app_processing_mode_defaults_and_overrides(self):
        cfg = config.Config(cleanup_enabled=True, cleanup_per_app=True)
        for app_name, bundle_id in (
            ("Terminal", "com.apple.Terminal"),
            ("iTerm2", "com.googlecode.iterm2"),
            ("Ghostty", "com.mitchellh.ghostty"),
            ("Warp", "dev.warp.Warp-Stable"),
            ("WezTerm", "com.github.wez.wezterm"),
            ("kitty", "net.kovidgoyal.kitty"),
            ("Alacritty", "org.alacritty"),
            ("Visual Studio Code", "com.microsoft.VSCode"),
            ("Cursor", "com.todesktop.230313mzl4w4u92"),
            ("Zed", "dev.zed.Zed"),
            ("Claude", "com.anthropic.claudefordesktop"),
            ("Codex", "com.openai.codex"),
            ("fluide", "com.thenewcomputer.fluide"),
        ):
            with self.subTest(app=app_name):
                self.assertEqual(
                    config.processing_mode_for_app(cfg, app_name=app_name),
                    ("none", "default-app"),
                )
                self.assertEqual(
                    config.processing_mode_for_app(cfg, bundle_id=bundle_id),
                    ("none", "default-app"),
                )

        for prose_app, bundle_id in (
            ("Slack", "com.tinyspeck.slackmacgap"),
            ("Mail", "com.apple.mail"),
            ("Safari", "com.apple.Safari"),
            ("Messages", "com.apple.MobileSMS"),
        ):
            with self.subTest(app=prose_app):
                self.assertEqual(
                    config.processing_mode_for_app(cfg, app_name=prose_app, bundle_id=bundle_id),
                    ("cleanup", "global"),
                )

        # User overrides take precedence (bundle ID beats display name when both set).
        cfg_override = config.Config(
            cleanup_enabled=True,
            cleanup_per_app=True,
            app_modes={
                "Ghostty": "cleanup",
                "Slack": "none",
                "com.mitchellh.ghostty": "none",
            },
        )
        self.assertEqual(
            config.processing_mode_for_app(cfg_override, app_name="Ghostty"),
            ("cleanup", "override"),
        )
        self.assertEqual(
            config.processing_mode_for_app(
                cfg_override, app_name="Ghostty", bundle_id="com.mitchellh.ghostty"
            ),
            ("none", "override"),
        )
        self.assertEqual(
            config.processing_mode_for_app(cfg_override, app_name="Slack"),
            ("none", "override"),
        )

        # Turning per-app off falls back to global cleanup everywhere; turning global cleanup off yields none.
        self.assertEqual(
            config.processing_mode_for_app(
                config.Config(cleanup_enabled=True, cleanup_per_app=False),
                app_name="Ghostty",
            ),
            ("cleanup", "global"),
        )
        self.assertEqual(
            config.processing_mode_for_app(
                config.Config(cleanup_enabled=False, app_modes={"Slack": "cleanup"}),
                app_name="Slack",
            ),
            ("none", "off"),
        )

    def test_config_set_and_reset_per_app_modes_round_trips_toml(self):
        config.write_config('[cleanup]\nenabled = true  # keep comment\nper_app = true\n')

        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(
                cli.cmd_config(["set", "cleanup.apps.Ghostty", "cleanup"]), 0
            )
            self.assertEqual(
                cli.cmd_config(["set", "cleanup.apps.Visual Studio Code", "cleanup"]), 0
            )
            self.assertEqual(
                cli.cmd_config(["set", "cleanup.apps.com.apple.Terminal", "cleanup"]), 0
            )
            self.assertEqual(
                cli.cmd_config(["set", "cleanup.apps.Slack", "none"]), 0
            )

        loaded = config.load()
        self.assertEqual(
            loaded.app_modes,
            {
                "Ghostty": "cleanup",
                "Visual Studio Code": "cleanup",
                "com.apple.Terminal": "cleanup",
                "Slack": "none",
            },
        )
        self.assertIn("# keep comment", config.config_path().read_text())

        # Case-insensitive update replaces rather than duplicating.
        config.set_value("cleanup.apps.ghostty", "none")
        loaded = config.load()
        self.assertEqual(
            [k for k in loaded.app_modes if k.lower() == "ghostty"], ["ghostty"]
        )
        self.assertEqual(loaded.app_modes["ghostty"], "none")

        # Setting to `default` deletes the override cleanly.
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(
                cli.cmd_config(["set", "cleanup.apps.Ghostty", "default"]), 0
            )
        self.assertIn("cleanup.apps.Ghostty = default", out.getvalue())
        self.assertNotIn("ghostty", {k.lower() for k in config.load().app_modes})

        # Invalid mode refused without altering config.toml.
        before = config.config_path().read_text()
        with self.assertRaises(SystemExit) as refused:
            config.set_value("cleanup.apps.Slack", "magic")
        self.assertIn("invalid processing mode", str(refused.exception))
        self.assertEqual(config.config_path().read_text(), before)

        # Bracketed comments on table headers (`[cleanup] # See [cleanup.apps]`) are
        # parsed cleanly and preserved verbatim.
        config.write_config('[cleanup] # See [cleanup.apps]\nmode = "casual"\n')
        config.set_value("cleanup.mode", "strict")
        self.assertEqual(
            config.config_path().read_text(),
            '[cleanup] # See [cleanup.apps]\nmode = "strict"\n',
        )

        # Quoted dotted table headers, [[array]] headers, and multiline string literals
        # containing key-like text are preserved untouched when editing [cleanup].
        config.write_config(
            '[cleanup]\nmode = "casual"\nnotes = \'\'\'\nmode = "strict"\n\'\'\'\n\n'
            '["profile.name"]\nmode = "strict"\n\n[[extra]]\nmode = "keep"\n'
        )
        config.set_value("cleanup.mode", "strict")
        doc = tomllib.loads(config.config_path().read_text())
        self.assertEqual(doc["cleanup"]["mode"], "strict")
        self.assertEqual(doc["cleanup"]["notes"], 'mode = "strict"\n')
        self.assertEqual(doc["profile.name"]["mode"], "strict")
        self.assertEqual(doc["extra"][0]["mode"], "keep")

        # Repairing an already-invalid config value via `v2t config set` succeeds
        # (both standard keys and `[cleanup.apps]` entries), while unrelated writes still reject it.
        config.write_config('[cleanup]\nmode = "stricts"\n')
        config.set_value("cleanup.mode", "strict")
        self.assertEqual(config.load().mode, "strict")

        config.write_config('[cleanup]\nenabled = true\n\n[cleanup.apps]\nSlack = "bogus"\n')
        with self.assertRaises(SystemExit):
            config.set_value("hotkey.key", "cmd_r")
        config.set_value("cleanup.apps.Slack", "none")
        self.assertEqual(config.load().app_modes, {"Slack": "none"})

        config.write_config('[cleanup]\nenabled = true\n\n[cleanup.apps]\nSlack = "bogus"\n')
        config.set_value("cleanup.apps.Slack", "default")
        self.assertEqual(config.load().app_modes, {})

    def test_dictation_applies_frontmost_app_processing_mode_and_skips_early_cleanup_in_terminals(self):
        config.ensure_dirs()
        speech = np.full((16000, 1), 0.1, dtype=np.float32)

        def run_whole_file(voice, frontmost):
            pasted: list[str] = []
            with (
                mock.patch.object(app, "_frontmost_app", return_value=frontmost),
                mock.patch.object(voice, "paste_to_cursor", side_effect=pasted.append),
                mock.patch.object(voice, "_open_stream", side_effect=lambda *_: setattr(voice, "recording", True) or (0.0, 0.0, 0.0)),
                mock.patch.object(voice, "_close_stream"),
                mock.patch.object(voice, "_devices_current", return_value=True),
                mock.patch.object(voice, "_nominal_rate_changed", return_value=False),
            ):
                voice._open_microphone(show=True, resume=None)
                voice.frames.append(speech)
                voice.stop_recording()
                voice.process_next(timeout=0)
            return pasted

        voice = app.VoiceToText(config.Config(cleanup_enabled=True, cleanup_per_app=True))
        voice.stt = mock.Mock(streaming=False, transcribe=mock.Mock(return_value="um run C L I tests"))
        voice.cleaner = mock.Mock(
            model_id="qwen-test",
            cleanup=mock.Mock(return_value=("Run CLI tests.", 0.01, 0.05)),
            prefetch=mock.Mock(),
        )
        config.write_dictionary([], [("tests", "checks")])

        # 1) Terminal default -> mode `none`: no cleanup, no prefetch, acronyms + replacements still run.
        pasted = run_whole_file(voice, ("Ghostty", "com.mitchellh.ghostty"))
        self.assertEqual(pasted, ["um run CLI checks"])
        voice.cleaner.cleanup.assert_not_called()
        voice.cleaner.prefetch.assert_not_called()

        # 2) Messaging app -> mode `cleanup`: prefetch + cleanup both run.
        pasted = run_whole_file(voice, ("Slack", "com.tinyspeck.slackmacgap"))
        self.assertEqual(pasted, ["Run CLI checks."])
        voice.cleaner.cleanup.assert_called_once()
        voice.cleaner.prefetch.assert_called_once()

        # History records the target app and resolved processing mode.
        rows = config.read_history()
        self.assertEqual(rows[-2]["app"], "Ghostty")
        self.assertEqual(rows[-2]["processing_mode"], "none")
        self.assertNotIn("cleanup_engine", rows[-2])
        self.assertEqual(rows[-1]["app"], "Slack")
        self.assertEqual(rows[-1]["processing_mode"], "cleanup")
        self.assertEqual(rows[-1]["cleanup_engine"], "mlx")

        # 3) Live config reload of [cleanup.apps] applies in place with no model reload.
        config.set_values([("cleanup.apps.Ghostty", "cleanup"), ("cleanup.apps.Slack", "none")])
        with mock.patch.object(voice, "_free_models") as free_models:
            voice.reload_requested.set()
            voice._apply_settings()
        free_models.assert_not_called()
        voice.cleaner.cleanup.reset_mock()
        self.assertEqual(run_whole_file(voice, ("Ghostty", "com.mitchellh.ghostty")), ["Run CLI checks."])
        voice.cleaner.cleanup.assert_called_once()
        voice.cleaner.cleanup.reset_mock()
        self.assertEqual(run_whole_file(voice, ("Slack", "com.tinyspeck.slackmacgap")), ["um run CLI checks"])
        voice.cleaner.cleanup.assert_not_called()

        # 4) Streaming path with live recording open: EarlyCleanup fires during
        # recording for cleanup-mode apps (Slack) and is suppressed for raw-mode apps (Ghostty).
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        segment = "word " * 85 + "stop."
        rest = "after " + "more " * 10 + "done. last bit."

        # 4a) Cleanup-mode app (Slack): EarlyCleanup runs while recording (second tuple item True)
        slack_voice = app.VoiceToText(config.Config(cleanup_enabled=True, cleanup_per_app=True))
        self._texts_stt(slack_voice, list(self._EARLY_PIECES))
        slack_calls: list = []
        self._recording_cleaner(slack_voice, slack_calls)
        with mock.patch.object(app, "_frontmost_app", return_value=("Slack", "com.tinyspeck.slackmacgap")):
            _statuses, _paste, _lines = self._hold_long(
                slack_voice, [None, lambda _p, _l: len(slack_calls) >= 1, lambda p, _l: bool(p and "done." in p)]
            )
        self.assertEqual(slack_calls, [(segment, True), (rest, False)])

        # 4b) Raw-mode app (Ghostty): EarlyCleanup never runs while recording OR at release
        ghostty_voice = app.VoiceToText(config.Config(cleanup_enabled=True, cleanup_per_app=True))
        self._texts_stt(ghostty_voice, list(self._EARLY_PIECES))
        ghostty_calls: list = []
        self._recording_cleaner(ghostty_voice, ghostty_calls)
        with mock.patch.object(app, "_frontmost_app", return_value=("Ghostty", "com.mitchellh.ghostty")):
            _statuses, ghostty_paste, _lines = self._hold_long(
                ghostty_voice,
                [None, lambda p, _l: bool(p and "stop." in p), lambda p, _l: bool(p and "done." in p)],
            )
        self.assertEqual(ghostty_calls, [])
        ghostty_paste.assert_called_once_with(f"{segment} {rest}")

    def test_config_set_needs_a_key_and_a_value(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as refused:
            cli.cmd_config(["set", "hotkey.key"])

        self.assertEqual(refused.exception.code, 2)
        self.assertFalse(config.config_path().exists())

    def test_config_set_writes_several_pairs_in_one_write(self):
        config.write_config('[transcription]\nbackend = "parakeet-coreml"  # engine\nmodel = ""\n')
        output = io.StringIO()

        with contextlib.redirect_stdout(output):
            code = cli.cmd_config([
                "set", "transcription.backend", "parakeet",
                "transcription.model", backends.PARAKEET_UNIFIED_EN,
            ])

        self.assertEqual(code, 0)
        self.assertEqual(
            config.config_path().read_text(),
            '[transcription]\nbackend = "parakeet"  # engine\n'
            f'model = "{backends.PARAKEET_UNIFIED_EN}"\n',
        )
        self.assertEqual(output.getvalue().splitlines(), [
            f"transcription.backend = 'parakeet'  ({config.config_path()})",
            f"transcription.model = '{backends.PARAKEET_UNIFIED_EN}'  ({config.config_path()})",
        ])

    def test_config_set_refuses_every_pair_when_one_is_bad(self):
        config.write_config('[transcription]\nbackend = "parakeet-coreml"\n')

        with self.assertRaises(SystemExit) as refused:
            config.set_values([("transcription.backend", "parakeet"), ("cleanup.enabled", "maybe")])

        self.assertIn("cleanup.enabled must be true or false", str(refused.exception))
        self.assertEqual(config.config_path().read_text(), '[transcription]\nbackend = "parakeet-coreml"\n')

    def test_config_set_needs_whole_pairs(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as refused:
            cli.cmd_config(["set", "transcription.backend", "parakeet", "transcription.model"])

        self.assertEqual(refused.exception.code, 2)
        self.assertFalse(config.config_path().exists())

    def _snapshot(self, repo, files=("model.safetensors",)):
        """A fake Hugging Face snapshot of `repo` holding `files` (a trailing / makes a folder)."""
        snapshot = Path(self.tempdir.name) / "hf" / repo.replace("/", "--") / "abc123"
        for name in files:
            target = snapshot / name
            if name.endswith("/"):
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            target.touch()
        return snapshot

    def _complete_coreml(self):
        return [f"{n}/coremldata.bin" if n.endswith(".mlmodelc") else n for n in coreml.FILES]

    def _pickers(self, cfg, *, cached=(), extras=("mlx_whisper", "mlx_audio"), ollama=()):
        """The pickers with the download caches, extras and Ollama's store faked."""
        snapshots = {
            repo: [self._snapshot(repo, self._complete_coreml() if repo == coreml.COREML_REPO else ("w",))]
            for repo in cached
        }
        ollama_root = Path(self.tempdir.name) / "ollama"
        for tag in ollama:
            name, _, version = tag.partition(":")
            manifest = ollama_root / "manifests" / "registry.ollama.ai" / "library" / name / version
            manifest.parent.mkdir(parents=True, exist_ok=True)
            manifest.write_text("{}")
        find_spec = lambda name: object() if name in extras else None  # noqa: E731
        with (
            mock.patch.object(backends, "hf_snapshots", side_effect=lambda repo: snapshots.get(repo, [])),
            mock.patch.object(coreml, "COREML_DIR", Path(self.tempdir.name) / "no-fluidaudio"),
            mock.patch.object(models.importlib.util, "find_spec", side_effect=find_spec),
            mock.patch.dict(os.environ, {"OLLAMA_MODELS": str(ollama_root)}),
        ):
            return models.pickers(cfg)

    @staticmethod
    def _rows(rows):
        return [(r["id"], r["label"], r["downloaded"], r["available"], r["current"], r["note"]) for r in rows]

    def test_transcription_picker_marks_downloads_missing_extras_and_the_model_in_use(self):
        cfg = config.Config(backend="parakeet", stt_model=backends.PARAKEET_UNIFIED_EN)

        rows = self._pickers(cfg, cached={coreml.COREML_REPO, backends.PARAKEET_UNIFIED_EN},
                             extras={"mlx_whisper"})["transcription"]

        self.assertEqual(self._rows(rows), [
            ("parakeet-coreml", "Parakeet v3 · Core ML (default)", True, True, False, "0.63 GB, downloaded"),
            ("parakeet", "Parakeet v3 · MLX", False, True, False, "downloads 2.5 GB on first use"),
            (f"parakeet:{backends.PARAKEET_UNIFIED_EN}", "Parakeet Unified · English only",
             True, True, True, "2.5 GB, downloaded"),
            ("qwen3-asr", "Qwen3-ASR 1.7B · 8-bit", False, False, False, "needs an extra install, see v2t's docs"),
            ("whisper", "Whisper large-v3 turbo", False, True, False, "downloads 1.6 GB on first use"),
            (f"parakeet-coreml:{coreml.BARK_PRO_REPO}", "Bark 3.0 Pro · English only",
             False, True, False, "downloads 1.2 GB on first use"),
        ])
        self.assertEqual(rows[2]["set"], [["transcription.backend", "parakeet"],
                                          ["transcription.model", backends.PARAKEET_UNIFIED_EN]])

    def test_transcription_picker_reads_fluidaudios_folder_and_ticks_a_spelled_out_default(self):
        fluidaudio = Path(self.tempdir.name) / "fluidaudio"
        for name in coreml.FILES:
            (fluidaudio / name).mkdir(parents=True)
        cfg = config.Config(backend="parakeet", stt_model=backends.PARAKEET_DEFAULT)

        with mock.patch.object(backends, "hf_snapshots", return_value=[]), \
                mock.patch.object(coreml, "COREML_DIR", fluidaudio):
            rows = models.transcription(cfg)

        self.assertEqual([(r["id"], r["downloaded"], r["current"]) for r in rows[:2]],
                         [("parakeet-coreml", True, False), ("parakeet", False, True)])

    def test_coreml_counts_as_downloaded_only_once_every_compiled_model_is_whole(self):
        partial = self._snapshot(coreml.COREML_REPO, ("parakeet_v3_vocab.json", *(f"{n}/" for n in coreml.FILES if n.endswith(".mlmodelc"))))
        whole = self._snapshot("whole/coreml", self._complete_coreml())

        with mock.patch.object(coreml, "COREML_DIR", Path(self.tempdir.name) / "no-fluidaudio"):
            states = []
            for snapshot in (partial, whole):
                with mock.patch.object(backends, "hf_snapshots", return_value=[snapshot]):
                    states.append(coreml.downloaded())

        self.assertEqual(states, [False, True])

    def test_transcription_picker_counts_bark_pro_downloaded_once_compiled_and_ticks_it(self):
        cfg = config.Config(backend="parakeet-coreml", stt_model=coreml.BARK_PRO_REPO)
        compiled = coreml.bark_pro_folder()  # under this test's V2T_HOME
        for name in coreml.FILES:
            (compiled / name).mkdir(parents=True)
        (compiled / "encoder_format").write_text(coreml.BARK_PRO_ENCODER_FORMAT + "\n")

        states = []
        for revision in ("", coreml.BARK_PRO_REVISION):  # the revision file comes last
            if revision:
                (compiled / "revision").write_text(revision + "\n")
            row = self._pickers(cfg)["transcription"][-1]
            states.append((row["downloaded"], row["note"]))

        self.assertEqual(states, [(False, "downloads 1.2 GB on first use"), (True, "1.2 GB, downloaded")])
        self.assertEqual((row["current"], row["set"]), (True, [
            ["transcription.backend", "parakeet-coreml"],
            ["transcription.model", "ConwayResearch/Underdog-Bark-3.0-Pro"],
        ]))
        self.assertEqual([r["current"] for r in self._pickers(cfg)["transcription"]], [False] * 5 + [True])

    def test_pickers_survive_an_ollama_url_that_does_not_parse(self):
        row = next(r for r in self._pickers(config.Config(ollama_url="http://[::1"))["cleanup"] if r["id"] == "ollama")

        self.assertEqual((row["downloaded"], row["available"], row["note"]), (None, True, "on http://[::1"))

    def test_whisper_counts_as_downloaded_only_with_its_weights(self):
        config_only = self._snapshot(backends.WHISPER_DEFAULT, ("config.json",))
        weights = self._snapshot("whole/whisper", ("config.json", "weights.safetensors"))

        states = []
        for snapshot in (config_only, weights):
            with mock.patch.object(backends, "hf_snapshots", return_value=[snapshot]):
                states.append(next(r for r in models.transcription(config.Config()) if r["id"] == "whisper")["downloaded"])

        self.assertEqual(states, [False, True])

    def test_cleanup_picker_leaves_a_remote_ollama_selectable_as_it_cannot_see_its_models(self):
        cfg = config.Config(ollama_url="http://gpu-box:11434")

        row = next(r for r in self._pickers(cfg)["cleanup"] if r["id"] == "ollama")

        self.assertEqual((row["downloaded"], row["available"], row["note"]), (None, True, "on gpu-box"))

    def test_transcription_picker_adds_a_hand_set_model_as_a_ticked_row_that_cannot_be_picked(self):
        cfg = config.Config(backend="whisper", stt_model="mlx-community/whisper-small")

        rows = self._pickers(cfg)["transcription"]

        self.assertEqual([r["current"] for r in rows], [False] * 6 + [True])
        self.assertEqual(rows[-1], {
            "id": "custom", "label": "whisper-small", "size_gb": None, "downloaded": None,
            "available": False, "current": True, "chosen": True, "note": "set in config.toml",
            "download_dir": None, "set": [],
        })

    def test_a_model_still_to_download_names_the_cache_folder_it_downloads_into(self):
        # The menu app's window measures this folder to show how far a first download has got.
        cache = Path(self.tempdir.name) / "hub"
        # a stand-in module: CI's minimal smoke environment may not have huggingface_hub
        constants = types.SimpleNamespace(HF_HUB_CACHE=str(cache))
        hub = types.SimpleNamespace(constants=constants)
        with mock.patch.dict(sys.modules, {"huggingface_hub": hub, "huggingface_hub.constants": constants}):
            rows = {r["id"]: r for r in self._pickers(config.Config())["transcription"]}
            cleanup = {r["id"]: r for r in self._pickers(config.Config())["cleanup"]}

        self.assertEqual(rows["parakeet-coreml"]["download_dir"],
                         str(cache / "models--FluidInference--parakeet-tdt-0.6b-v3-coreml"))
        # Bark is compiled into the v2t home, Off and Ollama download nothing of v2t's
        self.assertIsNone(rows["parakeet-coreml:ConwayResearch/Underdog-Bark-3.0-Pro"]["download_dir"])
        self.assertEqual([cleanup["off"]["download_dir"], cleanup["ollama"]["download_dir"]], [None, None])

    def test_cleanup_picker_offers_off_the_mlx_sizes_and_ollama_once_pulled(self):
        for pulled, note in (((), "needs: ollama pull qwen3:4b-instruct-2507-q4_K_M"),
                             (("qwen3:4b-instruct-2507-q4_K_M",), "2.5 GB, downloaded")):
            with self.subTest(pulled=pulled):
                rows = self._pickers(config.Config(), cached={backends.MLX_CLEANUP_DEFAULT},
                                     ollama=pulled)["cleanup"]

                self.assertEqual(self._rows(rows), [
                    ("off", "Off", None, True, False, ""),
                    ("mlx", "v2t cleanup 0.8B (default)", True, True, True, "0.44 GB, downloaded"),
                    (f"mlx:{backends.MLX_CLEANUP_SMALL}", "Qwen3.5 0.8B", False, True, False,
                     "downloads 0.65 GB on first use"),
                    (f"mlx:{backends.MLX_CLEANUP_BALANCED}", "Qwen3.5 2B", False, True, False,
                     "downloads 1.7 GB on first use"),
                    (f"mlx:{backends.MLX_CLEANUP_QUALITY}", "Qwen3.5 4B", False, True, False,
                     "downloads 3.1 GB on first use"),
                    ("ollama", "Ollama · qwen3:4b", bool(pulled), bool(pulled), False, note),
                    ("apple", "Apple Intelligence (on this Mac)", None, True, False, "built into macOS"),
                ])
                # only Apple's row needs a check the menu app makes (#129)
                self.assertEqual([(r["id"], r["requires"]) for r in rows if r["requires"]],
                                 [("apple", "apple-intelligence")])
                self.assertIsNone(rows[-1]["size_gb"])  # no "0 GB" in the window's phrase

    def test_cleanup_picker_ticks_off_and_each_row_writes_its_engine_and_model(self):
        rows = self._pickers(config.Config(cleanup_enabled=False, cleanup_engine="ollama"))["cleanup"]

        self.assertEqual([r["id"] for r in rows if r["current"]], ["off"])
        self.assertEqual([r["set"] for r in rows[:2]], [
            [["cleanup.enabled", "false"]],
            [["cleanup.enabled", "true"], ["cleanup.engine", "mlx"], ["cleanup.model", ""]],
        ])

    def test_cleanup_picker_marks_the_model_cleanup_would_use_while_it_is_off(self):
        """#215: the window names the configured model, an explicit default id included."""
        cases = {
            "": ("mlx", ""),
            backends.MLX_CLEANUP_DEFAULT: ("mlx", ""),
            "mlx-community/Qwen3.5-2B-4bit": ("mlx:mlx-community/Qwen3.5-2B-4bit", ""),
            "llama3.2:3b": (None, "llama3.2:3b"),
        }
        for model, (row_id, custom) in cases.items():
            engine = "ollama" if model == "llama3.2:3b" else "mlx"
            with self.subTest(model=model):
                picked = self._pickers(config.Config(cleanup_enabled=False, cleanup_engine=engine, cleanup_model=model))
                self.assertEqual([r["id"] for r in picked["cleanup"] if r["chosen"]], [row_id] if row_id else [])
                self.assertEqual(picked["cleanup_custom"], custom)
                self.assertEqual([r["id"] for r in picked["cleanup"] if r["current"]], ["off"])

    def test_every_picker_row_names_a_backend_v2t_accepts_once(self):
        for picker, accepted in ((backends.STT_CHOICES, backends.STT),
                                 (backends.CLEANUP_CHOICES, {**backends.CLEANUP, "off": None})):
            ids = [(choice.backend, choice.model) for choice in picker]
            with self.subTest(picker=picker[0].backend):
                self.assertEqual([b for b, _ in ids if b not in accepted], [])
                self.assertEqual(len(ids), len(set(ids)))

    def test_choosing_a_picker_row_writes_what_the_picker_then_ticks(self):
        rows = self._pickers(config.Config())["transcription"]
        unified = next(r for r in rows if r["id"].endswith(backends.PARAKEET_UNIFIED_EN))

        cfg = config.set_values([tuple(pair) for pair in unified["set"]])

        self.assertEqual([r["id"] for r in self._pickers(cfg)["transcription"] if r["current"]],
                         [unified["id"]])

    # --- update -------------------------------------------------------------

    def test_update_versions_compare_as_numbers_and_ignore_prereleases(self):
        self.assertEqual(
            [update.newer("0.5.10", "0.5.9"), update.newer("0.5.9", "0.5.10"),
             update.newer("0.6.0rc1", "0.5.16"), update.newer("0.5.16", "0.5.16"), update.newer(None, "0.5.16")],
            [True, False, False, False, False],
        )

    def test_update_asks_pypi_at_most_once_a_day(self):
        fetch = mock.Mock(side_effect=["0.5.17", "0.5.18"])

        first = update.latest_release(now=1000.0, fetch=fetch)
        same_day = update.latest_release(now=1000.0 + update.CHECK_EVERY_S - 1, fetch=fetch)
        next_day = update.latest_release(now=1000.0 + update.CHECK_EVERY_S, fetch=fetch)

        self.assertEqual([first["latest"], same_day["latest"], next_day["latest"]], ["0.5.17", "0.5.17", "0.5.18"])
        self.assertEqual(fetch.call_count, 2)
        self.assertEqual(stat.S_IMODE(update.cache_path().stat().st_mode), 0o600)

    def test_update_keeps_the_last_good_answer_when_pypi_fails_and_retries_after_an_hour(self):
        update.latest_release(now=0.0, fetch=lambda: "0.5.17")
        failing = mock.Mock(side_effect=OSError("offline"))
        day = float(update.CHECK_EVERY_S)

        failed = update.latest_release(now=day, fetch=failing)
        within_the_hour = update.latest_release(now=day + update.RETRY_AFTER_S - 1, fetch=failing)
        after_the_hour = update.latest_release(now=day + update.RETRY_AFTER_S, fetch=lambda: "0.5.18")

        self.assertEqual((failed["latest"], failed["error"]), ("0.5.17", "offline"))
        self.assertEqual(within_the_hour["latest"], "0.5.17")
        self.assertEqual(failing.call_count, 1)
        self.assertEqual(after_the_hour, {"latest": "0.5.18", "checked_at": day + update.RETRY_AFTER_S})

    def test_update_reads_how_uv_installed_the_engine(self):
        prefix = Path(self.tempdir.name) / "tool"
        prefix.mkdir()
        receipts = {
            "uv": '[tool]\nrequirements = [{ name = "voice2text", extras = ["qwen"] }]\n',
            "uv-source": '[tool]\nrequirements = [{ name = "voice2text", editable = "/src/voice2text" }]\n',
        }
        for route, receipt in receipts.items():
            (prefix / "uv-receipt.toml").write_text(receipt)
            with self.subTest(route=route):
                self.assertEqual(update.engine_route(prefix), route)
        (prefix / "uv-receipt.toml").unlink()
        self.assertEqual(update.engine_route(prefix), "other")

    def test_update_tells_the_cask_from_a_local_build_and_a_build_folder(self):
        root = Path(self.tempdir.name)
        system, home, caskroom = root / "Applications/Voice2Text.app", root / "home", root / "Caskroom/voice2text"
        for folder in (system, home / "Applications/Voice2Text.app", root / "build/Voice2Text.app", caskroom):
            folder.mkdir(parents=True)
        with mock.patch.object(update, "SYSTEM_APP", system), mock.patch.object(Path, "home", return_value=home):
            routes = [
                update.app_route(system, (caskroom,)),
                update.app_route(system, (root / "no-caskroom",)),
                update.app_route(home / "Applications/Voice2Text.app", (caskroom,)),
                update.app_route(root / "build/Voice2Text.app", (caskroom,)),
                update.app_route(None, (caskroom,)),
            ]
            (system / "Contents/MacOS").mkdir(parents=True)
            (system / "Contents/MacOS/Voice2Text").touch()
            beside_the_cask = update.app_route(home / "Applications/Voice2Text.app", (caskroom,))

        self.assertEqual(routes, ["cask", "direct", "local", "other", None])
        self.assertEqual(beside_the_cask, "other")  # menubar install would refuse the rebuild

        # A release bundle installed into ~/Applications (Info.plist with no baked V2TPythonExecutable)
        # is a direct install when no /Applications copy exists beside it.
        import plistlib

        user_app = home / "Applications/Voice2Text.app"
        (user_app / "Contents").mkdir(parents=True, exist_ok=True)
        (user_app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "0.8.0"}))
        (system / "Contents/MacOS/Voice2Text").unlink()
        with mock.patch.object(update, "SYSTEM_APP", system), mock.patch.object(Path, "home", return_value=home):
            self.assertEqual(update.app_route(user_app, (caskroom,)), "direct")
            (user_app / "Contents/Info.plist").write_bytes(plistlib.dumps({"V2TPythonExecutable": "/bin/python3"}))
            self.assertEqual(update.app_route(user_app, (caskroom,)), "local")

    UV_UPGRADE = ["/usr/bin/env", "UV_TOOL_DIR=/tools", "/bin/uv", "tool", "upgrade", "--compile-bytecode", "voice2text"]

    def _update_check(self, *, engine_route, app_route, app_version="0.5.16", engine_version="0.5.16"):
        tools = {"uv": "/bin/uv", "brew": "/bin/brew"}
        with (
            mock.patch.object(update, "__version__", engine_version),
            mock.patch.object(update, "engine_route", return_value=engine_route),
            mock.patch.object(update, "app_route", return_value=app_route),
            mock.patch.object(update, "_which", side_effect=tools.get),
        ):
            return update.check(Path("/Some.app"), app_version, now=0.0, fetch=lambda: "0.5.17",
                                prefix=Path("/tools/voice2text"))

    def test_update_upgrades_the_uv_engine_and_the_cask_then_reopens_the_app(self):
        result = self._update_check(engine_route="uv", app_route="cask")

        self.assertEqual({k: result[k] for k in ("update", "commands", "restart", "relaunch")}, {
            "update": True,
            "commands": [self.UV_UPGRADE, ["/bin/brew", "upgrade", "--cask", "voice2text"]],
            "restart": "app",
            "relaunch": ["/usr/bin/open", str(update.SYSTEM_APP)],
        })

    def test_update_installs_an_engine_held_at_one_version_again(self):
        # uv tool upgrade says "Nothing to upgrade" and exits 0 for these
        tools = Path(self.tempdir.name)
        prefix = tools / "voice2text"
        prefix.mkdir()
        python = f"{sys.version_info.major}.{sys.version_info.minor}"
        install = ["tool", "install", "--upgrade", "--python", python, "--compile-bytecode"]
        for requirements, expected in (
            ('{ name = "voice2text", specifier = "==0.5.16" }', [*install, "voice2text"]),
            ('{ name = "voice2text", extras = ["qwen", "whisper"], specifier = "==0.5.16" }, '
             '{ name = "cowsay" }, { name = "rich", specifier = "<15" }',
             [*install, "--with", "cowsay", "--with", "rich<15", "voice2text[qwen,whisper]"]),
            ('{ name = "voice2text", extras = ["qwen"] }, { name = "rich", specifier = "<15" }',
             ["tool", "upgrade", "--compile-bytecode", "voice2text"]),
            # installed again, this one would come from PyPI
            ('{ name = "voice2text", specifier = "==0.5.16" }, { name = "mine", editable = "/src/mine" }',
             ["tool", "upgrade", "--compile-bytecode", "voice2text"]),
        ):
            with self.subTest(requirements=requirements):
                (prefix / "uv-receipt.toml").write_text(f"[tool]\nrequirements = [{requirements}]\n")
                with (
                    mock.patch.object(update, "__version__", "0.5.16"),
                    mock.patch.object(update, "_which", return_value="/bin/uv"),
                ):
                    result = update.check(None, None, now=0.0, fetch=lambda: "0.5.17", prefix=prefix)
                self.assertEqual(result["commands"], [["/usr/bin/env", f"UV_TOOL_DIR={tools}", "/bin/uv", *expected]])

    def test_update_leaves_a_source_engine_alone_and_upgrades_only_the_cask(self):
        result = self._update_check(engine_route="uv-source", app_route="cask")

        self.assertEqual(result["commands"], [["/bin/brew", "upgrade", "--cask", "voice2text"]])

    def test_update_restarts_only_the_engine_when_the_app_is_a_build_folder(self):
        result = self._update_check(engine_route="uv", app_route="other")

        self.assertEqual({k: result[k] for k in ("update", "commands", "restart", "relaunch")}, {
            "update": True, "commands": [self.UV_UPGRADE],
            "restart": "engine", "relaunch": [],
        })

    def test_update_rebuilds_a_local_app_from_the_upgraded_engine(self):
        result = self._update_check(engine_route="uv", app_route="local", engine_version="0.5.17")

        self.assertEqual((result["commands"], result["relaunch"]), (
            [self.UV_UPGRADE],
            # rebuild, and reopen the old bundle if the build fails
            ["/bin/sh", "-c", '"$1" -m v2t menubar install || /usr/bin/open "$2"', "sh", sys.executable, "/Some.app"],
        ))

    def test_update_offers_nothing_when_up_to_date_or_not_upgradable_here(self):
        for engine_route, app_route, versions in (
            ("uv", "cask", {"engine_version": "0.5.17", "app_version": "0.5.17"}),
            ("uv-source", "other", {}),
            ("other", None, {}),
        ):
            with self.subTest(engine=engine_route, app=app_route):
                result = self._update_check(engine_route=engine_route, app_route=app_route, **versions)
                self.assertEqual((result["update"], result["commands"]), (False, []))

    def test_update_in_a_terminal_finds_the_installed_app_and_prints_its_upgrade(self):
        output = io.StringIO()
        with (
            mock.patch.object(update, "fetch_pypi", return_value="0.5.17"),
            mock.patch.object(update, "installed_app", return_value=(update.SYSTEM_APP, "0.5.16")),
            mock.patch.object(update, "engine_route", return_value="uv-source"),
            mock.patch.object(update, "app_route", side_effect=lambda app, rooms: "cask" if app else None),
            mock.patch.object(update, "_which", return_value="/bin/brew"),
            mock.patch.object(update, "__version__", "0.5.17"),
            contextlib.redirect_stdout(output),
        ):
            cli.main(["update"])

        self.assertEqual(output.getvalue().splitlines(), [
            "v2t 0.5.17 is out (you have engine 0.5.17, menu app 0.5.16). Run:",
            "  /bin/brew upgrade --cask voice2text",
            "then quit Voice2Text and run: open -a Voice2Text",
        ])

    def test_update_in_a_terminal_quotes_paths_and_says_how_to_rebuild_a_local_app(self):
        output = io.StringIO()
        with (
            mock.patch.object(update, "fetch_pypi", return_value="0.5.17"),
            mock.patch.object(update, "installed_app", return_value=(Path("/Users/a/Applications/Voice2Text.app"), "0.5.16")),
            mock.patch.object(update, "engine_route", return_value="uv"),
            mock.patch.object(update, "app_route", return_value="local"),
            mock.patch.object(update, "_which", return_value="/bin/uv"),
            mock.patch.object(update, "__version__", "0.5.17"),
            mock.patch.object(update.sys, "prefix", "/Users/a/Voice Tools/voice2text"),
            contextlib.redirect_stdout(output),
        ):
            cli.main(["update"])

        self.assertEqual(output.getvalue().splitlines(), [
            "v2t 0.5.17 is out (you have engine 0.5.17, menu app 0.5.16). Run:",
            "  /usr/bin/env 'UV_TOOL_DIR=/Users/a/Voice Tools' /bin/uv tool upgrade --compile-bytecode voice2text",
            f"then quit Voice2Text and run: {shlex.join([sys.executable, '-m', 'v2t', 'menubar', 'install'])}",
        ])

    def test_update_in_a_terminal_rebuilds_a_stale_local_app_beside_a_current_source_engine(self):
        output = io.StringIO()
        with (
            mock.patch.object(update, "fetch_pypi", return_value="0.5.17"),
            mock.patch.object(update, "installed_app", return_value=(Path("/Users/a/Applications/Voice2Text.app"), "0.5.16")),
            mock.patch.object(update, "engine_route", return_value="uv-source"),
            mock.patch.object(update, "app_route", return_value="local"),
            mock.patch.object(update, "__version__", "0.5.17"),
            contextlib.redirect_stdout(output),
        ):
            cli.main(["update"])

        self.assertEqual(output.getvalue().splitlines(), [
            "v2t 0.5.17 is out (you have engine 0.5.17, menu app 0.5.16); quit Voice2Text and run: "
            + shlex.join([sys.executable, "-m", "v2t", "menubar", "install"]),
        ])

    def test_update_in_a_terminal_does_not_call_an_old_engine_current_when_uv_is_missing(self):
        output = io.StringIO()
        with (
            mock.patch.object(update, "fetch_pypi", return_value="0.5.17"),
            mock.patch.object(update, "installed_app", return_value=(None, None)),
            mock.patch.object(update, "engine_route", return_value="uv"),
            mock.patch.object(update, "_which", return_value=None),
            mock.patch.object(update, "__version__", "0.5.16"),
            contextlib.redirect_stdout(output),
        ):
            cli.main(["update"])

        self.assertEqual(output.getvalue().splitlines(), [
            "v2t 0.5.17 is out (you have engine 0.5.16); uv or brew was not found to upgrade it",
        ])

    def test_update_json_names_the_versions_and_routes_for_the_menu(self):
        output = io.StringIO()
        with (
            mock.patch.object(update, "fetch_pypi", return_value="0.5.17"),
            mock.patch.object(update, "engine_route", return_value="uv-source"),
            contextlib.redirect_stdout(output),
        ):
            cli.main(["update", "--json", "--app", "/tmp/Voice2Text.app", "--app-version", "0.5.15"])

        result = json.loads(output.getvalue())
        self.assertEqual(
            {k: result[k] for k in ("engine_version", "app_version", "latest", "engine_route", "app_route", "update")},
            {"engine_version": update.__version__, "app_version": "0.5.15", "latest": "0.5.17",
             "engine_route": "uv-source", "app_route": "other", "update": False},
        )

    def test_update_stages_and_swaps_a_direct_release_app(self):
        result = self._update_check(engine_route="uv", app_route="direct", engine_version="0.5.17")

        self.assertEqual((result["update"], result["restart"]), (True, "app"))
        self.assertEqual(result["commands"], [[sys.executable, "-m", "v2t", "update", "--stage-app", "0.5.17"]])
        self.assertEqual(
            result["relaunch"],
            [
                "/bin/sh",
                "-c",
                '"$1" -m v2t update --swap-app "$2" --bundle "$3" || /usr/bin/open "$3"',
                "sh",
                sys.executable,
                "0.5.17",
                "/Some.app",
            ],
        )

    def test_stage_and_swap_app_verifies_signature_and_replaces_bundle_atomically(self):
        import zipfile

        root = Path(self.tempdir.name)
        bundle = root / "Applications/Voice2Text.app"
        (bundle / "Contents/MacOS").mkdir(parents=True)
        (bundle / "Contents/MacOS/Voice2Text").write_text("old")

        def fake_download(url: str, dest: Path) -> None:
            self.assertTrue(url.endswith("/v0.8.1/Voice2Text-0.8.1.zip"), url)
            with zipfile.ZipFile(dest, "w") as zf:
                zf.writestr("Voice2Text.app/Contents/MacOS/Voice2Text", "new")

        verified: list[Path] = []
        launched: list[Path] = []
        with mock.patch.object(update.config, "run_dir", return_value=root / "run"):
            staged = update.stage_app("0.8.1", download=fake_download, verify=verified.append)
            self.assertTrue(staged.is_dir())
            self.assertEqual(len(verified), 1)
            update.swap_app("0.8.1", bundle, verify=verified.append, launch=launched.append)

        self.assertEqual((bundle / "Contents/MacOS/Voice2Text").read_text(), "new")
        self.assertEqual(len(verified), 2)
        self.assertEqual(launched, [bundle.resolve()])
        self.assertFalse(staged.exists())

    def test_stage_app_refuses_failed_signature_and_leaves_no_staged_copy(self):
        import zipfile

        root = Path(self.tempdir.name)

        def fake_download(_url: str, dest: Path) -> None:
            with zipfile.ZipFile(dest, "w") as zf:
                zf.writestr("Voice2Text.app/Contents/MacOS/Voice2Text", "tampered")

        def bad_sig(_bundle: Path) -> None:
            raise RuntimeError("unexpected signing team")

        with (
            mock.patch.object(update.config, "run_dir", return_value=root / "run"),
            self.assertRaisesRegex(RuntimeError, "unexpected signing team"),
        ):
            update.stage_app("0.8.1", download=fake_download, verify=bad_sig)
        self.assertFalse((root / "run/staged-app/Voice2Text-0.8.1.app").exists())

    def test_swap_app_refuses_non_voice2text_bundle_and_restores_backup_on_replace_error(self):
        root = Path(self.tempdir.name)
        bundle = root / "Applications/Voice2Text.app"
        (bundle / "Contents/MacOS").mkdir(parents=True)
        (bundle / "Contents/MacOS/Voice2Text").write_text("original")
        staged = root / "run/staged-app/Voice2Text-0.8.1.app"
        (staged / "Contents/MacOS").mkdir(parents=True)
        (staged / "Contents/MacOS/Voice2Text").write_text("replacement")

        with mock.patch.object(update.config, "run_dir", return_value=root / "run"):
            with self.assertRaises(ValueError):
                update.swap_app("0.8.1", root / "Applications/Other.app", verify=lambda _: None)

            real_replace = os.replace
            calls = {"n": 0}

            def fail_second_replace(src, dst):
                calls["n"] += 1
                if calls["n"] == 2:
                    raise OSError("simulated swap failure")
                return real_replace(src, dst)

            with (
                mock.patch.object(update.os, "replace", side_effect=fail_second_replace),
                self.assertRaises(OSError),
            ):
                update.swap_app("0.8.1", bundle, verify=lambda _: None, launch=lambda _: None)

        self.assertEqual((bundle / "Contents/MacOS/Voice2Text").read_text(), "original")

    def test_a_swapped_app_that_macos_will_not_open_fails_so_the_opening_is_tried_again(self):
        run = subprocess.run
        with (
            mock.patch.object(update.subprocess, "run", side_effect=lambda _, **options: run(["false"], **options)),
            self.assertRaises(subprocess.CalledProcessError),
        ):
            update._open_app(Path("/Applications/Voice2Text.app"))

    def test_update_in_a_terminal_prints_stage_and_swap_for_direct_app(self):
        output = io.StringIO()
        with (
            mock.patch.object(update, "fetch_pypi", return_value="0.8.1"),
            mock.patch.object(update, "installed_app", return_value=(update.SYSTEM_APP, "0.8.0")),
            mock.patch.object(update, "engine_route", return_value="uv-source"),
            mock.patch.object(update, "app_route", return_value="direct"),
            mock.patch.object(update, "__version__", "0.8.1"),
            contextlib.redirect_stdout(output),
        ):
            cli.main(["update"])

        self.assertEqual(output.getvalue().splitlines(), [
            "v2t 0.8.1 is out (you have engine 0.8.1, menu app 0.8.0). Run:",
            "  " + shlex.join([sys.executable, "-m", "v2t", "update", "--stage-app", "0.8.1"]),
            "then quit Voice2Text and run: "
            + shlex.join([sys.executable, "-m", "v2t", "update", "--swap-app", "0.8.1", "--bundle", str(update.SYSTEM_APP)]),
        ])

    def test_setup_help_prints_usage_and_asks_nothing(self):
        output = io.StringIO()
        with (
            mock.patch("builtins.input", side_effect=AssertionError("prompted")),
            contextlib.redirect_stdout(output),
            self.assertRaises(SystemExit) as exit_,
        ):
            cli.cmd_setup(["--help"])

        self.assertEqual(exit_.exception.code, 0)
        self.assertIn("usage: v2t setup", output.getvalue())
        self.assertFalse(config.config_path().exists())

    def test_setup_without_answers_exits_cleanly_and_writes_nothing(self):
        errors = io.StringIO()
        with (
            mock.patch("builtins.input", side_effect=EOFError),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(errors),
        ):
            code = cli.cmd_setup([])

        self.assertEqual(code, 1)
        self.assertIn("v2t config --init", errors.getvalue())
        self.assertFalse(config.config_path().exists())

    def test_setup_quotes_the_whisper_extra_for_zsh(self):
        output = io.StringIO()
        with (
            mock.patch("builtins.input", side_effect=["3", "n"]),
            contextlib.redirect_stdout(output),
        ):
            cli.cmd_setup([])

        self.assertIn("uv tool install --python 3.13 --compile-bytecode 'voice2text[whisper]'", output.getvalue())

    def test_setup_offers_qwen3_asr_and_names_its_extra(self):
        output = io.StringIO()
        with (
            mock.patch("builtins.input", side_effect=["4", "n"]),
            contextlib.redirect_stdout(output),
        ):
            cli.cmd_setup([])

        self.assertEqual(config.load().backend, "qwen3-asr")
        self.assertIn("uv tool install --python 3.13 --compile-bytecode 'voice2text[qwen]'", output.getvalue())

    def test_menubar_install_builds_a_grantable_native_app(self):
        destination = Path(self.tempdir.name) / "Voice2Text.app"

        commands = []

        def compile_app(command, **_kwargs):
            commands.append(command)
            if command[0] == "xcrun":
                Path(command[command.index("-o") + 1]).touch(mode=0o755)
            return mock.Mock(returncode=0)

        with (
            mock.patch.object(menubar, "user_app_path", return_value=destination),
            mock.patch.object(menubar, "SYSTEM_APPLICATIONS", Path(self.tempdir.name) / "Applications"),
            mock.patch.object(menubar.sys, "platform", "darwin"),
            mock.patch.object(menubar, "signing_identity", return_value="-"),
            mock.patch.object(menubar.subprocess, "run", side_effect=compile_app),
            mock.patch.dict(os.environ, {"V2T_HOME": self.tempdir.name}, clear=True),
        ):
            installed = menubar.install()

        self.assertEqual(installed, destination)
        info = plistlib.loads((installed / "Contents" / "Info.plist").read_bytes())
        self.assertEqual(
            info,
            {
                "CFBundleDevelopmentRegion": "en",
                "CFBundleExecutable": "Voice2Text",
                "CFBundleIconFile": "AppIcon",
                "CFBundleIdentifier": "com.lucharo.voice2text",
                "CFBundleInfoDictionaryVersion": "6.0",
                "CFBundleName": "Voice2Text",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": menubar.__version__,
                "CFBundleVersion": "1",
                "LSMinimumSystemVersion": "13.0",
                "LSUIElement": True,
                "NSMicrophoneUsageDescription": "Voice2Text uses the microphone for fully local transcription.",
                "NSPrincipalClass": "NSApplication",
                "V2THome": self.tempdir.name,
                "V2TPythonExecutable": sys.executable,
            },
        )
        icon = installed / "Contents" / "Resources" / "AppIcon.icns"
        self.assertEqual(icon.read_bytes()[:4], b"icns")
        self.assertEqual(
            stat.S_IMODE(
                (installed / "Contents" / "MacOS" / "Voice2Text").stat().st_mode
            ),
            0o755,
        )

        codesign = next(command for command in commands if command[0] == "codesign")
        entitlements = codesign[codesign.index("--entitlements") + 1]
        self.assertTrue(entitlements.endswith("Voice2Text.entitlements.plist"))
        self.assertEqual(
            [item for item in codesign if item != entitlements][:-1],
            [
                "codesign",
                "--force",
                "--options",
                "runtime",
                "--entitlements",
                "--sign",
                "-",
            ],
        )
        self.assertTrue(
            codesign[-1].endswith("/Voice2Text.app")
        )  # staged bundle, moved after signing

    def test_menubar_install_refuses_beside_the_cask_install(self):
        system = Path(self.tempdir.name) / "Applications"
        executable = system / "Voice2Text.app" / "Contents" / "MacOS" / "Voice2Text"
        executable.parent.mkdir(parents=True)
        executable.touch()
        destination = Path(self.tempdir.name) / "user" / "Voice2Text.app"

        with (
            mock.patch.object(menubar, "user_app_path", return_value=destination),
            mock.patch.object(menubar, "SYSTEM_APPLICATIONS", system),
            mock.patch.object(menubar.sys, "platform", "darwin"),
            mock.patch.object(menubar.subprocess, "run") as run,
            mock.patch.dict(os.environ, {"V2T_HOME": self.tempdir.name}, clear=True),
            self.assertRaisesRegex(SystemExit, "v2t update"),
        ):
            menubar.install()

        run.assert_not_called()
        self.assertFalse(destination.exists())

    def test_menubar_build_without_baked_paths_is_portable(self):
        bundle = Path(self.tempdir.name) / "out" / "Voice2Text.app"
        bundle.parent.mkdir()
        commands = []

        def compile_app(command, **_kwargs):
            commands.append(command)
            if command[0] == "xcrun":
                Path(command[command.index("-o") + 1]).touch(mode=0o755)
            return mock.Mock(returncode=0)

        with (
            mock.patch.object(menubar.sys, "platform", "darwin"),
            mock.patch.object(menubar.subprocess, "run", side_effect=compile_app),
            mock.patch.dict(os.environ, {"V2T_CONFIG": "/somewhere/config.toml"}),
        ):
            built = menubar.build(
                bundle,
                bake_paths=False,
                identity="Developer ID Application: Someone (TEAMID)",
            )

        self.assertEqual(built, bundle)
        info = plistlib.loads((bundle / "Contents" / "Info.plist").read_bytes())
        self.assertEqual(
            info,
            {
                "CFBundleDevelopmentRegion": "en",
                "CFBundleExecutable": "Voice2Text",
                "CFBundleIconFile": "AppIcon",
                "CFBundleIdentifier": "com.lucharo.voice2text",
                "CFBundleInfoDictionaryVersion": "6.0",
                "CFBundleName": "Voice2Text",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": menubar.__version__,
                "CFBundleVersion": "1",
                "LSMinimumSystemVersion": "13.0",
                "LSUIElement": True,
                "NSMicrophoneUsageDescription": "Voice2Text uses the microphone for fully local transcription.",
                "NSPrincipalClass": "NSApplication",
            },
        )
        codesign = next(command for command in commands if command[0] == "codesign")
        self.assertEqual(codesign[:5], ["codesign", "--force", "--options", "runtime", "--timestamp"])
        self.assertEqual(
            codesign[codesign.index("--sign") + 1],
            "Developer ID Application: Someone (TEAMID)",
        )
        self.assertTrue(codesign[-1].endswith("/Voice2Text.app"))
        self.assertNotEqual(codesign[-1], str(bundle))  # staged, moved once signed

    CERTIFICATE = b"developer id certificate"

    def _build_with_profile(self, granted: dict, identity: str, certificates=(CERTIFICATE,)):
        """Builds with a provisioning profile whose entitlements are `granted`; returns
        the bundle, the entitlements codesign was given and the codesign command."""
        bundle = Path(self.tempdir.name) / "out" / "Voice2Text.app"
        bundle.parent.mkdir(exist_ok=True)
        profile = Path(self.tempdir.name) / "Voice2Text.provisionprofile"
        profile.write_bytes(b"signed profile bytes")
        signed = {}

        def run(command, **_kwargs):
            if command[0] == "xcrun":
                Path(command[command.index("-o") + 1]).touch(mode=0o755)
            if command[:2] == ["security", "find-identity"]:
                sha = hashlib.sha1(self.CERTIFICATE).hexdigest().upper()
                return mock.Mock(returncode=0, stdout=f'  1) {sha} "Developer ID Application: Someone (TEAMID)"\n')
            if command[0] == "security":
                self.assertEqual(command, ["security", "cms", "-D", "-i", str(profile)])
                contents = {"Entitlements": granted, "DeveloperCertificates": list(certificates)}
                return mock.Mock(returncode=0, stdout=plistlib.dumps(contents))
            if command[0] == "codesign":
                path = command[command.index("--entitlements") + 1]
                signed.update(plistlib.loads(Path(path).read_bytes()))
                signed["__command"] = command
            return mock.Mock(returncode=0)

        with (
            mock.patch.object(menubar.sys, "platform", "darwin"),
            mock.patch.object(menubar.subprocess, "run", side_effect=run),
        ):
            menubar.build(bundle, bake_paths=False, identity=identity, profile=profile)
        return bundle, signed

    DEVELOPER_ID_PROFILE = {
        "com.apple.application-identifier": "TEAMID.com.lucharo.voice2text",
        "com.apple.developer.team-identifier": "TEAMID",
        "com.apple.developer.icloud-container-identifiers": ["iCloud.es.luischav.v2t"],
        "com.apple.developer.icloud-services": "*",
        "com.apple.developer.icloud-container-environment": ["Production"],
        "keychain-access-groups": ["TEAMID.*"],
    }

    def test_menubar_build_with_a_profile_embeds_it_and_signs_for_icloud(self):
        bundle, signed = self._build_with_profile(
            self.DEVELOPER_ID_PROFILE, "Developer ID Application: Someone (TEAMID)"
        )

        self.assertEqual(
            (bundle / "Contents" / "embedded.provisionprofile").read_bytes(), b"signed profile bytes"
        )
        self.assertEqual(signed.pop("__command")[-1][-len("Voice2Text.app"):], "Voice2Text.app")
        self.assertEqual(
            signed,
            {
                "com.apple.security.device.audio-input": True,
                "com.apple.application-identifier": "TEAMID.com.lucharo.voice2text",
                "com.apple.developer.team-identifier": "TEAMID",
                "com.apple.developer.icloud-container-identifiers": ["iCloud.es.luischav.v2t"],
                "com.apple.developer.icloud-services": ["CloudKit"],
                "com.apple.developer.icloud-container-environment": "Production",
            },
        )

    def test_menubar_build_puts_the_swift_engine_in_the_app(self):
        engine = Path(self.tempdir.name) / "engine"
        for file in ["v2t", "mlx.bundle/default.metallib", "skills/one/SKILL.md", "v2t.swiftmodule/arm64.swiftdoc"]:
            (engine / file).parent.mkdir(parents=True, exist_ok=True)
            (engine / file).write_text(file)
        (engine / "v2t").chmod(0o755)
        granted = {"com.apple.developer.icloud-services": "*"}
        entitlements, commands = {}, []

        def run(command, **_kwargs):
            if command[0] == "xcrun":
                Path(command[command.index("-o") + 1]).touch(mode=0o755)
            if command[0] == "codesign":
                commands.append(command[:command.index("--entitlements")])
                entitlements[Path(command[-1]).name] = plistlib.loads(Path(command[command.index("--entitlements") + 1]).read_bytes())
            return mock.Mock(returncode=0)

        bundle = Path(self.tempdir.name) / "Voice2Text.app"
        profile = Path(self.tempdir.name) / "Voice2Text.provisionprofile"
        profile.touch()
        with (
            mock.patch.object(menubar.sys, "platform", "darwin"),
            mock.patch.object(menubar.subprocess, "run", side_effect=run),
            mock.patch.object(menubar, "provisioning_profile", return_value={}),
            mock.patch.object(menubar, "icloud_entitlements", return_value=granted),
        ):
            menubar.build(bundle, identity="-", profile=profile, engine=engine)

        contents = bundle / "Contents"
        held = {str(path.relative_to(contents)) for folder in ("MacOS", "Resources") for path in (contents / folder).rglob("*") if path.is_file()}
        self.assertEqual(held, {
            "MacOS/Voice2Text", "MacOS/v2t", "Resources/AppIcon.icns", "Resources/mlx.bundle/default.metallib", "Resources/skills/one/SKILL.md",
        })
        self.assertTrue(os.access(contents / "MacOS" / "v2t", os.X_OK))
        microphone = {"com.apple.security.device.audio-input": True}
        # the engine is signed first, as signing the app seals it, and without what only the app's profile grants
        self.assertEqual(list(entitlements.items()), [("v2t", microphone), ("Voice2Text.app", microphone | granted)])
        self.assertEqual(commands, [["codesign", "--force", "--options", "runtime"]] * 2)

    def test_menubar_build_takes_the_signing_certificate_by_its_hash(self):
        sha = hashlib.sha1(self.CERTIFICATE).hexdigest()
        _bundle, signed = self._build_with_profile(self.DEVELOPER_ID_PROFILE, sha.lower())

        self.assertEqual(signed["com.apple.developer.icloud-container-environment"], "Production")
        self.assertEqual(signed["__command"][signed["__command"].index("--sign") + 1], sha.lower())

    def test_menubar_build_refuses_a_profile_that_does_not_fit(self):
        cases = {
            "another app": ({"com.apple.application-identifier": "TEAMID.com.other"}, "Developer ID Application: Someone (TEAMID)", "not com.lucharo.voice2text"),
            "another certificate": ({}, "Developer ID Application: Someone (TEAMID)", "does not list the certificate"),
            "no container": ({"com.apple.developer.icloud-container-identifiers": ["iCloud.other"]}, "Developer ID Application: Someone (TEAMID)", "container"),
            "no CloudKit": ({"com.apple.developer.icloud-services": ["CloudDocuments"]}, "Developer ID Application: Someone (TEAMID)", "CloudKit"),
            "development only": ({"com.apple.developer.icloud-container-environment": ["Development"]}, "Developer ID Application: Someone (TEAMID)", "Production"),
        }
        for name, (change, identity, message) in cases.items():
            certificates = [b"another certificate"] if name == "another certificate" else [self.CERTIFICATE]
            with self.subTest(name), self.assertRaisesRegex(SystemExit, message):
                self._build_with_profile(self.DEVELOPER_ID_PROFILE | change, identity, certificates)
            self.assertFalse((Path(self.tempdir.name) / "out" / "Voice2Text.app").exists(), name)

    def test_menubar_build_leaves_no_partial_bundle_when_signing_fails(self):
        bundle = Path(self.tempdir.name) / "out" / "Voice2Text.app"
        bundle.parent.mkdir()
        (bundle / "Contents").mkdir(parents=True)
        (bundle / "Contents" / "marker").write_text("previous build")

        def compile_then_fail(command, **_kwargs):
            if command[0] == "xcrun":
                Path(command[command.index("-o") + 1]).touch(mode=0o755)
                return mock.Mock(returncode=0)
            raise menubar.subprocess.CalledProcessError(1, command)

        with (
            mock.patch.object(menubar.sys, "platform", "darwin"),
            mock.patch.object(menubar.subprocess, "run", side_effect=compile_then_fail),
            self.assertRaises(menubar.subprocess.CalledProcessError),
        ):
            menubar.build(bundle, bake_paths=False, identity="-")

        self.assertEqual(sorted(p.name for p in (bundle / "Contents").iterdir()), ["marker"])
        self.assertEqual((bundle / "Contents" / "marker").read_text(), "previous build")
        self.assertEqual(sorted(p.name for p in bundle.parent.iterdir()), ["Voice2Text.app"])

    def test_menubar_app_path_prefers_the_cask_install(self):
        system = Path(self.tempdir.name) / "Applications"
        with mock.patch.object(menubar, "SYSTEM_APPLICATIONS", system):
            self.assertEqual(menubar.app_path(), menubar.user_app_path())

            executable = system / "Voice2Text.app" / "Contents" / "MacOS" / "Voice2Text"
            executable.parent.mkdir(parents=True)
            executable.touch()
            self.assertEqual(menubar.app_path(), system / "Voice2Text.app")

    def test_menubar_build_command_compiles_a_portable_bundle(self):
        output = io.StringIO()
        with (
            mock.patch.object(menubar, "build") as build,
            contextlib.redirect_stdout(output),
        ):
            build.return_value = Path(self.tempdir.name) / "Voice2Text.app"
            self.assertEqual(
                cli.cmd_menubar(["build", self.tempdir.name, "--identity", "Developer ID Application: X (T)", "--engine", "/engine"]),
                0,
            )

        build.assert_called_once_with(
            Path(self.tempdir.name) / "Voice2Text.app",
            bake_paths=False,
            identity="Developer ID Application: X (T)",
            profile=None,
            engine=Path("/engine"),
        )
        self.assertEqual(output.getvalue(), f"built {self.tempdir.name}/Voice2Text.app\n")

    def test_menubar_build_command_needs_a_destination(self):
        with (
            mock.patch.object(menubar, "build") as build,
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaises(SystemExit) as raised,
        ):
            cli.cmd_menubar(["build"])

        self.assertEqual(raised.exception.code, 2)
        build.assert_not_called()

    def test_menubar_prefers_a_stable_apple_development_signature(self):
        output = """\
  1) ABCDEF \"Apple Development: Developer (TEAMID)\"
  2) 123456 \"Apple Distribution: Developer (TEAMID)\"
     2 valid identities found
"""
        with mock.patch.object(
            menubar.subprocess,
            "run",
            return_value=mock.Mock(stdout=output),
        ):
            self.assertEqual(
                menubar.signing_identity(),
                "Apple Development: Developer (TEAMID)",
            )
        self.assertEqual(
            menubar.signing_flags("Apple Development: Developer (TEAMID)"),
            ["--options", "runtime"],
        )

    def test_menubar_prefers_developer_id_over_development_signature(self):
        output = """\
  1) ABCDEF \"Apple Development: Developer (TEAMID)\"
  2) 123456 \"Developer ID Application: Developer (TEAMID)\"
     2 valid identities found
"""
        with mock.patch.object(
            menubar.subprocess,
            "run",
            return_value=mock.Mock(stdout=output),
        ):
            self.assertEqual(
                menubar.signing_identity(),
                "Developer ID Application: Developer (TEAMID)",
            )
        self.assertEqual(
            menubar.signing_flags("Developer ID Application: Developer (TEAMID)"),
            ["--options", "runtime", "--timestamp"],
        )

    def test_launch_agent_keeps_one_warm_v2t_process(self):
        plist = Path(self.tempdir.name) / "com.lucharo.voice2text.plist"
        app_executable = (
            Path(self.tempdir.name) / "Voice2Text.app/Contents/MacOS/Voice2Text"
        )
        app_executable.parent.mkdir(parents=True)
        app_executable.touch()
        with (
            mock.patch.object(service, "plist_path", return_value=plist),
            mock.patch.object(menubar, "app_executable", return_value=app_executable),
            mock.patch.object(service, "loaded", return_value=False),
            mock.patch.object(service, "service_pid", return_value=None),
            mock.patch.object(service, "_launchctl") as launchctl,
            mock.patch.object(service.sys, "platform", "darwin"),
        ):
            service.install()

        data = plistlib.loads(plist.read_bytes())
        self.assertEqual(
            data["ProgramArguments"],
            [
                str(app_executable),
                "--start",
            ],
        )
        self.assertEqual(data["ProcessType"], "Interactive")
        self.assertTrue(data["RunAtLoad"])
        self.assertNotIn("KeepAlive", data)
        launchctl.assert_called_once_with("bootstrap", f"gui/{os.getuid()}", str(plist))

    def test_service_start_does_not_restart_a_healthy_process(self):
        plist = Path(self.tempdir.name) / "com.lucharo.voice2text.plist"
        plist.touch()
        with (
            mock.patch.object(service, "plist_path", return_value=plist),
            mock.patch.object(service, "service_pid", return_value=42),
            mock.patch.object(
                config, "read_status", return_value={"pid": 84, "state": "idle"}
            ),
            mock.patch.object(service, "_is_child", return_value=True),
            mock.patch.object(service, "_launchctl") as launchctl,
        ):
            service.start()

        launchctl.assert_not_called()

    def test_service_start_restarts_a_launchd_menu_with_no_engine(self):
        plist = Path(self.tempdir.name) / "com.lucharo.voice2text.plist"
        plist.touch()
        with (
            mock.patch.object(service, "plist_path", return_value=plist),
            mock.patch.object(service, "service_pid", return_value=42),
            mock.patch.object(service, "engine_ready", side_effect=[False, True]),
            mock.patch.object(config, "running_pid", return_value=None),
            mock.patch.object(service, "owned_engine_pid", return_value=None),
            mock.patch.object(config, "clear_last_error"),
            mock.patch.object(service, "stop") as stop,
            mock.patch.object(service, "_launchctl") as launchctl,
        ):
            service.start()

        stop.assert_called_once()
        launchctl.assert_called_once_with("kickstart", service.target())

    def test_service_start_waits_for_a_prelock_child(self):
        plist = Path(self.tempdir.name) / "com.lucharo.voice2text.plist"
        plist.touch()
        with (
            mock.patch.object(service, "plist_path", return_value=plist),
            mock.patch.object(service, "service_pid", return_value=42),
            mock.patch.object(service, "engine_ready", side_effect=[False, True]),
            mock.patch.object(config, "running_pid", return_value=None),
            mock.patch.object(service, "owned_engine_pid", return_value=84),
            mock.patch.object(service, "_launchctl") as launchctl,
        ):
            service.start()

        launchctl.assert_not_called()

    def test_service_start_waits_until_models_are_ready(self):
        plist = Path(self.tempdir.name) / "com.lucharo.voice2text.plist"
        plist.touch()
        statuses = [
            {"pid": 84, "state": "loading-stt"},
            {"pid": 84, "state": "idle"},
        ]
        with (
            mock.patch.object(service, "plist_path", return_value=plist),
            mock.patch.object(service, "service_pid", return_value=42),
            mock.patch.object(config, "running_pid", return_value=84),
            mock.patch.object(service, "_is_child", return_value=True),
            mock.patch.object(config, "read_status", side_effect=statuses) as status,
        ):
            service.start()

        self.assertEqual(status.call_count, 2)

    def test_service_does_not_accept_an_external_ready_engine(self):
        with (
            mock.patch.object(
                config, "read_status", return_value={"pid": 84, "state": "idle"}
            ),
            mock.patch.object(service, "_is_child", return_value=False),
        ):
            self.assertFalse(service.engine_ready(42))

    def test_service_start_rejects_an_external_engine(self):
        plist = Path(self.tempdir.name) / "com.lucharo.voice2text.plist"
        plist.touch()
        with (
            mock.patch.object(service, "plist_path", return_value=plist),
            mock.patch.object(service, "service_pid", return_value=42),
            mock.patch.object(service, "engine_ready", return_value=False),
            mock.patch.object(config, "running_pid", return_value=84),
            mock.patch.object(service, "_is_child", return_value=False),
        ):
            with self.assertRaisesRegex(SystemExit, "outside the login service"):
                service.start()

    def test_service_status_reports_an_external_engine_honestly(self):
        plist = Path(self.tempdir.name) / "com.lucharo.voice2text.plist"
        plist.touch()
        with (
            mock.patch.object(service, "plist_path", return_value=plist),
            mock.patch.object(service, "service_pid", return_value=42),
            mock.patch.object(config, "running_pid", return_value=84),
            mock.patch.object(service, "_is_child", return_value=False),
        ):
            self.assertEqual(
                service.status(),
                "menu running; v2t is running outside the login service",
            )

    def test_service_start_clears_a_stale_error_before_bootstrap(self):
        plist = Path(self.tempdir.name) / "com.lucharo.voice2text.plist"
        plist.touch()
        with (
            mock.patch.object(service, "plist_path", return_value=plist),
            mock.patch.object(service, "service_pid", side_effect=[None, 42, 42]),
            mock.patch.object(service.menubar, "running", return_value=False),
            mock.patch.object(config, "running_pid", return_value=None),
            mock.patch.object(service, "loaded", return_value=True),
            mock.patch.object(service, "engine_ready", side_effect=[False, True]),
            mock.patch.object(config, "clear_last_error") as clear_error,
            mock.patch.object(config, "read_last_error", return_value=""),
            mock.patch.object(service, "_launchctl"),
            mock.patch.object(service.time, "sleep"),
        ):
            service.start()

        clear_error.assert_called_once()

    def test_service_stop_waits_for_menu_and_engine_to_exit(self):
        with (
            mock.patch.object(service, "service_pid", side_effect=[42, None]),
            mock.patch.object(service, "owned_engine_pid", return_value=None),
            mock.patch.object(service, "_launchctl") as launchctl,
        ):
            service.stop()

        launchctl.assert_called_once_with("kill", "SIGTERM", service.target())

    def test_service_finds_its_child_before_engine_status_exists(self):
        with (
            mock.patch.object(config, "running_pid", return_value=None),
            mock.patch.object(
                service.subprocess,
                "run",
                return_value=mock.Mock(stdout="84\n", returncode=0),
            ) as run,
        ):
            self.assertEqual(service.owned_engine_pid(42), 84)

        run.assert_called_once_with(
            ["pgrep", "-P", "42"],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_service_stop_waits_only_for_its_owned_engine(self):
        with (
            mock.patch.object(service, "service_pid", side_effect=[42, None]),
            mock.patch.object(service, "owned_engine_pid", return_value=84),
            mock.patch.object(service, "_pid_alive", side_effect=[True, False]),
            mock.patch.object(service.os, "kill") as kill,
            mock.patch.object(service, "_launchctl") as launchctl,
            mock.patch.object(service.time, "sleep"),
        ):
            service.stop()

        kill.assert_called_once_with(84, signal.SIGTERM)
        launchctl.assert_called_once_with("kill", "SIGTERM", service.target())

    def test_service_preserves_an_external_engine(self):
        with (
            mock.patch.object(service, "service_pid", side_effect=[42, None]),
            mock.patch.object(service, "owned_engine_pid", return_value=None),
            mock.patch.object(service.os, "kill") as kill,
            mock.patch.object(service, "_launchctl"),
        ):
            service.stop()

        kill.assert_not_called()

    def test_service_stop_does_not_force_an_engine_already_stopping(self):
        with (
            mock.patch.object(service, "service_pid", side_effect=[42, None]),
            mock.patch.object(service, "owned_engine_pid", return_value=84),
            mock.patch.object(
                config, "read_status", return_value={"pid": 84, "state": "stopping"}
            ),
            mock.patch.object(service, "_pid_alive", side_effect=[True, False]),
            mock.patch.object(service.os, "kill") as kill,
            mock.patch.object(service, "_launchctl"),
            mock.patch.object(service.time, "sleep"),
        ):
            service.stop()

        kill.assert_not_called()

    def test_service_stop_tolerates_engine_exit_before_signal(self):
        with (
            mock.patch.object(service, "service_pid", side_effect=[42, None]),
            mock.patch.object(service, "owned_engine_pid", return_value=84),
            mock.patch.object(config, "read_status", return_value=None),
            mock.patch.object(service, "_pid_alive", return_value=False),
            mock.patch.object(service.os, "kill", side_effect=ProcessLookupError),
            mock.patch.object(service, "_launchctl"),
        ):
            service.stop()

    def test_stop_reports_graceful_shutdown_honestly(self):
        output = io.StringIO()
        with (
            mock.patch.object(config, "running_pid", return_value=42),
            mock.patch.object(cli.os, "kill") as kill,
            contextlib.redirect_stdout(output),
        ):
            cli.cmd_stop([])

        kill.assert_called_once_with(42, signal.SIGTERM)
        self.assertEqual(output.getvalue(), "stopping v2t (pid 42)\n")

    def test_force_stop_uses_sigkill(self):
        with (
            mock.patch.object(config, "running_pid", return_value=42),
            mock.patch.object(cli.os, "kill") as kill,
            contextlib.redirect_stdout(io.StringIO()),
        ):
            cli.cmd_stop(["--force"])

        kill.assert_called_once_with(42, signal.SIGKILL)

    def _audio_file(self, name: str = "memo.opus") -> Path:
        path = Path(self.tempdir.name) / name
        path.write_bytes(b"not really audio; the backend is mocked")
        return path

    def _transcribe(self, argv: list[str], stt, cleaner=None) -> str:
        """Run `v2t transcribe` with both backends mocked; returns stdout."""
        output = io.StringIO()
        with (
            mock.patch.object(backends, "make_stt", return_value=stt),
            mock.patch.object(
                backends, "make_cleanup", return_value=cleaner
            ) as make_cleanup,
            mock.patch.object(cli, "_audio_seconds", return_value=10.0),
            contextlib.redirect_stdout(output),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            self.assertEqual(cli.cmd_transcribe(argv), 0)
        self.make_cleanup = make_cleanup
        return output.getvalue()

    def test_transcribe_joins_spelled_acronyms(self):
        stt = mock.Mock(transcribe=mock.Mock(return_value="see the F A Q page"))

        text = self._transcribe([str(self._audio_file())], stt)

        self.assertEqual(text, "see the FAQ page\n")

    def test_transcribe_is_verbatim_and_loads_no_cleaner_by_default(self):
        path = self._audio_file()
        stt = mock.Mock(transcribe=mock.Mock(return_value="hey um there"))

        text = self._transcribe([str(path)], stt)

        self.assertEqual(text, "hey um there\n")
        stt.transcribe.assert_called_once_with(str(path))
        self.make_cleanup.assert_not_called()

    def test_transcribe_mode_flag_turns_the_cleanup_pass_on(self):
        path = self._audio_file()
        stt = mock.Mock(transcribe=mock.Mock(return_value="hey um there"))
        cleaner = mock.Mock(
            model_id="cleaner",
            cleanup=mock.Mock(return_value=("Hey, there.", 0.1, 0.4)),
        )

        text = self._transcribe(["--casual", str(path)], stt, cleaner)

        self.assertEqual(text, "Hey, there.\n")
        cleaner.cleanup.assert_called_once_with("hey um there", "casual")

    def test_transcribe_keeps_the_raw_text_when_cleanup_fails(self):
        path = self._audio_file()
        stt = mock.Mock(transcribe=mock.Mock(return_value="hey um there"))
        cleaner = mock.Mock(
            model_id="cleaner", cleanup=mock.Mock(side_effect=RuntimeError("no model"))
        )

        text = self._transcribe(["--clean", str(path)], stt, cleaner)

        self.assertEqual(text, "hey um there\n")

    def test_transcribe_labels_each_file_when_given_several(self):
        first, second = self._audio_file("a.opus"), self._audio_file("b.m4a")
        stt = mock.Mock(transcribe=mock.Mock(side_effect=["one", "two"]))

        text = self._transcribe([str(first), str(second)], stt)

        self.assertEqual(text, "# a.opus\none\n\n# b.m4a\ntwo\n")

    def test_transcribe_records_each_file_in_history(self):
        path = self._audio_file()
        stt = mock.Mock(transcribe=mock.Mock(return_value="hey um there"))

        self._transcribe([str(path)], stt)

        record = config.read_history()[-1]
        self.assertEqual(
            record,
            {
                "id": record["id"],
                "ts": record["ts"],
                "trigger": "file",
                "source": str(path),
                "audio_s": 10.0,
                "backend": "parakeet-coreml",
                "model": backends.ParakeetCoreMLSTT.default_model,
                "mode": "casual",
                "stt_s": record["stt_s"],
                "cleanup_s": 0.0,
                "replacements": 0,
                "raw": "hey um there",
                "clean": "hey um there",
                "outcome": "printed",
                "host": record["host"],
                "version": record["version"],
            },
        )

    def test_transcribe_writes_no_history_when_the_user_turned_it_off(self):
        config.write_config("[behavior]\nsave_history = false\n")
        stt = mock.Mock(transcribe=mock.Mock(return_value="hey um there"))

        self._transcribe([str(self._audio_file())], stt)

        self.assertFalse(config.history_path().exists())

    def test_transcribe_rejects_a_missing_file_before_loading_a_model(self):
        missing = str(Path(self.tempdir.name) / "gone.wav")

        with (
            mock.patch.object(backends, "make_stt") as make_stt,
            self.assertRaises(SystemExit),
        ):
            cli.cmd_transcribe([missing])

        make_stt.assert_not_called()

    def test_cleanup_modes_are_mutually_exclusive(self):
        with (
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaises(SystemExit),
        ):
            cli.cmd_run(["--casual", "--strict"])

    def _patch_release_cache(self) -> mock.Mock:
        """MLX's cache release, which needs mlx (absent on Linux CI)."""
        patcher = mock.patch.object(backends, "release_cache")
        self.addCleanup(patcher.stop)
        return patcher.start()

    def test_mlx_cleanup_hands_back_its_buffers_after_each_call_even_a_failed_one(self):
        cleaner = self._mlx_cleaner(["Hello there."])

        cleaner.cleanup("hello there", "casual")
        self.release.assert_called_once_with()
        cleaner._decode = mock.Mock(side_effect=RuntimeError("metal"))
        with self.assertRaises(RuntimeError):
            cleaner.cleanup("hello there", "casual")

        self.assertEqual(self.release.call_count, 2)

    def _mlx_cleaner(self, replies):
        """An MLXCleanup with the model mocked: each call decodes the next reply.

        Tokens are words here: the tokenizer splits and joins on spaces.
        """
        cleaner = object.__new__(backends.MLXCleanup)
        self.release = self._patch_release_cache()
        cleaner.model = object()
        cleaner.tokenizer = mock.Mock()
        cleaner.tokenizer.apply_chat_template.return_value = "prompt"
        cleaner.tokenizer.encode.side_effect = lambda text: text.split()
        cleaner.tokenizer.decode.side_effect = " ".join
        cleaner.last_stats = {}
        queue_ = list(replies)

        def decode(_prompt, _mode, _source, max_tokens):
            reply = queue_.pop(0)
            if reply is None:  # loops forever: runs into max_tokens
                return ["word"] * max_tokens, 0.0
            return reply.split(" "), 0.0

        cleaner._decode = decode
        return cleaner

    def test_casual_length_guard_does_not_count_fillers_and_repeats_the_model_may_drop(self):
        raw = "uh so so we have uh we deliver on on it um"
        clean = "So we have, we deliver on it."

        # 7 of 12 words is under casual's 0.75 floor; 7 of the 7 that are not fillers or repeats is not
        self.assertEqual(backends.droppable_words(raw), 5)
        self.assertTrue(backends.within_length_guard(raw, clean, "casual"))
        self.assertFalse(backends.within_length_guard(raw, clean, "strict"), "strict counts every word")
        self.assertFalse(backends.within_length_guard("we have set a clear course and deliver it", "We have set.", "casual"))
        # the ceiling still counts every word: keeping the fillers and only punctuating passes
        self.assertTrue(backends.within_length_guard("hmm ah we need help", "Hmm, ah, we need help.", "casual"))

    def test_a_cleanup_that_drops_only_fillers_and_repeats_is_pasted_as_cleaned(self):
        cleaner = self._mlx_cleaner(["So we have, we deliver on it."])

        text, _ttft, _total = cleaner.cleanup("uh so so we have uh we deliver on on it um", "casual")

        self.assertEqual(text, "So we have, we deliver on it.")
        self.assertEqual(cleaner.last_stats["guarded"], 0)

    def test_cleanup_keeps_the_raw_chunk_when_the_model_hits_its_token_limit(self):
        cleaner = self._mlx_cleaner([None])

        text, _ttft, _total = cleaner.cleanup("hello um there friend", "casual")

        self.assertEqual(text, "hello um there friend")
        self.assertEqual(cleaner.last_stats, {"chunks": 1, "guarded": 0, "limited": 1, "restored": 0, "reverted": 0, "removed": 0})

    def test_cleanup_keeps_the_raw_chunk_when_the_output_length_drifts(self):
        raw = "so um I think we should ship the migration on friday and watch the error rates"
        cleaner = self._mlx_cleaner(["Ship it Friday."])

        text, _ttft, _total = cleaner.cleanup(raw, "casual")

        self.assertEqual(text, raw)
        self.assertEqual(cleaner.last_stats["guarded"], 1)

    def test_cleanup_accepts_a_faithful_rewrite(self):
        raw = "so um I think we should ship the migration on friday"
        cleaner = self._mlx_cleaner(
            ["So, I think we should ship the migration on Friday."]
        )

        text, ttft, total = cleaner.cleanup(raw, "casual")

        self.assertEqual(text, "So, I think we should ship the migration on Friday.")
        self.assertIsNotNone(ttft)
        self.assertGreaterEqual(total, ttft)
        self.assertEqual(cleaner.last_stats, {"chunks": 1, "guarded": 0, "limited": 0, "restored": 0, "reverted": 0, "removed": 0})

    def test_prefetch_reads_the_memory_of_the_arrays_a_cleanup_reads(self):
        """#168: the cleanup model's prefetch finds each array's memory through the buffer
        protocol and reads every page of it, on a thread of its own."""
        weights = np.arange(3 * 16384, dtype=np.uint8)
        cache = np.zeros(7, dtype=np.float32)
        spans = backends.buffer_spans([weights, cache])
        self.assertEqual(spans, [(weights.ctypes.data, weights.nbytes), (cache.ctypes.data, 28)])
        self.assertEqual(backends.touch_pages(spans), weights.nbytes + 28)
        # a KV cache's state is a slice of a larger buffer: every head's rows are spanned
        buffer = np.zeros((1, 4, 256, 8), dtype=np.float32)
        keys = buffer[..., :10, :]
        self.assertEqual(backends.buffer_spans([keys]),
                         [(buffer.ctypes.data, (3 * 256 * 8 + 9 * 8 + 8) * 4)])

        cleaner = backends.MLXCleanup.__new__(backends.MLXCleanup)
        cleaner._pages = ([weights, cache], spans)
        with mock.patch.object(backends, "touch_pages", wraps=backends.touch_pages) as touch:
            cleaner.prefetch()
            cleaner._prefetching.join(5)
        touch.assert_called_once_with(spans)

    def test_prefetch_faults_in_spans_with_pages_out_without_the_gil_and_skips_the_rest(self):
        """#168: pages out (mincore) are brought back by mlock then munlock, calls ctypes makes
        without the GIL; a span already in memory is left alone; a refused mlock falls back
        to reading each page."""
        page = backends.mmap.PAGESIZE
        resident = np.zeros(2 * page, dtype=np.uint8)
        swapped = np.zeros(3 * page, dtype=np.uint8)
        refused = np.zeros(page, dtype=np.uint8)
        out = {swapped.ctypes.data - swapped.ctypes.data % page, refused.ctypes.data - refused.ctypes.data % page}
        calls = []

        class Libc:
            def mincore(self, start, length, flags):
                ctypes.memset(flags, 0 if start in out else 1, len(flags.raw))
                return 0

            def mlock(self, start, length):
                calls.append(("mlock", start, length))
                return -1 if start == refused.ctypes.data - refused.ctypes.data % page else 0

            def munlock(self, start, length):
                calls.append(("munlock", start, length))
                return 0

        spans = backends.buffer_spans([resident, swapped, refused])
        with mock.patch.object(backends, "_libc", Libc()):
            covered = backends.touch_pages(spans)

        self.assertEqual(covered, resident.nbytes + swapped.nbytes + refused.nbytes)
        start = swapped.ctypes.data - swapped.ctypes.data % page
        length = swapped.ctypes.data + swapped.nbytes - start
        self.assertEqual(calls, [("mlock", start, length), ("munlock", start, length),
                                 ("mlock", refused.ctypes.data - refused.ctypes.data % page,
                                  refused.ctypes.data + page - (refused.ctypes.data - refused.ctypes.data % page))])

    def test_keep_spoken_words_holds_each_edit_to_what_was_said(self):
        cases = [
            # a number in digits stays; a word changed beside it comes back
            ("send three red boxes tomorrow", "Send 3 blue boxes tomorrow.", "Send 3 red boxes tomorrow."),
            ("it says twenty five percent", "It said 25%.", "It says 25%."),
            ("send three red boxes tomorrow", "Send 3 boxes tomorrow.", "Send three red boxes tomorrow."),
            ("she says", "She said.", "She says."),
            ("ship it", "Ship it to Claude.", "Ship it."),
            ("we think it is", "We think it's.", "We think it is."),
            # a dictionary word fixes one misheard word, not the phrase it swallowed
            ("send clod the report today", "Send Claude today.", "Send clod the report today."),
            ("clock code is great", "Claude Code is great.", "Claude Code is great."),
            ("she leaves clod stays", "She left. Claude stays.", "She leaves. Claude stays."),
            ("send clod one today", "Send Claude today.", "Send clod one today."),
            # one of a repeated word the cleanup dropped whole comes back
            ("I can can attend on Friday", "I attend on Friday.", "I can attend on Friday."),
            # words put back at the end go before the full stop, capitals kept
            ("send it to me please", "Send it to me.", "Send it to me please."),
            ("it is fine", "It's fine.", "It is fine."),
            # dictionary words are the cleanup's to write
            ("we met clod yesterday", "We met Claude yesterday.", "We met Claude yesterday."),
        ]
        for raw, clean, expected in cases:
            with self.subTest(raw=raw):
                text, _counts = backends.keep_spoken_words(raw, clean, ["Claude", "Claude Code"])
                self.assertEqual(text, expected)

    def test_keep_spoken_words_keeps_a_numbers_sign_point_currency_and_unit(self):
        # (#315) a number the dictation has in digits keeps its sign, point, currency and unit, and a
        # unit or sign word goes only when the written number carries it, in both modes
        cases = [
            ("take 1.5 milligrams", "Take 15 milligrams.", "Take 1.5 milligrams."),
            ("it is -40 degrees", "It is 40 degrees.", "It is -40 degrees."),
            ("it costs €50", "It costs $50.", "It costs €50."),
            ("half is 1/2", "Half is 12.", "Half is 1/2."),
            ("it costs 53 cents", "It costs $53.", "It costs 53 cents."),
            ("it is minus 40 degrees", "It is 40 degrees.", "It is minus 40 degrees."),
            ("about 50 percent", "About 50.", "About 50 percent."),
            ("meet at 3 pm", "Meet at 3.", "Meet at 3 pm."),
            ("it costs 50 euros", "It costs $50.", "It costs 50 euros."),
            ("about fifty percent", "About 50.", "About fifty percent."),
            ("meet at three pm", "Meet at 3.", "Meet at three pm."),
            ("it costs fifty euros", "It costs $50.", "It costs fifty euros."),
            ("one cent", "$1.", "one cent."),
            ("fifty pence", "$0.50.", "fifty pence."),
            ("fifty three cents", "£0.53.", "fifty three cents."),
            # ... and every way of writing the same amount stays
            ("take 1.5 milligrams", "Take 1.5 milligrams.", "Take 1.5 milligrams."),
            ("it costs 53 cents", "It costs $0.53.", "It costs $0.53."),
            ("it costs 53 cents", "It costs 53¢.", "It costs 53¢."),
            ("it is minus 40", "It is -40.", "It is -40."),
            ("it costs 40 dollars", "It costs $40.", "It costs $40."),
            ("we sold 2,500", "We sold 2500.", "We sold 2500."),
            ("about fifty percent", "About 50%.", "About 50%."),
            ("about fifty per cent", "About 50%.", "About 50%."),
            ("meet at three pm", "Meet at 3pm.", "Meet at 3pm."),
            ("meet at three pm", "Meet at 3 p.m.", "Meet at 3 p.m."),
            ("it costs fifty euros", "It costs €50.", "It costs €50."),
            ("one cent", "1¢.", "1¢."),
            ("fifty pence", "£0.50.", "£0.50."),
        ]
        for disfluencies in (False, True):
            for raw, clean, expected in cases:
                with self.subTest(raw=raw, clean=clean, disfluencies=disfluencies):
                    text, _counts = backends.keep_spoken_words(raw, clean, disfluencies=disfluencies)
                    self.assertEqual(text, expected)
            # a hyphen after a letter is no minus: a dictionary term only re-punctuated stays
            for raw, clean in (("ask GPT4", "Ask GPT-4."), ("the COVID19 data", "The COVID-19 data.")):
                with self.subTest(raw=raw, disfluencies=disfluencies):
                    text, _counts = backends.keep_spoken_words(raw, clean, ["GPT-4", "COVID-19"], disfluencies=disfluencies)
                    self.assertEqual(text, clean)

    def test_keep_spoken_words_keeps_a_number_in_digits_only_with_the_value_said(self):
        # (#258) the number words come back when the digits say another amount
        cases = [
            ("fifty three cents", "82 cents.", "fifty three cents."),
            ("thirty nine employees", "40 employees.", "thirty nine employees."),
            ("five hundred", "5 00.", "five hundred."),
            ("fifty three", "50 3.", "fifty three."),
            ("one hundred and five", "100 5.", "one hundred and five."),
            ("forty degrees", "-40 degrees.", "forty degrees."),
            ("minus forty degrees", "40 degrees.", "minus forty degrees."),
            ("fifty three cents", "0.53 cents.", "fifty three cents."),
            ("one dollar and fifty cents", "$1.60.", "one dollar and fifty cents."),
            ("buy a ticket", "Buy 1 ticket.", "Buy a ticket."),
            ("fifty three cents", "$53.", "fifty three cents."),
            ("fifty three cents", "$0.53 cents.", "fifty three cents."),
            ("one dollar and fifty dollars", "$1.50.", "one dollar and fifty dollars."),
            ("one dollar and fifty cents", "$1.50 cents.", "one dollar and fifty cents."),
            ("the twenty second of may", "The 20th of May.", "The twenty second of May."),
            ("set a twenty second timeout", "Set a 22s timeout.", "Set a twenty second timeout."),
            ("fifty three cents", "$0.53\u00a2.", "fifty three cents."),
            ("fifty three cents", "US$53.", "Fifty three cents."),
            ("the balance is forty dollars today", "The balance is -US$40 today.", "The balance is forty dollars today."),
            ("one dollar and fifty cents", "$1+$50.", "one dollar and fifty cents."),
            ("the balance is forty dollars today", "The balance is US$-40 today.", "The balance is forty dollars today."),
            ("we ranked first and second", "We ranked 1st.", "We ranked first and second."),
            ("wait one second", "Wait 12th.", "Wait one second."),
            ("the twenty second of may", "The 20 of May.", "The twenty second of May."),
            ("one dollar and fifty cents", "1.50\u00a2.", "one dollar and fifty cents."),
            ("one point five litres", "1:5 litres.", "one point five litres."),
            ("fifty three dollars", "53\u00a2.", "fifty three dollars."),
            ("wait one second", "Wait 12s.", "Wait one second."),
            ("I have one dollar and fifty employees", "I have $1.50 employees.", "I have one dollar and fifty employees."),
            # ... and stay in every way a number is written for the words said
            ("fifty three cents", "53 cents.", "53 cents."),
            ("fifty three cents", "$0.53.", "$0.53."),
            ("fifty three cents", "53\u00a2.", "53\u00a2."),
            ("the pr three five nine merged", "The PR #359 merged.", "The PR #359 merged."),
            ("nineteen eighty four", "1984.", "1984."),
            ("two oh four", "204.", "204."),
            ("three thirty", "3:30.", "3:30."),
            ("at three o'clock", "At 3:00.", "At 3:00."),
            ("use model five point one", "Use model 5.1.", "Use model 5.1."),
            ("five point one point two", "5.1.2.", "5.1.2."),
            ("it says twenty five percent", "It said 25%.", "It says 25%."),
            ("we paid twenty five dollars", "We paid $25.", "We paid $25."),
            ("two thousand five hundred", "2,500.", "2,500."),
            ("two million dollars", "$2M.", "$2M."),
            ("minus forty degrees", "-40 degrees.", "-40 degrees."),
            ("minus forty degrees", "minus 40 degrees.", "minus 40 degrees."),
            ("one point five million", "$1,500,000.", "$1,500,000."),
            ("one dollar and fifty cents", "$1.50.", "$1.50."),
            ("one trillion", "1,000,000,000,000.", "1,000,000,000,000."),
            ("wait one second", "Wait 1s.", "Wait 1s."),
            ("set a twenty second timeout", "Set a 20s timeout.", "Set a 20s timeout."),
            ("the twenty second of may", "The 22nd of May.", "The 22nd of May."),
            ("the second of may", "The 2nd of May.", "The 2nd of May."),
            ("the twenty first century", "The 21st century.", "The 21st century."),
            ("send three three boxes", "Send 3 boxes.", "Send 3 boxes."),
            ("ask gpt four for help", "Ask GPT-4 for help.", "Ask GPT-4 for help."),
        ]
        for raw, clean, expected in cases:
            for disfluencies in (False, True):
                with self.subTest(raw=raw, clean=clean, disfluencies=disfluencies):
                    text, _counts = backends.keep_spoken_words(raw, clean, ["GPT-4"], disfluencies=disfluencies)
                    self.assertEqual(text, expected)

    def test_keep_spoken_words_with_disfluencies_lets_like_go_before_an_amount(self):
        cases = [
            ("I was running like 15 miles a day", "I was running 15 miles a day.", "I was running 15 miles a day."),
            ("it's been like almost 10 years", "It's been almost 10 years.", "It's been almost 10 years."),
            ("it took like a hundred years", "It took a hundred years.", "It took a hundred years."),
            ("it took like a hundred tries", "It took a hundred tries.", "It took like a hundred tries."),
            ("it took like one point five hours", "It took one point five hours.", "It took one point five hours."),
            ("it took like two and a half hours", "It took two and a half hours.", "It took two and a half hours."),
            ("I'm feeling like a million bucks", "I'm feeling a million bucks.", "I'm feeling like a million bucks."),
            ("What was dating like a hundred years ago?", "What was dating a hundred years ago?",
             "What was dating like a hundred years ago?"),
            ("Each minute has been like a hundred years.", "Each minute has been a hundred years.",
             "Each minute has been like a hundred years."),
            ("it has been like ten years", "It has been ten years.", "It has been ten years."),
            ("He's spending like a million dollars total is nothing", "He's spending a million dollars total is nothing.",
             "He's spending like a million dollars total is nothing."),
            ("He's spending like a million dollars a year is nothing", "He's spending a million dollars a year is nothing.",
             "He's spending like a million dollars a year is nothing."),
            ("What's it been like ten years since you left?", "What's it been ten years since you left?",
             "What's it been like ten years since you left?"),
            ("He's talking like a million dollars is nothing", "He's talking a million dollars is nothing.",
             "He's talking like a million dollars is nothing."),
            ("since it's been like almost 10 years since graduation", "Since it's been almost 10 years since graduation.",
             "Since it's been like almost 10 years since graduation."),
            ("it's been like almost 10 years.", "It's been almost 10 years.", "It's been almost 10 years."),
            ("They are fighting like two children", "They are fighting two children.", "They are fighting like two children."),
            ("They have been like two peas in a pod", "They have been two peas in a pod.",
             "They have been like two peas in a pod."),
            ("there were like a hundred people", "There were a hundred people.", "There were like a hundred people."),
            # "like" kept: a comparison, a verb, or an approximator with no amount after it
            ("what people like about it", "What people about it.", "What people like about it."),
            ("I'd like two coffees", "I'd two coffees.", "I'd like two coffees."),
            ("the kids like five minutes of TV", "The kids five minutes of TV.", "The kids like five minutes of TV."),
            ("I would also like two coffees", "I would also two coffees.", "I would also like two coffees."),
            ("Does it like two scoops?", "Does it two scoops?", "Does it like two scoops?"),
            ("They behaved like two children", "They behaved two children.", "They behaved like two children."),
            ("Like two of my posts", "Two of my posts.", "Like two of my posts."),
            ("They are like two peas in a pod", "They are two peas in a pod.", "They are like two peas in a pod."),
            ("The drones flew by like two birds", "The drones flew by two birds.", "The drones flew by like two birds."),
            ("Does your sibling like two scoops?", "Does your sibling two scoops?", "Does your sibling like two scoops?"),
            ("it was like a dream", "It was a dream.", "It was like a dream."),
            ("it tastes like 7up", "It tastes 7up.", "It tastes like 7up."),
        ]
        # which words come back, not their case: a word put back before a capitalised one leaves that capital
        # ("Like Two of my posts."), as the guard does for any word put back at a sentence start
        for raw, clean, expected in cases:
            with self.subTest(raw=raw):
                text, _counts = backends.keep_spoken_words(raw, clean, disfluencies=True)
                self.assertEqual(text.lower(), expected.lower())

    def test_like_before_an_amount_fires_only_in_its_closed_template(self):
        # (#263) every (word before "like", word after the unit) pair the rule allows, and one step outside
        # each list: the rule never fires outside the closed lists, so a meaningful "like" can only be lost
        # in a pair listed here
        def drops(before: str, after: str) -> bool:
            words = f"we {before} like two hours {after}".split() if after else f"we {before} like two hours".split()
            return backends.DisfluencyPlan(words)._amount_like(2)

        for before in backends.LIKE_AMOUNT_AFTER - {"been"}:
            for after in ["", *(f"{r} week" for r in backends.LIKE_RATE)]:
                with self.subTest(before=before, after=after):
                    self.assertTrue(drops(before, after))
            for after in [*"is was and of now later that the or ago late since total".split(), "a year is", "a"]:
                with self.subTest(before=before, after=after):
                    self.assertFalse(drops(before, after))
        for before in "like kids it them would also behaved talking feeling acting by in are is".split():
            with self.subTest(before=before):
                self.assertFalse(drops(before, ""))
        for lead in [*backends.LIKE_BEEN_AFTER, "it has", "it had"]:
            words = f"{lead} been like two hours".split()
            self.assertTrue(backends.DisfluencyPlan(words)._amount_like(len(words) - 3), lead)
        for lead in "we has each minute has they".split(","):
            words = f"{lead} been like two hours".split()
            self.assertFalse(backends.DisfluencyPlan(words)._amount_like(len(words) - 3), lead)
        for verb in backends.LIKE_ING_VERBS:
            plan = backends.DisfluencyPlan(f"I'm {verb} like two hours".split())
            self.assertTrue(plan._amount_like(2), verb)
            self.assertFalse(backends.DisfluencyPlan(f"your {verb} like two hours".split())._amount_like(2), verb)

    def test_keep_spoken_words_keeps_a_dictionary_word_only_for_a_similar_spoken_word(self):
        vocabulary = ["Claude", "Claude Code", "Codex", "GPT-4", "5.1"]
        # (a word put back takes the capital of the cleaned word it replaces)
        cases = [
            # a misheard name fixed, one for one, also with a number in it or said twice
            ("ask codecs and clot", "Ask Codex and Claude.", "Ask Codex and Claude."),
            ("ask gpt four for help", "Ask GPT-4 for help.", "Ask GPT-4 for help."),
            ("please ask clot clot about it", "Please ask Claude about it.", "Please ask Claude about it."),
            # a dictionary term in digits for the number words said
            ("use model five point one", "Use model 5.1.", "Use model 5.1."),
            # a dictionary word swapped in for an unrelated word, or for a filler (#89: mid-sentence stays lowercase)
            ("we met him yesterday", "We met Claude yesterday.", "We met him yesterday."),
            ("uh at a good size", "Codex at a good size.", "Uh at a good size."),
            ("she left. him too", "She left. Claude too.", "She left. Him too."),
            ("she left? him too", "She left? Claude too.", "She left? Him too."),
            ("she left! him too", "She left! Claude too.", "She left! Him too."),
            ('she said "done." him', 'She said "done." Claude.', 'She said "done." Him.'),
            ("she leaves him", "She left. Claude.", "She leaves. Him."),
            ("she leaves him", "She left, Claude.", "She leaves, him."),
            # dictionary words recited beside the word they replace
            ("ship it on friday", "Ship Claude Code Codex on Friday.", "Ship it on Friday."),
            ("ask clot today", "Ask Claude Codex today.", "Ask clot today."),
            # (#90) numbers, digit-bearing dictionary terms, and bare "#" require spoken backing, used once
            ("please send clod reports", "Please send 5 Claude reports.", "Please send clod reports."),
            ("please send clod reports", "Please send Claude GPT-4 reports.", "Please send clod reports."),
            ("please send clod reports", "Please send GPT-4 Claude reports.", "Please send clod reports."),
            ("please send clod reports", "Please send Claude 5.1 reports.", "Please send clod reports."),
            ("please send four reports", "Please send 4 GPT-4 reports.", "Please send four reports."),
            ("please send four reports", "Please send GPT-4 GPT-4 reports.", "Please send four reports."),
            ("please send four reports", "Please send GPT-4 reports.", "Please send four reports."),
            ("ask gpt four", "Ask GPT-4 4.", "Ask gpt four."),
            ("ask gpt four", "Ask GPT-4 GPT-4.", "Ask gpt four."),
            ("ask gpt five", "Ask GPT-4 5.", "Ask gpt five."),
            ("ask gpt", "Ask GPT-4.", "Ask gpt."),
            ("please send clod reports", "Please send # Claude reports.", "Please send clod reports."),
            ("please send five reports", "Please send # 5 reports.", "Please send five reports."),
            ("ask gpt four five", "Ask GPT-4 5.", "Ask GPT-4 5."),
        ]
        for raw, clean, expected in cases:
            for disfluencies in (False, True):
                with self.subTest(raw=raw, clean=clean, disfluencies=disfluencies):
                    text, _counts = backends.keep_spoken_words(raw, clean, vocabulary, disfluencies=disfluencies)
                    self.assertEqual(text, expected)
        # without a dictionary entry, stray letters around digits are rejected too
        for disfluencies in (False, True):
            text, _counts = backends.keep_spoken_words("ask four", "Ask GPT-4.", [], disfluencies=disfluencies)
            self.assertEqual(text, "Ask four.")

    def test_keep_spoken_words_with_disfluencies_lets_restarts_fillers_and_retractions_go(self):
        cases = [
            # a restart, also when the alignment puts the repeat after the dropped words
            ("Can you can you grab the keys?", "Can you grab the keys?", "Can you grab the keys?"),
            ("So would you would anyone mind?", "So would anyone mind?", "So would anyone mind?"),
            ("I was going to I figured we could go", "I figured we could go.", "I figured we could go."),
            # filler phrases, but not "like" as a verb or a comparison
            ("it's like really cold you know", "It's really cold.", "It's really cold."),
            ("it looks like rain", "It looks rain.", "It looks like rain."),
            # what a correction cue takes back, but not a cue on its own
            ("on Thursday no wait on Friday", "On Friday.", "On Friday."),
            ("room 204. Sorry, room 214 please", "Room 214 please.", "Room 214 please."),
            ("sorry for the delay", "For the delay.", "sorry For the delay."),
            # spoken symbols joined, slang units after a number
            ("mail jo at brightline dot co", "Mail jo@brightline.co.", "Mail jo@brightline.co."),
            ("call get user profile", "Call getUserProfile.", "Call getUserProfile."),
            ("it was forty bucks", "It was $40.", "It was $40."),
            ("it needs 256 megs", "It needs 256 MB.", "It needs 256 MB."),
            # but not a finished sentence, a cue word inside a phrase, a filler phrase that carries
            # meaning or a symbol written as another
            ("I sent the report. I booked it.", "I booked it.", "I sent the report. I booked it."),
            ("I can help but no promises tonight", "I can help tonight.", "I can help but no promises tonight."),
            ("Do you know if it runs?", "Do if it runs?", "Do you know if it runs?"),
            ("mail jo at brightline dot co", "Mail jo.brightline.co.", "Mail jo at brightline dot co."),
            ("it needs 256 megs", "It needs 256 GB.", "It needs 256 megs."),
            ("it was forty bucks", "It was 40.", "It was forty bucks."),
            ("mail jo at brightline dot co", "Mail jo@bright.lineco.", "Mail jo at brightline dot co."),
            ("I hope I can help", "I can help.", "I hope I can help."),
            ("we were there", "We're there.", "We were there."),
            ("I mean business today", "Business today.", "I mean Business today."),
            ("use set dash e dash o", "Use set -e o.", "Use set -e dash o."),
            ("allocate twenty percent", "Allocate 20 MB.", "Allocate 20 percent."),
            ("You know my address", "My address.", "You know My address."),
            ("under two gigs", "Under 2 GB.", "Under 2 GB."),
            ("I drink tea, I drink coffee.", "I drink coffee.", "I drink tea, I drink coffee."),
            ("I sent it. Sorry, I missed your call.", "I missed your call.", "I sent it. Sorry, I missed your call."),
            ("The Bucks won.", "The $40 won.", "The Bucks won."),
            ("It costs two grand", "It costs 2KB.", "It costs two grand."),
            ("I don't like coffee", "I don't coffee.", "I don't like coffee."),
            ("I did it, I regret it.", "I regret it.", "I did it, I regret it."),
            ("The file is now here", "The file is nowhere.", "The file is now here."),
            ("run git dash -version", "Run git -version.", "Run git dash -version."),
            ("run git dash -version", "Run git --version.", "Run git --version."),
            # the seventh review (#255): a finished clause ending in a particle, a separate quantity
            # after an apology, units swapped between amounts, a space inside a joined address, a
            # comparison with "like"
            ("I came in, I went out.", "I went out.", "I came in, I went out."),
            ("Seven arrived. Sorry, eight are late.", "Eight are late.", "Seven arrived. Sorry, Eight are late."),
            ("forty bucks, two gigs", "40 GB, $2.", "forty bucks, two gigs."),
            ("forty bucks, two gigs", "$40, 2 GB.", "$40, 2 GB."),
            ("mail jo at brightline dot co", "Mail jo@bright line.co.", "Mail jo at brightline dot co."),
            ("It tastes like coffee.", "It tastes coffee.", "It tastes like coffee."),
            ("it was, like, cold", "It was cold.", "It was cold."),
            # a thousand multiplied, not stuck on; "a" and fractions as amounts
            ("it costs 1.5 grand", "It costs $1.5000.", "It costs 1.5 grand."),
            ("it costs 1.5 grand", "It costs $1,500.", "It costs $1,500."),
            ("it costs a grand", "It costs $1,000.", "It costs $1,000."),
            ("it costs a grand", "It costs $5,000.", "It costs a grand."),
            ("one and a half gigs", "1.5 GB.", "1.5 GB."),
            ("minus forty bucks", "-$40.", "-$40."),
            ("point five gigs", ".5 GB.", ".5 GB."),
            ("half a grand", "$500.", "$500."),
            ("it costs two grand", "It costs $2.", "It costs two grand."),
            ("half a million bucks", "$500,000.", "$500,000."),
            ("one fifty bucks", "$51.", "one fifty bucks."),
            ("nineteen hundred bucks", "$1900.", "$1900."),
            ("allocate one half gig", "Allocate 1.5 GB.", "Allocate one half gig."),
            ("a million and a half bucks", "$1,000,000.50.", "a million and a half bucks."),
            ("twenty five bucks", "$2, $5.", "twenty five bucks."),
            ("twenty uh five bucks", "$2, $5.", "twenty uh five bucks."),
            ("forty bucks and ten quid", "$40 and £10.", "$40 and £10."),
            ("Order twenty. Five bucks each.", "Order $25 each.", "Order twenty. Five bucks each."),
            ("Send send three packages tomorrow", "3 packages tomorrow.", "Send send three packages tomorrow."),
            ("They only play one kind of gig.", "They only play 1 GB.", "They only play one kind of gig."),
            ("Do you know, do they deliver?", "Do they deliver?", "Do you know, Do they deliver?"),
            ("mail jane at acme corp dot com", "Mail jane@acme corp.com.", "Mail jane at acme corp dot com."),
            ("I I mean it seriously", "Mean it seriously.", "I Mean it seriously."),
            ("mail jane dot doe smith at acme dot com", "Mail jane.doe smith@acme.com.",
             "Mail jane dot doe smith at acme dot com."),
            ("path foo slash bar slash baz", "Path foo/bar /baz.", "Path foo slash bar slash /baz."),
            ("email jo at x dot com and open readme dot md", "Email jo@x.com and open readme.md.",
             "Email jo@x.com and open readme.md."),
            ("jo at x dot com, readme dot md", "jo@x.com, readme.md.", "jo@x.com, readme.md."),
            # a plain space said inside an address stays a space: the guard keeps what was said
            ("mail jane at acme research corp dot com", "Mail jane@acme research corp.com.",
             "Mail jane@acme research corp.com."),
            ("mail jo at brightline dot co", "Mail jo @ brightline.co.", "Mail jo at brightline dot co."),
            ("mail jo at brightline uh dot co", "Mail jo@brightline .co.", "Mail jo at brightline uh dot .co."),
            ("half a million bucks", "$1,000,000.50.", "half a million bucks."),
            ("mail jo at brightline dot co", "Mail jo @brightline.co.", "Mail jo at brightline dot co."),
            ("open slash tmp slash", "Open /tmp/.", "Open /tmp/."),
            # two restarts never erase every copy of the word they repeat; an address never splits
            ("I uh I uh went home", "Uh went home.", "I I Uh went home."),
            ("mail jo at brightline dot co", "Mail jo@brightline .co.", "Mail jo at brightline dot .co."),
            ("it was -40 bucks and two gigs", "It was -40 GB.", "It was -40 bucks and two gigs."),
            ("mail first dot middle dot last at team dot example dot co dot uk",
             "Mail first.middle.last@team.example.co.uk.", "Mail first.middle.last@team.example.co.uk."),
            # one restart of a repeated one goes, not both
            ("Can you can you grab the keys", "Grab the keys.", "Can you can you Grab the keys."),
            # restarts that begin differently
            ("Can you could you grab the keys", "Could you grab the keys.", "Could you grab the keys."),
            ("I uh we pushed it", "We pushed it.", "We pushed it."),
            # any other dropped or changed word still comes back
            ("send the blue report today", "Send the report today.", "Send the blue report today."),
            ("buy three apples", "Buy 3 pears.", "Buy 3 apples."),
        ]
        for raw, clean, expected in cases:
            with self.subTest(raw=raw):
                text, _counts = backends.keep_spoken_words(raw, clean, (), disfluencies=True)
                self.assertEqual(text, expected)

    def test_disfluency_plan_marks_what_may_go_from_the_raw_alone(self):
        def drops(raw):
            plan = backends.DisfluencyPlan(raw.split())
            return sorted(" ".join(plan.tokens[a:b]) for a, b in plan.drops)

        # a restart, and the same words left out one place later
        self.assertEqual(drops("so would you would anyone"), ["would you", "you would"])
        # a retraction and its cue, from any word it takes back
        self.assertEqual(
            drops("on Thursday, no wait, on Friday"),
            ["Thursday, no wait,", "Thursday, no wait, on", "on Thursday, no wait,"],
        )
        self.assertEqual(drops("it's like really cold you know"), ["like", "you know"])
        # nothing in finished clauses, an apology, a comparison or a phrasal verb
        for raw in ("I drink tea, I drink coffee.", "I sent it. Sorry, I missed your call.",
                    "It tastes like coffee.", "I came in, I went out.", "Seven arrived. Sorry, eight are late."):
            with self.subTest(raw=raw):
                self.assertEqual(drops(raw), [])

    def test_disfluencies_lower_the_casual_length_floor(self):
        raw, clean = "We can we can we can meet at noon", "We can meet at noon."
        self.assertFalse(backends.within_length_guard(raw, clean, "casual"))
        self.assertTrue(backends.within_length_guard(raw, clean, "casual", disfluencies=True))
        self.assertFalse(backends.within_length_guard(raw, "Noon.", "casual", disfluencies=True))
        # numbers in digits, fillers and joined names do not count against it
        self.assertTrue(backends.within_length_guard("it was forty dollars", "It was $40.", "casual", disfluencies=True))
        self.assertTrue(backends.within_length_guard("um um um hello", "Hello.", "casual", disfluencies=True))
        self.assertTrue(backends.within_length_guard("open report 2026 dot csv", "Open report2026.csv.", "casual", disfluencies=True))
        self.assertTrue(backends.within_length_guard("It's like, you know, cold.", "It's cold.", "casual", disfluencies=True))

    def test_parakeet_picks_the_loader_by_the_repos_file_layout(self):
        def cached(files):
            return lambda repo, name: f"/cache/{name}" if name in files else None

        for files, expected in ((["config.json"], "parakeet-mlx"), (["model_config.yaml"], "nemo")):
            hub = mock.Mock(try_to_load_from_cache=cached(files), snapshot_download=lambda repo: "/snap")
            with (
                self.subTest(files=files),
                mock.patch.dict(sys.modules, {"huggingface_hub": hub}),
                mock.patch.object(backends, "load_nemo_layout", return_value="nemo") as nemo,
            ):
                got = backends._load_parakeet("org/model", lambda repo: "parakeet-mlx")
            self.assertEqual(got, expected)
            if expected == "nemo":
                nemo.assert_called_once_with(Path("/snap"))

    def test_casual_cleanup_puts_back_words_it_dropped(self):
        raw = "um I think that we should ship the migration and then test it on friday"
        cleaner = self._mlx_cleaner(["I think we should ship the migration, then test it on Friday."])

        text, _ttft, _total = cleaner.cleanup(raw, "casual")

        self.assertEqual(text, "I think that we should ship the migration, and then test it on Friday.")
        self.assertEqual(cleaner.last_stats["restored"], 2)

    def test_cleanup_keeps_fillers_repeats_numbers_and_dictionary_fixes_out(self):
        text, counts = backends.keep_spoken_words(
            "uh PR three five nine is is done by clot", "PR #359 is done by Claude.", ["Claude"]
        )

        self.assertEqual(text, "PR #359 is done by Claude.")
        self.assertEqual(counts, {"restored": 0, "reverted": 0, "removed": 0})

    def test_cleanup_grammar_edits_and_added_words_are_undone(self):
        text, counts = backends.keep_spoken_words(
            "she says it is fine", "She said it's really fine."
        )

        self.assertEqual(text, "She says it is fine.")
        self.assertEqual(counts, {"restored": 0, "reverted": 3, "removed": 0})

    def test_long_dictations_are_cleaned_in_sentence_chunks(self):
        sentences = [f"Sentence number {i} has exactly seven words." for i in range(40)]
        raw = " ".join(sentences)
        chunks = backends.chunk_text(raw)

        self.assertGreater(len(chunks), 1)
        self.assertEqual(" ".join(chunks), raw, "chunking is lossless")
        for chunk in chunks:
            self.assertLessEqual(len(chunk.split()), backends.CHUNK_WORDS)
            self.assertTrue(chunk.endswith("."), "chunks end on sentence boundaries")

        cleaner = self._mlx_cleaner([chunk for chunk in chunks])
        text, _ttft, _total = cleaner.cleanup(raw, "casual")
        self.assertEqual(text, raw)
        self.assertEqual(cleaner.last_stats["chunks"], len(chunks))

    def test_unpunctuated_run_on_speech_is_still_chunked(self):
        raw = " ".join(["word"] * 300)

        chunks = backends.chunk_text(raw)

        self.assertEqual([len(c.split()) for c in chunks], [120, 120, 60])

    def _tapper(self):
        """A VoiceToText whose audio stream is mocked, plus a helper to tap the hotkey.

        The hold timer is a fake: `voice.hold_timer.fire()` stands for the key
        still being down after HOLD_S.
        """
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.hotkey = "HOTKEY"
        stream = mock.patch.object(app.sd, "InputStream")
        self.addCleanup(stream.stop)
        stream.start()
        # one microphone throughout, whatever this machine has (CI has no CoreAudio)
        default_input = mock.patch.object(app, "_default_input_id", return_value=89)
        self.addCleanup(default_input.stop)
        default_input.start()

        class Timer:
            def __init__(self, _interval, function):
                self.fire = function
                self.cancelled = False

            def start(self):
                pass

            def cancel(self):
                self.cancelled = True

        timer = mock.patch.object(app.threading, "Timer", Timer)
        self.addCleanup(timer.stop)
        timer.start()
        clock = mock.patch.object(app.time, "perf_counter")
        self.addCleanup(clock.stop)
        now = clock.start()
        now.return_value = 100.0

        def press_release(at: float, held: float):
            now.return_value = at
            voice.on_press("HOTKEY")
            voice.frames = [np.ones((8, 1), dtype=np.float32)]
            now.return_value = at + held
            voice.on_release("HOTKEY")

        return voice, press_release

    def test_custom_hotkey_uses_the_same_hold_and_hands_free_pipeline(self):
        voice, _tap = self._tapper()
        shortcut = voice.hotkey = app.parse_shortcut("cmd+u")
        clock = app.time.perf_counter

        def tap(at, seconds):
            clock.return_value = at
            voice.key_down(shortcut)
            self._drain(voice)
            voice.frames = [np.ones((8, 1), dtype=np.float32)]
            clock.return_value = at + seconds
            voice.key_up(shortcut)
            self._drain(voice)

        tap(100.0, 0.1)
        tap(100.3, 0.1)
        self.assertTrue(voice.recording)
        self.assertTrue(voice.latched)
        tap(102.0, 0.1)
        self.assertFalse(voice.latched)
        self.assertFalse(voice.jobs.empty())

    def test_unrelated_keys_cannot_cancel_an_explicit_shortcut_hold(self):
        voice, _tap = self._tapper()
        shortcut = voice.hotkey = app.parse_shortcut("ctrl+m")
        voice.key_down(shortcut)
        self._drain(voice)
        app.time.perf_counter.return_value = 100.1
        voice.key_down("OTHER")
        voice.key_up("OTHER")
        self._drain(voice)
        self.assertTrue(voice.recording)
        voice.frames = [np.ones((8, 1), dtype=np.float32)]
        app.time.perf_counter.return_value = 101.0
        voice.key_up(shortcut)
        self._drain(voice)
        self.assertFalse(voice.recording)
        self.assertFalse(voice.jobs.empty())

    def test_a_preset_hotkey_starts_nothing_while_settings_records_a_shortcut(self):
        voice, _tap = self._tapper()
        app.time.perf_counter.return_value = 100.0
        with mock.patch.object(app, "hotkey_paused", return_value=True):
            voice.key_down("HOTKEY")  # held to record, say, Right Command + U
        voice.key_up("HOTKEY")  # released after the recorder closed: dropped with its press
        self.assertTrue(voice.key_events.empty())
        self.assertEqual(voice.paused_presses, set())
        voice.key_down("HOTKEY")
        self.assertEqual(voice.key_events.get_nowait(), ("down", "HOTKEY", 100.0, True))

    def test_escape_cancels_hold_and_undo_resumes_the_captured_audio(self):
        voice, _tap = self._tapper()
        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        audio = np.full((16, 1), 0.5, dtype=np.float32)
        voice.audio_callback(audio, len(audio), None, None)
        voice.on_press(types.SimpleNamespace(name="esc"))
        voice.on_release("HOTKEY")

        self.assertTrue(voice.escape_consumed)
        self.assertFalse(voice.recording)
        self.assertFalse(voice.latched)
        self.assertTrue(voice.jobs.empty())
        self.assertEqual(config.read_status()["state"], "cancelled")
        np.testing.assert_array_equal(voice.cancelled_audio[0][0], audio)

        voice.request_undo()
        voice.process_next(timeout=0)

        self.assertTrue(voice.recording)
        self.assertTrue(voice.latched)
        self.assertIsNone(voice.cancelled_audio)
        self.assertEqual(config.read_status()["state"], "recording")
        self.assertTrue(config.read_status()["hands_free"], "the resumed dictation is hands-free: fn stops it")
        np.testing.assert_array_equal(voice.frames[0], audio)
        voice.audio_callback(audio / 2, len(audio), None, None)
        voice.on_press("HOTKEY")
        voice.on_release("HOTKEY")
        frames, _duration = voice.jobs.get_nowait()
        np.testing.assert_array_equal(np.concatenate(frames), np.concatenate([audio, audio / 2]))
        self.assertFalse(voice.latched)

    def test_escape_cancels_a_queued_whole_file_job_without_decoding(self):
        voice, _tap = self._tapper()
        voice.stt = types.SimpleNamespace(transcribe=mock.Mock(return_value="late text"))
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.stop_recording()
        voice.on_press(types.SimpleNamespace(name="esc"))
        saved = voice.cancelled_audio
        voice.on_press(types.SimpleNamespace(name="esc"))
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_next(timeout=0)
        self.assertIs(voice.cancelled_audio, saved)
        self.assertFalse(voice.processing)
        self.assertEqual(config.read_status()["state"], "cancelled")
        voice.stt.transcribe.assert_not_called()
        paste.assert_not_called()

    def test_escape_during_whole_file_decode_blocks_the_late_paste(self):
        voice, _tap = self._tapper()
        def decode(_path):
            voice.on_press(types.SimpleNamespace(name="esc"))
            return "late text"
        voice.stt = types.SimpleNamespace(transcribe=decode)
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.stop_recording()
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_next(timeout=0)
        paste.assert_not_called()
        self.assertFalse(voice.processing)
        self.assertIsNotNone(voice.cancelled_audio)
        self.assertEqual(config.read_status()["state"], "cancelled")

    def test_escape_during_cleanup_blocks_the_late_paste(self):
        voice, _tap = self._tapper()
        voice.stt = types.SimpleNamespace(transcribe=lambda _path: "raw words")
        def cleanup(_text, _mode):
            voice.on_press(types.SimpleNamespace(name="esc"))
            return "clean words", 0.0, 0.0
        voice.cleaner = types.SimpleNamespace(cleanup=cleanup)
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.stop_recording()
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_next(timeout=0)
        paste.assert_not_called()
        self.assertIsNotNone(voice.cancelled_audio)
        self.assertEqual(config.read_status()["state"], "cancelled")

    def test_escape_during_streaming_drains_the_cancelled_job_before_undo(self):
        voice, _tap = self._tapper()
        def decode(_audio):  # the preview's model call
            voice.on_press(types.SimpleNamespace(name="esc"))
            voice.request_undo()
            return ""
        voice.stt = self._held_stt(decode)
        voice.start_recording()
        samples = int(voice.cfg.sample_rate * backends.PARTIAL_STEP_S)
        voice.audio_callback(np.ones((samples, 1), dtype=np.float32), samples, None, None)
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_next(timeout=0)
        paste.assert_not_called()
        self.assertFalse(voice.processing)
        self.assertIsNone(voice.cancelled_job)
        self.assertEqual(config.read_status()["state"], "cancelled")
        # The next poll accepts Undo only after the cancelled model call returns.
        voice.stt = None  # resume without starting another streaming worker here
        voice.process_next(timeout=0)
        self.assertTrue(voice.recording)
        self.assertTrue(voice.latched)
        self.assertEqual(len(voice.frames[0]), samples)

    def test_escape_after_paste_has_started_is_not_reported_as_cancelled(self):
        voice, _tap = self._tapper()
        voice.stt = types.SimpleNamespace(transcribe=lambda _path: "words")
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.stop_recording()
        with mock.patch.object(voice, "paste_to_cursor", side_effect=lambda _text: voice.on_press(types.SimpleNamespace(name="esc"))):
            voice.process_next(timeout=0)
        self.assertFalse(voice.escape_consumed)
        self.assertIsNone(voice.cancelled_audio)
        self.assertEqual(config.read_status()["state"], "idle")

    def test_escape_when_idle_passes_through_and_does_not_stop_the_engine(self):
        voice, _tap = self._tapper()
        voice.on_press(types.SimpleNamespace(name="esc"))
        self.assertFalse(voice.escape_consumed)
        self.assertFalse(voice.stopping)

    def test_failed_undo_keeps_the_cancelled_audio_for_another_attempt(self):
        voice, _tap = self._tapper()
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.on_press(types.SimpleNamespace(name="esc"))
        saved = voice.cancelled_audio
        with mock.patch.object(app.sd, "InputStream", side_effect=RuntimeError("device gone")), mock.patch.object(app.subprocess, "run"):
            voice.undo_cancelled()
        self.assertIs(voice.cancelled_audio, saved)
        self.assertFalse(voice.recording)
        self.assertFalse(voice.latched)

    CMD, SHIFT = 1 << 20, 1 << 17

    def _quartz(self):
        """Quartz as the listener sees it; an event is a keycode or (keycode, flags)."""
        return types.SimpleNamespace(
            kCGEventFlagMaskSecondaryFn=1 << 23, kCGKeyboardEventKeycode=9,
            kCGEventKeyUp=11, kCGEventFlagsChanged=12, kCGEventFlagMaskCommand=self.CMD,
            kCGEventFlagMaskShift=self.SHIFT, kCGEventFlagMaskControl=1 << 18,
            kCGEventFlagMaskAlternate=1 << 19,
            CGEventGetIntegerValueField=lambda event, _field: event[0] if isinstance(event, tuple) else event,
            CGEventGetFlags=lambda event: event[1] if isinstance(event, tuple) else 0,
        )

    def test_the_cancelled_pill_goes_away_when_the_undo_window_closes(self):
        voice, _tap = self._tapper()
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.on_press(types.SimpleNamespace(name="esc"))
        self.assertEqual(config.read_status()["state"], "cancelled")

        voice.undo_timer.fire()

        self.assertEqual(config.read_status()["state"], "idle")
        self.assertIsNone(voice.cancelled_audio, "the held audio is dropped")
        self.assertIsNone(voice.undo_timer)
        voice.request_undo()
        voice.process_next(timeout=0)
        self.assertFalse(voice.recording, "nothing left to undo")

    def test_the_undo_window_waits_for_a_cancelled_job_to_drain(self):
        voice, _tap = self._tapper()
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.on_press(types.SimpleNamespace(name="esc"))
        first = voice.undo_timer
        voice.processing = True  # the cancelled inference has not returned yet

        first.fire()

        self.assertEqual(config.read_status()["state"], "cancelled")
        self.assertIsNotNone(voice.cancelled_audio)
        self.assertIsNot(voice.undo_timer, first, "looks again shortly")

    def test_cmd_z_undoes_only_while_a_cancelled_dictation_is_recoverable(self):
        voice, _tap = self._tapper()
        class Listener:
            _MODIFIER_FLAGS = {}
            def __init__(self, **options):
                self.options = options
        escape = types.SimpleNamespace(name="esc", value=types.SimpleNamespace(vk=53))
        keyboard = types.SimpleNamespace(
            Listener=Listener, KeyCode=types.SimpleNamespace(from_vk=lambda value: value),
            Key=types.SimpleNamespace(esc=escape),
        )
        with mock.patch.dict(sys.modules, {"pynput": types.SimpleNamespace(keyboard=keyboard), "Quartz": self._quartz()}):
            listener = app._listener(
                voice.on_press, voice.on_release, voice.consume_escape, voice.take_undo_shortcut
            )
        intercept = listener.options["darwin_intercept"]
        cmd_z, cmd_shift_z = (app.Z_VK, self.CMD), (app.Z_VK, self.CMD | self.SHIFT)

        self.assertEqual(intercept(10, cmd_z), cmd_z, "idle: the app's own undo")
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.on_press(escape)
        intercept(11, 53)
        self.assertEqual(intercept(10, (app.Z_VK, 0)), (app.Z_VK, 0), "plain z passes")
        self.assertEqual(intercept(10, cmd_shift_z), cmd_shift_z, "redo passes")
        self.assertIsNone(intercept(10, cmd_z))
        self._drain(voice)  # queued behind the Z's own key event
        self.assertTrue(voice.undo_requested.is_set())
        self.assertIsNone(intercept(10, cmd_z), "autorepeat swallowed")
        self.assertIsNone(intercept(11, (app.Z_VK, 0)), "key-up swallowed, Cmd already up")
        voice.undo_timer.fire()  # the window closes
        self.assertEqual(intercept(10, cmd_z), cmd_z)

    def test_listener_swallows_only_escape_consumed_by_the_dictation(self):
        voice, _tap = self._tapper()
        class Listener:
            _MODIFIER_FLAGS = {}
            def __init__(self, **options):
                self.options = options
        escape = types.SimpleNamespace(name="esc", value=types.SimpleNamespace(vk=53))
        keyboard = types.SimpleNamespace(
            Listener=Listener, KeyCode=types.SimpleNamespace(from_vk=lambda value: value),
            Key=types.SimpleNamespace(esc=escape),
        )
        with mock.patch.dict(sys.modules, {"pynput": types.SimpleNamespace(keyboard=keyboard), "Quartz": self._quartz()}):
            listener = app._listener(voice.on_press, voice.on_release, voice.consume_escape)
        intercept = listener.options["darwin_intercept"]
        listener.options["on_press"](escape)
        self.assertEqual(intercept(10, 53), 53)  # idle: let the target app see Esc
        voice.start_recording()
        listener.options["on_press"](escape)
        self.assertIsNone(intercept(10, 53))
        listener.options["on_press"](escape)  # autorepeat after cancellation finished
        self.assertIsNone(intercept(10, 53))
        self.assertIsNone(intercept(11, 53))  # matching key-up is swallowed too
        listener.options["on_press"](escape)  # next physical press while idle
        self.assertEqual(intercept(10, 53), 53)
        self.assertEqual(intercept(10, 0), 0)  # unrelated keys always pass through

    def test_cancelled_audio_survives_a_short_tap_and_a_modifier_chord(self):
        voice, tap = self._tapper()
        for chord in (False, True):
            with self.subTest(chord=chord):
                voice.start_recording()
                audio = np.ones((16, 1), dtype=np.float32)
                voice.frames = [audio]
                voice.cancel_dictation()
                saved = voice.cancelled_audio
                if chord:
                    voice.on_press("HOTKEY")
                    voice.on_press("ARROW")
                    voice.on_release("HOTKEY")
                else:
                    tap(at=101.0, held=0.1)
                self.assertIs(voice.cancelled_audio, saved)
                self.assertEqual(config.read_status()["state"], "cancelled")
                voice.undo_cancelled()
                self.assertTrue(voice.recording)
                self.assertIsNone(voice.cancelled_audio)
                np.testing.assert_array_equal(voice.frames[0], audio)
                voice.cancel_recording()

    def test_a_short_tap_is_discarded_not_transcribed(self):
        voice, tap = self._tapper()

        tap(at=100.0, held=0.1)

        self.assertFalse(voice.recording)
        self.assertFalse(voice.processing)
        self.assertTrue(voice.jobs.empty())
        self.assertEqual(config.read_status()["state"], "idle")

    def test_a_press_records_at_once_but_shows_only_after_the_hold(self):
        voice, _tap = self._tapper()
        set_state = mock.patch.object(voice, "_set_state", wraps=voice._set_state)
        self.addCleanup(set_state.stop)
        states = set_state.start()

        voice.on_press("HOTKEY")

        self.assertTrue(voice.recording, "the microphone is open from the press")
        self.assertFalse(voice.shown)
        states.assert_not_called()

        voice.hold_timer.fire()

        self.assertTrue(voice.shown)
        self.assertEqual(config.read_status()["state"], "recording")

    def test_the_cleanup_model_comes_back_into_memory_as_a_recording_shows_not_on_a_tap(self):
        """#168: after a long idle the first cleanup waited seconds for its weights; they are
        read back while the user speaks."""
        voice, tap = self._tapper()
        voice.cleaner = mock.Mock()

        tap(at=100.0, held=0.1)
        voice.cleaner.prefetch.assert_not_called()

        app.time.perf_counter.return_value = 200.0
        voice.on_press("HOTKEY")
        voice.cleaner.prefetch.assert_not_called()
        voice.hold_timer.fire()

        voice.cleaner.prefetch.assert_called_once_with()

    def test_a_short_tap_leaves_no_trace(self):
        voice, tap = self._tapper()
        set_state = mock.patch.object(voice, "_set_state", wraps=voice._set_state)
        self.addCleanup(set_state.stop)
        states = set_state.start()

        tap(at=100.0, held=0.4)

        self.assertTrue(voice.hold_timer is None)
        self.assertNotIn("recording", [c.args[0] for c in states.call_args_list])

    def test_a_chord_with_the_hotkey_cancels_and_is_not_a_tap(self):
        voice, tap = self._tapper()
        app.time.perf_counter.return_value = 100.0

        voice.on_press("HOTKEY")
        timer = voice.hold_timer
        voice.on_press("enter")

        self.assertFalse(voice.recording)
        self.assertTrue(timer.cancelled)

        app.time.perf_counter.return_value = 100.1
        voice.on_release("HOTKEY")
        tap(at=100.3, held=0.1)

        self.assertFalse(voice.latched, "chord + tap is not a double-tap")
        self.assertFalse(voice.recording)
        self.assertTrue(voice.jobs.empty())

    def test_typing_while_latched_keeps_recording(self):
        voice, tap = self._tapper()

        tap(at=100.0, held=0.1)
        tap(at=100.3, held=0.1)
        voice.on_press("a")

        self.assertTrue(voice.latched)
        self.assertTrue(voice.recording)

    def test_keys_are_handled_off_the_event_tap_at_the_time_they_happened(self):
        # 2026-11-02: opening the microphone ran inside the tap's callback, macOS turned
        # the tap off, and Fn could no longer stop a hands-free dictation
        voice, _tap = self._tapper()
        opened = []
        start = voice.start_recording
        voice.start_recording = lambda **kw: (opened.append(kw), start(**kw))
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 100.2
        voice.key_up("HOTKEY")

        self.assertEqual(opened, [], "the tap only queues the key")
        self.assertEqual(
            [voice.key_events.get_nowait() for _ in range(2)],
            [("down", "HOTKEY", 100.0, True), ("up", "HOTKEY", 100.2, True)],
        )

        app.time.perf_counter.return_value = 102.0  # the microphone took 1.8 s to open
        voice.on_press("HOTKEY", at=100.0)
        voice.on_release("HOTKEY", at=100.2)

        self.assertEqual(len(opened), 1)
        self.assertFalse(voice.recording, "a 0.2 s tap, not a 2 s hold")
        self.assertTrue(voice.jobs.empty())
        self.assertEqual(voice.last_tap_at, 100.2, "a second tap within 0.5 s of it latches")

    def _drain(self, voice):
        while not voice.key_events.empty():
            voice._handle_key_event(*voice.key_events.get_nowait())

    def test_escape_is_decided_on_the_tap_and_cancels_in_order(self):
        voice, _tap = self._tapper()
        escape = types.SimpleNamespace(name="esc")
        voice.key_down(escape)
        self.assertFalse(voice.escape_consumed, "idle: Esc goes to the app")
        self.assertTrue(voice.key_events.empty())
        voice.consume_escape(True)

        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")  # its recording does not exist yet
        app.time.perf_counter.return_value = 100.6  # held past HOLD_S: a dictation
        voice.key_down(escape)

        self.assertTrue(voice.escape_consumed, "kept from the app without waiting")
        self.assertFalse(voice.recording)
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        self._drain(voice)
        self.assertFalse(voice.recording, "the press opened the mic, then Esc cancelled it")
        self.assertEqual(config.read_status()["state"], "cancelled")
        self.assertEqual(voice.hotkey_pending, 0)

    def test_escape_counts_a_starting_recording_whatever_the_last_one_left(self):
        voice, _tap = self._tapper()
        escape = types.SimpleNamespace(name="esc")
        voice.delivered = True  # the last dictation was pasted
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 100.6  # held past HOLD_S: a dictation
        voice.key_down(escape)
        self.assertTrue(voice.escape_consumed, "a queued press is starting a new one")
        self._drain(voice)
        voice.consume_escape(True)

        # the second tap of a double-tap latches on its release
        voice.last_tap_at = 100.0
        app.time.perf_counter.return_value = 100.3
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 100.4
        voice.key_up("HOTKEY")
        voice._handle_key_event(*voice.key_events.get_nowait())  # the press only
        voice.key_down(escape)
        self.assertTrue(voice.escape_consumed, "the queued release is latching")
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        self._drain(voice)
        self.assertFalse(voice.recording)
        self.assertFalse(voice.latched)
        self.assertEqual(voice.hotkey_pending, 0)

    def test_escape_with_nothing_queued_cancels_at_once(self):
        # a result about to be pasted must see it (the paste decision takes the same lock)
        voice, _tap = self._tapper()
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]

        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertTrue(voice.escape_consumed)
        self.assertTrue(voice.cancel_requested)
        self.assertTrue(voice.key_events.empty())

    def _with_an_undo_offered(self, voice):
        """A dictation cancelled with Esc, its Undo window open; the cancelled audio."""
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.cancel_dictation()
        voice.consume_escape(True)
        return voice.cancelled_audio

    def test_escape_during_a_press_not_shown_yet_is_a_shortcut_for_the_app(self):
        # 6 Dec audit: Fn+Esc, Option+Esc or Fn brushed before Esc swallowed Esc, flashed
        # "Cancelled", replaced the last Undo with a split second, and took Cmd+Z for 5 s
        voice, tap = self._tapper()
        escape = types.SimpleNamespace(name="esc")
        saved = self._with_an_undo_offered(voice)
        app.time.perf_counter.return_value = 200.0
        voice.key_down("HOTKEY")
        self._drain(voice)  # the press is handled: its microphone is open, not shown
        self.assertTrue(voice.recording)
        app.time.perf_counter.return_value = 200.2

        voice.key_down(escape)

        self.assertFalse(voice.escape_consumed, "Esc goes to the app")
        self.assertFalse(voice.recording, "the press is dropped as a chord")
        self.assertIs(voice.cancelled_audio, saved, "the last dictation's Undo survives")
        self.assertEqual(config.read_status()["state"], "cancelled")
        voice.consume_escape(True)
        app.time.perf_counter.return_value = 200.3
        voice.key_up("HOTKEY")
        self._drain(voice)
        tap(at=200.5, held=0.1)
        self.assertFalse(voice.latched, "the chorded press is not a first tap")
        voice.undo_cancelled()
        np.testing.assert_array_equal(voice.frames[0], saved[0][0])

    def test_escape_during_a_queued_press_not_shown_yet_is_a_shortcut_for_the_app(self):
        voice, _tap = self._tapper()
        escape = types.SimpleNamespace(name="esc")
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")  # its microphone is slow to open
        app.time.perf_counter.return_value = 100.2

        voice.key_down(escape)

        self.assertFalse(voice.escape_consumed, "decided on the tap: Esc goes to the app")
        self.assertFalse(voice.take_undo_shortcut(False), "and Cmd+Z too")
        self._drain(voice)
        self.assertFalse(voice.recording)
        self.assertIsNone(voice.cancelled_audio)
        self.assertIsNone(voice.undo_timer)
        self.assertEqual(config.read_status()["state"], "idle")
        self.assertEqual(voice.hotkey_pending, 0)

    def test_escape_after_a_hold_whose_timer_has_not_run_cancels_it_as_a_dictation(self):
        voice, _tap = self._tapper()
        old = self._with_an_undo_offered(voice)
        app.time.perf_counter.return_value = 200.0
        voice.key_down("HOTKEY")
        self._drain(voice)
        audio = np.full((16, 1), 0.5, dtype=np.float32)
        voice.frames = [audio]
        app.time.perf_counter.return_value = 200.7  # held past HOLD_S, the timer late

        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertTrue(voice.escape_consumed)
        self.assertFalse(voice.recording)
        self.assertIsNot(voice.cancelled_audio, old, "shown first: the old Undo gave way")
        np.testing.assert_array_equal(voice.cancelled_audio[0][0], audio)
        self.assertEqual(config.read_status()["state"], "cancelled")

    def test_escape_after_a_brushed_hotkey_still_cancels_the_dictation_in_flight(self):
        voice, _tap = self._tapper()
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.stop_recording()  # transcribing: a press now opens no microphone
        app.time.perf_counter.return_value = 200.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 200.1

        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertTrue(voice.escape_consumed, "the Esc is for the dictation in flight")
        self._drain(voice)
        self.assertTrue(voice.cancel_requested)
        self.assertEqual(config.read_status()["state"], "cancelled")

    def test_cmd_z_undoes_while_command_as_the_hotkey_is_down(self):
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        voice.start_recording()
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        voice.on_press(types.SimpleNamespace(name="esc"))  # cancelled: Undo is offered
        voice.consume_escape(True)
        app.time.perf_counter.return_value = 100.0
        voice.key_down("CMD")
        voice._handle_key_event(*voice.key_events.get_nowait())  # an invisible candidate
        self.assertTrue(voice.recording)
        voice.key_down("Z")

        self.assertTrue(voice.take_undo_shortcut(False), "Cmd+Z is kept for the undo")
        self.assertEqual([k for k, *_ in list(voice.key_events.queue)], ["chord", "undo"])
        self._drain(voice)
        self.assertFalse(voice.recording, "the chord cancelled the candidate first")
        self.assertTrue(voice.undo_requested.is_set())

    def test_a_paste_waits_for_a_queued_escape(self):
        voice, _tap = self._tapper()
        voice.processing = True
        voice.esc_waiting = 1  # an Esc waits behind the release that queued this

        def hotkey_thread():
            app.time.sleep(0.05)
            voice.cancel_requested = True  # what its cancel_dictation does
            voice.esc_waiting = 0

        thread = threading.Thread(target=hotkey_thread)
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            thread.start()
            voice._deliver("hello", 1.0, 0.1, streamed=False, levels=None)
            thread.join(5)

        paste.assert_not_called()

    def test_escape_during_a_slow_undo_start_is_kept_and_queued(self):
        voice, _tap = self._tapper()
        voice.starting = True
        held, release = threading.Event(), threading.Event()

        def opening():  # Undo opens the microphone under the lock, off the hotkey thread
            with voice.lifecycle_lock:
                held.set()
                release.wait(5)

        thread = threading.Thread(target=opening)
        thread.start()
        held.wait(5)
        voice.key_down(types.SimpleNamespace(name="esc"))
        release.set()
        thread.join(5)

        self.assertTrue(voice.escape_consumed)
        self.assertEqual([k for k, *_ in list(voice.key_events.queue)], ["esc"])

    def test_a_key_pressed_after_the_hold_threshold_is_typing_not_a_chord(self):
        voice, _tap = self._tapper()
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 100.7
        voice.key_down("A")  # held past HOLD_S, then typed
        app.time.perf_counter.return_value = 102.0  # the microphone took 2 s to open
        self._drain(voice)

        self.assertTrue(voice.recording)
        self.assertTrue(voice.shown)

        voice.cancel_recording()
        app.time.perf_counter.return_value = 103.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 103.2
        voice.key_down("A")  # before HOLD_S: a shortcut
        self._drain(voice)
        self.assertFalse(voice.recording)

    def test_a_hold_released_before_its_timer_ran_is_still_a_dictation(self):
        voice, _tap = self._tapper()
        voice.cancelled_audio = ([np.ones((8, 1), dtype=np.float32)], 1.0)  # an old Undo offer
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 100.8
        voice.key_up("HOTKEY")  # held 0.8 s
        app.time.perf_counter.return_value = 102.0  # the microphone took 2 s to open
        voice._handle_key_event(*voice.key_events.get_nowait())
        voice.frames = [np.ones((8, 1), dtype=np.float32)]
        self._drain(voice)

        self.assertFalse(voice.recording)
        self.assertFalse(voice.jobs.empty(), "transcribed")
        self.assertIsNone(voice.cancelled_audio, "the old Undo is withdrawn")

    def test_no_reload_while_a_hotkey_event_is_being_handled(self):
        voice, _tap = self._tapper()
        voice.reload_requested.set()
        voice.hotkey_pending = 1  # taken off the queue, start_recording not reached yet
        self.assertFalse(voice._begin_reload())
        voice.hotkey_pending = 0
        self.assertTrue(voice._begin_reload())

    def test_each_queued_escape_keeps_its_own_hold_on_the_paste(self):
        voice, _tap = self._tapper()
        voice.presses_pending = 1  # Esc counts as a new press is coming
        escape = types.SimpleNamespace(name="esc")
        voice.hotkey_pending = 1
        voice.key_down(escape)
        voice.consume_escape(True)
        voice.key_down(escape)
        self.assertEqual(voice.esc_waiting, 2)
        voice._handle_key_event(*voice.key_events.get_nowait())
        self.assertEqual(voice.esc_waiting, 1, "the second still holds the paste back")

    def test_escape_after_a_paste_is_decided_goes_to_the_app(self):
        voice, _tap = self._tapper()
        voice.processing = True
        voice.delivered = True  # _deliver decided under the gate
        voice.hotkey_pending = 1  # a release still queued (not a press)

        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertFalse(voice.escape_consumed)
        self.assertEqual(voice.esc_waiting, 0)

    def test_escape_then_cmd_z_during_a_slow_start_brings_the_dictation_back(self):
        # #102: Esc was queued, no Undo existed yet, and Cmd+Z went to the app
        voice, _tap = self._tapper()
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")  # its microphone has not opened yet
        app.time.perf_counter.return_value = 100.6  # held past HOLD_S: a dictation
        voice.key_down(types.SimpleNamespace(name="esc"))
        self.assertTrue(voice.escape_consumed)

        self.assertTrue(voice.take_undo_shortcut(False), "Cmd+Z is kept for the undo")
        self.assertEqual([k for k, *_ in list(voice.key_events.queue)], ["down", "esc", "undo"])
        voice._handle_key_event(*voice.key_events.get_nowait())  # the press opens the mic
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        self._drain(voice)
        self.assertIsNotNone(voice.cancelled_audio, "Esc cancelled it, keeping the audio")
        self.assertTrue(voice.undo_requested.is_set(), "and the undo follows")

    def test_escape_after_a_shortcut_with_the_hotkey_goes_to_the_app(self):
        # #102: with Command as the hotkey, Cmd+F then Esc during a slow start
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        app.time.perf_counter.return_value = 100.0
        voice.key_down("CMD")
        app.time.perf_counter.return_value = 100.1
        voice.key_down("F")  # will cancel the Cmd press as a shortcut
        app.time.perf_counter.return_value = 100.2
        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertFalse(voice.escape_consumed, "the app's search box gets its Esc")
        self._drain(voice)
        self.assertFalse(voice.recording)
        self.assertEqual(voice.chords_pending, 0)

    def test_escape_after_a_shortcut_goes_to_the_app_once_the_press_is_handled_too(self):
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        app.time.perf_counter.return_value = 100.0
        voice.key_down("CMD")
        voice._handle_key_event(*voice.key_events.get_nowait())  # the mic is open, unseen
        self.assertTrue(voice.recording)
        app.time.perf_counter.return_value = 100.1
        voice.key_down("F")
        voice.key_down(types.SimpleNamespace(name="esc"))  # before the worker handles F

        self.assertFalse(voice.escape_consumed)
        self.assertFalse(voice.cancel_requested, "Esc did not cancel; F will, as a shortcut")
        self._drain(voice)
        self.assertFalse(voice.recording)

    def test_typing_right_after_a_double_tap_is_not_a_shortcut(self):
        voice, _tap = self._tapper()
        voice.last_tap_at = 99.8  # the first tap
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 100.1
        voice.key_up("HOTKEY")  # the second tap: it latches hands-free
        app.time.perf_counter.return_value = 100.2
        voice.key_down("A")
        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertEqual(voice.chords_pending, 0)
        self.assertTrue(voice.escape_consumed, "Esc stops the hands-free recording")

    def test_command_shortcut_after_a_queued_double_tap_is_typing(self):
        # #104: Command as the hotkey, double tap, then Cmd+F and Esc during a slow start
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        for t, kind in ((100.0, "down"), (100.1, "up"), (100.25, "down"), (100.35, "up"), (100.5, "down")):
            app.time.perf_counter.return_value = t
            (voice.key_down if kind == "down" else voice.key_up)("CMD")
        app.time.perf_counter.return_value = 100.6
        voice.key_down("F")
        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertEqual(voice.chords_pending, 0, "F is typed into the hands-free dictation")
        self.assertTrue(voice.escape_consumed, "Esc stops the dictation, not the app's search")
        voice.frames = [np.ones((16, 1), dtype=np.float32)]
        self._drain(voice)
        self.assertFalse(voice.recording)
        self.assertFalse(voice.latched)

    def test_a_queued_escape_ends_the_predicted_hands_free(self):
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        esc = types.SimpleNamespace(name="esc")
        for t, kind in ((100.0, "down"), (100.1, "up"), (100.25, "down"), (100.35, "up")):
            app.time.perf_counter.return_value = t
            (voice.key_down if kind == "down" else voice.key_up)("CMD")
        voice.key_down(esc)  # stops the hands-free dictation the double tap starts
        voice.consume_escape(True)
        app.time.perf_counter.return_value = 101.0
        voice.key_down("CMD")
        app.time.perf_counter.return_value = 101.1
        voice.key_down("F")  # a real shortcut now
        voice.key_down(esc)

        self.assertEqual(voice.chords_pending, 1)
        self.assertFalse(voice.escape_consumed, "this Esc is the app's")

    def test_a_queued_escape_forgets_the_first_tap_as_the_prediction_does(self):
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        app.time.perf_counter.return_value = 100.0
        voice.key_down("CMD")
        app.time.perf_counter.return_value = 100.1
        voice.key_up("CMD")  # a tap
        voice.key_down(types.SimpleNamespace(name="esc"))  # queued behind it, swallowed
        voice.consume_escape(True)
        app.time.perf_counter.return_value = 100.3
        voice.key_down("CMD")
        app.time.perf_counter.return_value = 100.4
        voice.key_up("CMD")  # within DOUBLE_TAP_S of the first, but after the Esc
        self.assertFalse(voice.pred_latched)
        self._drain(voice)
        self.assertFalse(voice.latched, "handled the same way as predicted")

    def test_the_prediction_waits_for_a_queued_escape_before_reading_the_real_state(self):
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        voice.latched = True  # the double tap was handled; its Esc still waits
        voice.esc_waiting = 1
        voice.pred_latched = False  # what that Esc will leave
        app.time.perf_counter.return_value = 101.0
        voice.key_down("CMD")
        app.time.perf_counter.return_value = 101.1
        voice.key_down("F")
        self.assertEqual(voice.chords_pending, 1, "a shortcut: not typing into a latch the Esc ends")

    def test_a_shortcut_handled_before_its_release_is_still_not_a_tap(self):
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        voice.last_tap_at = 99.9  # a tap just before
        app.time.perf_counter.return_value = 100.0
        voice.key_down("CMD")
        app.time.perf_counter.return_value = 100.1
        voice.key_down("F")
        self._drain(voice)  # press and shortcut handled; the release is not queued yet
        app.time.perf_counter.return_value = 100.2
        voice.key_up("CMD")

        self.assertFalse(voice.pred_latched, "a shortcut's release does not latch")

    def test_a_new_hold_after_a_shortcut_keeps_escape_for_the_dictation(self):
        voice, _tap = self._tapper()
        voice.hotkey = "CMD"
        app.time.perf_counter.return_value = 100.0
        voice.key_down("CMD")
        app.time.perf_counter.return_value = 100.1
        voice.key_down("F")  # a shortcut, still queued
        app.time.perf_counter.return_value = 100.2
        voice.key_up("CMD")
        app.time.perf_counter.return_value = 101.0
        voice.key_down("CMD")  # a new hold
        app.time.perf_counter.return_value = 101.6
        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertTrue(voice.escape_consumed, "the earlier shortcut does not doom the new press")

    def test_cmd_z_after_a_queued_escape_is_kept_even_once_the_recording_shows(self):
        voice, _tap = self._tapper()
        voice.recording = voice.shown = True  # shown, Esc's cancel still queued behind it
        voice.esc_waiting = 1
        self.assertTrue(voice.take_undo_shortcut(False))

    def test_typing_after_the_hold_during_a_slow_start_keeps_escape_for_the_dictation(self):
        voice, _tap = self._tapper()
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 100.8  # held past HOLD_S: typing, not a shortcut
        voice.key_down("A")
        voice.key_down(types.SimpleNamespace(name="esc"))

        self.assertEqual(voice.chords_pending, 0)
        self.assertTrue(voice.escape_consumed)

    def test_a_release_waiting_in_the_queue_beats_the_hold_timer(self):
        voice, _tap = self._tapper()
        set_state = mock.patch.object(voice, "_set_state", wraps=voice._set_state)
        self.addCleanup(set_state.stop)
        states = set_state.start()
        app.time.perf_counter.return_value = 100.0
        voice.key_down("HOTKEY")
        app.time.perf_counter.return_value = 100.2
        voice.key_up("HOTKEY")
        app.time.perf_counter.return_value = 102.0  # the microphone took 1.8 s to open

        voice._handle_key_event(*voice.key_events.get_nowait())  # the press
        voice.hold_timer.fire()  # due at once: its hold is queued behind the release
        self._drain(voice)

        self.assertFalse(voice.recording)
        self.assertNotIn("recording", [c.args[0] for c in states.call_args_list])
        self.assertEqual(voice.last_tap_at, 100.2)

    def test_a_tap_macos_turned_off_is_turned_back_on(self):
        calls = []

        class Listener:
            _MODIFIER_FLAGS = {}

            def __init__(self, **_options):
                pass

            def _create_event_tap(self):
                return "TAP"

            def _handle_message(self, *args):
                calls.append(("handled", args[1]))

        keyboard = types.SimpleNamespace(
            Listener=Listener, KeyCode=types.SimpleNamespace(from_vk=lambda value: value)
        )
        enabled = [True]
        quartz = types.SimpleNamespace(
            kCGEventFlagMaskSecondaryFn=1 << 23,
            kCGEventFlagsChanged=12, kCGEventKeyUp=11,
            CGEventTapEnable=lambda tap, on: calls.append(("enable", tap, on)),
            CGEventTapIsEnabled=lambda _tap: enabled[0],
        )
        with mock.patch.dict(sys.modules, {"pynput": types.SimpleNamespace(keyboard=keyboard), "Quartz": quartz}):
            listener = app._listener("press", "release")
        listener._create_event_tap()

        listener._handle_message(None, 0xFFFFFFFE, None, None, False)  # kCGEventTapDisabledByTimeout
        listener._handle_message(None, 12, "event", None, False)  # flags changed: Fn
        self.assertEqual(calls, [("enable", "TAP", True), ("handled", 12)])

        calls.clear()
        self.assertTrue(listener.ensure_enabled())
        enabled[0] = False
        self.assertFalse(listener.ensure_enabled())
        self.assertEqual(calls, [("enable", "TAP", True)])

    def test_a_release_macos_never_tells_of_ends_the_recording(self):
        voice, _tap = self._tapper()
        ended, clock = threading.Event(), itertools.count(100)
        stop = voice.stop_recording
        app.time.perf_counter.side_effect = lambda: next(clock)
        with (mock.patch.object(app, "HELD_CHECK_S", 0.001), mock.patch.object(app, "_hotkey_is_up", return_value=True),
              mock.patch.object(voice, "stop_recording", lambda: (stop(), ended.set()))):
            voice.key_down("HOTKEY")
            voice.releases = lambda: (1, 0)
            voice._start_hotkey_thread()
            self.assertTrue(ended.wait(10), "nobody holds the key")
        self.assertFalse(voice.recording)
        self.assertFalse(voice.hotkey_held_queued, "it is not looked at any more")

    def test_typing_does_not_put_off_the_look_at_a_held_hotkey(self):
        voice, _tap = self._tapper()
        looked, clock = threading.Event(), itertools.count(100)
        app.time.perf_counter.side_effect = lambda: next(clock)
        voice.key_down("HOTKEY")

        def typed(*_event):  # the next key is there before the last one is handled
            voice.key_events.put(("up", "a", 0.0, False))

        with mock.patch.object(voice, "_handle_key_event", typed), mock.patch.object(voice, "_release_if_missed", looked.set):
            voice._start_hotkey_thread()
            self.assertTrue(looked.wait(10))
            voice._handle_key_event = lambda *_event: None  # the typing ends

    def test_a_held_hotkey_is_let_go_only_when_up_and_a_release_was_missed(self):
        voice, _tap = self._tapper()
        missed = (6, 3, True)
        for looks, let_go in (  # each look: releases macOS counted, those the listener was given just after, and
            ([missed, missed], True),                                               # whether macOS has the key up
            ([missed], False),
            ([missed] * 4, True),  # once
            ([(5, 3, True)] * 4, False),  # a key posted beside it made macOS forget the hotkey
            ([(7, 5, True), (9, 8, True), (11, 9, True)], False),  # keys posted fast, on their way as macOS counts them
            ([(7, 4, True), (9, 6, True)], True),  # typing goes on after it
            ([(6, 3, False)] * 4, False),
            ([missed, (6, 3, False), missed], False),
        ):
            with self.subTest(looks):
                voice.key_events.queue.clear()
                voice.hotkey_held_queued = False
                voice.found_missed = 1  # left by the press before
                voice.releases = lambda: (5, 3)
                voice.key_down("HOTKEY")
                for counted, heard, up in looks:
                    voice.releases = iter([(counted, 0), (99, heard)]).__next__
                    with mock.patch.object(app, "_hotkey_is_up", return_value=up):
                        voice._release_if_missed()
                    voice.releases = lambda: (5, 3)
                self.assertEqual([kind for kind, *_ in voice.key_events.queue], ["down", "up"] if let_go else ["down"])

    def test_a_release_read_as_a_second_press_ends_the_hold(self):
        voice, _tap = self._tapper()
        voice.releases = lambda: (5, 3)
        voice.key_down("HOTKEY")
        voice.key_down("HOTKEY")
        with mock.patch.object(app, "_hotkey_is_up", return_value=True):
            voice._release_if_missed()
            voice._release_if_missed()
        self.assertEqual([kind for kind, *_ in voice.key_events.queue], ["down", "down", "up"])

    def test_a_hotkey_that_stays_off_is_told_once_until_it_is_back(self):
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice._set_state("idle")
        on = types.SimpleNamespace(ensure_enabled=lambda: True)
        off = types.SimpleNamespace(ensure_enabled=lambda: False)

        def check(listener, times):
            with (mock.patch.object(app, "_notify") as notify, mock.patch.object(app.logger, "warning") as warning,
                  mock.patch.object(app.logger, "error") as error):
                for _ in range(times):
                    voice._keep_hotkey_on(listener)
            status = config.read_status()
            return notify.call_count, warning.call_count, error.call_count, status["state"], status["error"]

        self.assertEqual(check(off, 2), (0, 1, 0, "idle", ""), "macOS turned it off for a moment")
        self.assertEqual(check(on, 1), (0, 0, 0, "idle", ""))
        self.assertEqual(check(off, 4 * 3600), (1, 1, 1, "error", app.HOTKEY_OFF), "an hour: told once, logged twice")
        self.assertEqual(check(on, 1), (0, 0, 0, "idle", ""))
        voice._set_state("error", "the microphone is gone")
        check(off, 40)
        self.assertEqual(check(on, 1), (0, 0, 0, "error", "the microphone is gone"), "another error stays")

    def test_the_fn_key_is_a_modifier_for_the_listener(self):
        class KeyCode:
            def __init__(self, vk):
                self.vk = vk

            @classmethod
            def from_vk(cls, vk):
                return cls(vk)

            def __eq__(self, other):
                return self.vk == other.vk

            def __hash__(self):
                return hash(self.vk)

        class Listener:
            _MODIFIER_FLAGS = {KeyCode(0x36): 1 << 20}

            def __init__(self, on_press, on_release):
                self.callbacks = (on_press, on_release)

        pynput = types.ModuleType("pynput")
        pynput.keyboard = types.SimpleNamespace(
            Listener=Listener, KeyCode=KeyCode, Key=mock.Mock()
        )
        quartz = types.SimpleNamespace(
            kCGEventFlagMaskSecondaryFn=1 << 23,
            kCGEventFlagsChanged=12, kCGEventKeyUp=11,
        )

        with mock.patch.dict(sys.modules, {"pynput": pynput, "Quartz": quartz}):
            listener = app._listener("press", "release")
            self.assertEqual(app._resolve_hotkey("fn"), KeyCode(app.FN_VK))

        self.assertEqual(listener.callbacks, ("press", "release"))
        self.assertEqual(listener._MODIFIER_FLAGS[KeyCode(0x3F)], 1 << 23)
        self.assertEqual(listener._MODIFIER_FLAGS[KeyCode(0x36)], 1 << 20)
        self.assertEqual(app.FN_VK, 0x3F)

    def test_globe_key_warning_only_when_the_key_is_not_free(self):
        def run(_argv, **_kwargs):
            return app.subprocess.CompletedProcess(_argv, 0, stdout="0\n", stderr="")

        with mock.patch.object(app.subprocess, "run", side_effect=run):
            self.assertEqual(app.globe_key_warning(), "")

        def run_default(_argv, **_kwargs):
            return app.subprocess.CompletedProcess(
                _argv, 1, stdout="", stderr="missing"
            )

        with mock.patch.object(app.subprocess, "run", side_effect=run_default):
            self.assertIn(app.GLOBE_KEY_FIX, app.globe_key_warning())

        with mock.patch.object(
            app.subprocess, "run", side_effect=FileNotFoundError("defaults")
        ):
            self.assertEqual(app.globe_key_warning(), "", "not macOS: no warning")

    def test_a_double_tap_records_hands_free_until_the_next_tap(self):
        voice, tap = self._tapper()

        tap(at=100.0, held=0.1)
        tap(at=100.3, held=0.1)

        self.assertTrue(voice.latched)
        self.assertTrue(voice.recording, "still recording after the second release")
        self.assertEqual(config.read_status()["state"], "recording")
        self.assertTrue(config.read_status()["hands_free"], "the pill can say the next tap stops it")

        tap(at=110.0, held=0.1)

        self.assertFalse(voice.latched)
        self.assertFalse(voice.recording)
        self.assertTrue(voice.processing)
        _frames, duration = voice.jobs.get_nowait()
        self.assertGreater(duration, 9.0)

    def test_a_double_tap_opens_the_microphone_once_and_keeps_the_second_press_audio(self):
        voice, _tap = self._tapper()
        opened = app.sd.InputStream  # the _tapper's mock
        clock = app.time.perf_counter
        said = np.full((16, 1), 0.25, dtype=np.float32)

        clock.return_value = 100.0
        voice.on_press("HOTKEY")
        clock.return_value = 100.1
        voice.on_release("HOTKEY")
        clock.return_value = 100.3
        voice.on_press("HOTKEY")
        voice.audio_callback(said, len(said), None, None)  # spoken during the second tap
        clock.return_value = 100.4
        voice.on_release("HOTKEY")

        self.assertEqual(opened.call_count, 1)
        self.assertTrue(voice.latched)
        self.assertEqual(config.read_status()["state"], "recording")
        clock.return_value = 105.0
        voice.on_press("HOTKEY")
        voice.on_release("HOTKEY")
        frames, duration = voice.jobs.get_nowait()
        np.testing.assert_array_equal(np.concatenate(frames), said)
        self.assertAlmostEqual(duration, 4.7)  # from the second press

    def test_a_second_tap_after_the_default_input_changed_opens_the_new_microphone(self):
        voice, _tap = self._tapper()
        first, second = mock.Mock(), mock.Mock()
        app.sd.InputStream.side_effect = [first, second]
        default = [89]
        app._default_input_id.side_effect = lambda: default[0]  # the _tapper's patch
        clock = app.time.perf_counter

        clock.return_value = 100.0
        voice.on_press("HOTKEY")
        clock.return_value = 100.1
        voice.on_release("HOTKEY")
        default[0] = 90  # a headset connected between the taps
        clock.return_value = 100.3
        voice.on_press("HOTKEY")
        clock.return_value = 100.4
        voice.on_release("HOTKEY")

        self.assertTrue(voice.latched)
        self.assertIs(voice.stream.stream, second)
        self.assertEqual(voice.devices_input_id, 90)
        self.assertTrue(voice._await_mic_closed(5))
        first.close.assert_called_once()

    def test_a_double_tap_opens_once_when_the_default_input_cannot_be_read_between_taps(self):
        voice, tap = self._tapper()
        # read at the first open's check and its re-init, then unreadable at the second tap
        app._default_input_id.side_effect = [89, 89, None]

        tap(at=100.0, held=0.1)
        tap(at=100.3, held=0.1)

        self.assertTrue(voice.latched)
        self.assertEqual(app.sd.InputStream.call_count, 1)

    def test_a_lone_tap_keeps_the_microphone_only_until_a_second_tap_could_come(self):
        voice, _tap = self._tapper()
        stream = app.sd.InputStream.return_value
        clock = app.time.perf_counter
        clock.return_value = 100.0
        voice.on_press("HOTKEY")
        clock.return_value = 100.1
        voice.on_release("HOTKEY")

        kept = (voice.parked, voice.stream.stream is stream, stream.stop.called)
        voice.audio_callback(np.ones((8, 1), dtype=np.float32), 8, None, None)
        voice.park_timer.fire()
        self.assertTrue(voice._await_mic_closed(5))

        self.assertEqual(kept, (True, True, False))
        self.assertEqual(voice.frames, [], "no audio taken while the stream waits")
        self.assertFalse(voice.parked)
        self.assertIsNone(voice.stream)
        stream.stop.assert_called_once()
        stream.close.assert_called_once()

    def test_a_queued_second_press_wins_over_the_kept_streams_close(self):
        voice, _tap = self._tapper()
        opened = app.sd.InputStream
        clock = app.time.perf_counter

        def drain():
            while not voice.key_events.empty():
                voice._handle_key_event(*voice.key_events.get_nowait())

        clock.return_value = 100.0
        voice.key_down("HOTKEY")
        clock.return_value = 100.1
        voice.key_up("HOTKEY")
        drain()
        # the second tap is queued while the first press's microphone was slow, so the
        # kept stream's close, due DOUBLE_TAP_S after the first release, comes after it
        clock.return_value = 100.3
        voice.key_down("HOTKEY")
        clock.return_value = 100.45
        voice.key_up("HOTKEY")
        clock.return_value = 100.6
        voice.park_timer.fire()
        drain()

        self.assertEqual(opened.call_count, 1)
        self.assertTrue(voice.latched)
        self.assertTrue(voice.recording)
        opened.return_value.stop.assert_not_called()

    def test_two_taps_far_apart_do_not_latch(self):
        voice, tap = self._tapper()

        tap(at=100.0, held=0.1)
        tap(at=101.0, held=0.1)

        self.assertFalse(voice.latched)
        self.assertFalse(voice.recording)
        self.assertTrue(voice.jobs.empty())

    def test_holding_the_hotkey_still_transcribes_on_release(self):
        voice, tap = self._tapper()

        tap(at=100.0, held=2.0)

        self.assertFalse(voice.latched)
        self.assertTrue(voice.processing)
        self.assertFalse(voice.jobs.empty())

    def test_cleanup_examples_teach_digits_and_hash_prefixed_references(self):
        for mode, examples in backends.EXAMPLES.items():
            cleaned = " ".join(clean for _raw, clean in examples)
            self.assertIn("PR #359", cleaned, mode)
            self.assertIn("issue #42", cleaned, mode)
            self.assertIn("0.1", cleaned, mode)
            self.assertIn("digits", backends.PROMPTS[mode], mode)

    def test_cleanup_prompt_is_a_system_message_with_examples_then_the_text(self):
        messages = backends.cleanup_messages("raw words", "casual")

        self.assertEqual(messages[0]["role"], "system")
        self.assertEqual(messages[0]["content"], backends.PROMPTS["casual"])
        self.assertEqual(
            [m["role"] for m in messages[1:-1]],
            ["user", "assistant"] * len(backends.EXAMPLES["casual"]),
        )
        self.assertEqual(messages[-1], {"role": "user", "content": "raw words"})
        self.assertNotIn("raw words", "".join(m["content"] for m in messages[:-1]))

    def test_mlx_cleanup_sends_the_chat_messages_in_non_thinking_mode(self):
        cleaner = object.__new__(backends.MLXCleanup)
        self._patch_release_cache()
        cleaner.model = object()
        cleaner.tokenizer = mock.Mock()
        cleaner.tokenizer.apply_chat_template.return_value = "prompt"
        cleaner.tokenizer.encode.return_value = [1, 2, 3]
        cleaner.tokenizer.decode.side_effect = " ".join
        cleaner._decode = lambda *_args: (["Hello,", "there."], 0.0)

        text, ttft, total = cleaner.cleanup("hello um there", "strict")

        self.assertEqual(text, "Hello, there.")
        self.assertIsNotNone(ttft)
        self.assertGreaterEqual(total, ttft)
        cleaner.tokenizer.apply_chat_template.assert_called_once_with(
            backends.cleanup_messages("hello um there", "strict"),
            add_generation_prompt=True,
            enable_thinking=False,
        )

    class _ToyDecoder:
        """A greedy "model" over its whole history: it copies SOURCE, inserts 99 at
        every seventh output position and ends after 25 tokens. Any token a rollback
        leaves behind changes what it predicts next."""

        SOURCE = list(range(10, 40))
        EOS = 0

        def __init__(self, prompt):
            self.prompt_len = len(prompt)
            self.history = list(prompt)
            self.feeds = self.rollbacks = 0
            self.next = self._pick()

        def _pick(self):
            n = len(self.history) - self.prompt_len
            if n >= 25:
                return self.EOS
            if n % 7 == 6:
                return 99
            copied = [t for t in self.history[self.prompt_len :] if t != 99]
            return self.SOURCE[len(copied) % len(self.SOURCE)]

        def feed(self, tokens):
            self.feeds += 1
            picks = []
            for token in tokens:
                self.history.append(token)
                picks.append(self._pick())
            return picks

        def checkpoint(self):
            return len(self.history)

        def rollback(self, cp, fed):
            assert len(self.history) - cp == fed, "a rollback undoes exactly what was fed"
            self.rollbacks += 1
            del self.history[cp:]

    def test_lookup_decoding_returns_the_greedy_tokens_in_fewer_model_calls(self):
        greedy = self._ToyDecoder([1, 2, 3])
        lookup = self._ToyDecoder([1, 2, 3])
        source, eos = self._ToyDecoder.SOURCE, {self._ToyDecoder.EOS}

        expected = backends.lookup_decode(greedy, source, eos, 100, draft=0)
        tokens = backends.lookup_decode(lookup, source, eos, 100)

        self.assertEqual(tokens, expected)
        self.assertEqual(len(expected), 25)
        self.assertIn(99, expected)
        self.assertLess(lookup.feeds, greedy.feeds)
        self.assertGreater(lookup.rollbacks, 0, "some guesses crossed an inserted 99")

    def test_lookup_decoding_stops_at_max_tokens(self):
        source, eos = self._ToyDecoder.SOURCE, {self._ToyDecoder.EOS}

        expected = backends.lookup_decode(self._ToyDecoder([1]), source, eos, 10, draft=0)
        tokens = backends.lookup_decode(self._ToyDecoder([1]), source, eos, 10)

        self.assertEqual(tokens, expected)
        self.assertEqual(len(tokens), 10)

    def test_lookup_decoding_stops_at_an_end_token_inside_a_guess(self):
        class EndsAtZero(self._ToyDecoder):
            SOURCE = [5, 6, 7, 8, 0, 9, 10, 11, 12, 13]

            def _pick(self):  # copies SOURCE, so the guess and the model both hit 0
                n = len(self.history) - self.prompt_len
                return self.SOURCE[n] if n < len(self.SOURCE) else 0

        source = [5, 6, 7, 8, 0, 9, 10]

        tokens = backends.lookup_decode(EndsAtZero([5, 6, 7]), source, {0}, 50)

        self.assertEqual(tokens, [5, 6, 7, 8])

    def test_lookup_draft_follows_the_latest_match(self):
        source = [1, 2, 3, 4, 1, 2, 3, 5, 6]

        self.assertEqual(backends.lookup_draft([9, 1, 2, 3], source, 8, 3), [5, 6])
        self.assertEqual(backends.lookup_draft([2, 3], source, 8, 3), [])
        self.assertEqual(backends.lookup_draft([1, 2, 3], source, 0, 3), [])

    def test_mlx_cleanup_decodes_with_lookup_from_the_dictation(self):
        cleaner = object.__new__(backends.MLXCleanup)
        cleaner.model = object()
        cleaner.vocabulary = ()
        cleaner.tokenizer = mock.Mock()
        cleaner.tokenizer.eos_token_ids = [self._ToyDecoder.EOS]
        decoders = []

        def make(_model, _prefix, _cache, prompt):
            decoders.append(self._ToyDecoder(prompt))
            return decoders[-1]

        source = self._ToyDecoder.SOURCE
        with (
            mock.patch.object(backends, "_MLXDecoder", make),
            mock.patch.object(cleaner, "_prefix", return_value=([], None)) as prefix,
        ):
            tokens, ttft = cleaner._decode([1, 2, 3], "casual", source, 100)

        self.assertEqual(tokens, backends.lookup_decode(self._ToyDecoder([1, 2, 3]), source, {0}, 100, draft=0))
        self.assertLess(decoders[0].feeds, len(tokens), "guessed tokens skipped model calls")
        self.assertGreaterEqual(ttft, 0)
        prefix.assert_called_once_with("casual")

    def test_mlx_cleanup_rebuilds_a_prefix_the_prompt_no_longer_starts_with(self):
        cleaner = object.__new__(backends.MLXCleanup)
        cleaner.model = object()
        cleaner.tokenizer = mock.Mock()
        cleaner.tokenizer.eos_token_ids = [self._ToyDecoder.EOS]
        cleaner._prefix_key = ("casual", ())
        built = []

        def prefix(mode):
            built.append(cleaner._prefix_key)
            cleaner._prefix_key = (mode, ())
            return ([7, 7], None) if len(built) == 1 else ([1, 2], None)

        with (
            mock.patch.object(backends, "_MLXDecoder", lambda _m, p, _c, prompt: self._ToyDecoder(prompt)),
            mock.patch.object(cleaner, "_prefix", side_effect=prefix),
        ):
            cleaner._decode([1, 2, 3], "casual", self._ToyDecoder.SOURCE, 10)

        self.assertEqual(built, [("casual", ()), None], "the stale key was dropped, then rebuilt")

    def test_ollama_cleanup_uses_the_chat_api_with_the_same_messages(self):
        lines = [
            json.dumps({"message": {"role": "assistant", "content": "Hello, "}}),
            json.dumps({"message": {"role": "assistant", "content": "there."}}),
            json.dumps({"message": {"role": "assistant", "content": ""}, "done": True}),
        ]
        stream = mock.MagicMock()
        stream.__enter__.return_value = iter(line.encode() + b"\n" for line in lines)

        with mock.patch.object(
            backends.urllib.request, "urlopen", return_value=stream
        ) as urlopen:
            text, ttft, _total = backends.OllamaCleanup("m", "http://o").cleanup(
                "hello there", "casual"
            )

        request = urlopen.call_args.args[0]
        body = json.loads(request.data)
        self.assertEqual(text, "Hello, there.")
        self.assertIsNotNone(ttft)
        self.assertEqual(request.full_url, "http://o/api/chat")
        self.assertEqual(
            body,
            {
                "model": "m",
                "messages": backends.cleanup_messages("hello there", "casual"),
                "stream": True,
                "think": False,
                "options": {"temperature": 0, "num_predict": 68, "num_ctx": 4096},
            },
        )

    def test_ollama_cleanup_budgets_scripts_written_without_spaces_by_their_characters(self):
        """A Chinese, Japanese or Thai sentence is one whitespace word: its budget was 66
        tokens whatever its length, so a long one stopped at the limit and came back raw."""
        stream = mock.MagicMock()
        stream.__enter__.return_value = iter(
            [json.dumps({"message": {"content": "x"}, "done": True}).encode()]
        )
        sentence = "我觉得我们应该在星期五发布迁移，然后整个周末都要密切关注错误率。"  # 32 characters
        cases = [
            ("hello there", 68),  # English as before: two tokens a word
            (sentence * 10, 2 * 160 + 64),  # 320 characters, half of them as words
            ("Я думаю, что нам стоит выпустить миграцию", 2 * 17 + 64),  # 7 words, 34 letters
        ]
        for text, budget in cases:
            with self.subTest(text=text[:12]), mock.patch.object(
                backends.urllib.request, "urlopen", return_value=stream
            ) as urlopen:
                backends.OllamaCleanup("m", "http://o")._generate(text, "casual")
                body = json.loads(urlopen.call_args.args[0].data)
                self.assertEqual(body["options"]["num_predict"], budget)

    def _history_output(self, argv: list[str]) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cli.cmd_history(argv)
        return code, out.getvalue(), err.getvalue()

    def test_history_command_lists_recent_entries_oldest_first(self):
        for index in range(12):
            config.append_history(
                {
                    "audio_s": 7.2,
                    "stt_s": 0.5,
                    "cleanup_s": 0.2,
                    "raw": f"um entry {index}",
                    "clean": f"Entry {index}.",
                }
            )

        code, out, _err = self._history_output([])
        cleans = [line.strip() for line in out.splitlines() if line.startswith("  ")]

        self.assertEqual(code, 0)
        self.assertEqual(cleans, [f"Entry {i}." for i in range(2, 12)])
        self.assertIn("0:07 audio · stt 0.5s · clean 0.2s", out)

        code, out, _err = self._history_output(["-n", "2", "--raw"])
        self.assertEqual(code, 0)
        self.assertEqual(
            [line.strip() for line in out.splitlines() if line.startswith("  ")],
            [
                "raw:   um entry 10",
                "clean: Entry 10.",
                "raw:   um entry 11",
                "clean: Entry 11.",
            ],
        )

    def test_history_command_searches_raw_and_clean_text(self):
        config.append_history({"raw": "buy milk um", "clean": "Buy milk."})
        config.append_history({"raw": "call mum", "clean": "Call Mum."})
        config.append_history({"source": "/tmp/memo.opus", "raw": "hi", "clean": "Hi."})

        code, out, _err = self._history_output(["MUM"])
        self.assertEqual(code, 0)
        self.assertEqual(out.strip().splitlines()[-1].strip(), "Call Mum.")

        code, out, _err = self._history_output(["milk", "--json"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["clean"], "Buy milk.")

        code, out, _err = self._history_output(["memo"])
        self.assertEqual((code, out), (1, ""))
        self.assertIn("no transcriptions match 'memo'", _err)

        code, _out, _err = self._history_output(["opus"])
        self.assertEqual(code, 1, "source path is metadata, not searched text")

    def test_history_command_reports_an_empty_history(self):
        code, out, err = self._history_output([])

        self.assertEqual((code, out), (1, ""))
        self.assertIn("no transcriptions yet", err)

    def test_dictionary_terms_reach_the_prompt_and_replacements_the_text(self):
        config.write_dictionary(
            ["Parakeet", "Zscaler"], [("whisper flow", "Wispr Flow")]
        )

        terms, replacements = config.read_dictionary()
        self.assertEqual(terms, ["Parakeet", "Zscaler"])
        self.assertEqual(replacements, [("whisper flow", "Wispr Flow")])
        self.assertEqual(stat.S_IMODE(config.dictionary_path().stat().st_mode), 0o600)

        system = backends.cleanup_messages("x", "casual", terms)[0]["content"]
        self.assertIn("Parakeet, Zscaler", system)
        self.assertNotIn("Parakeet", backends.cleanup_messages("x")[0]["content"])

        self.assertEqual(
            config.apply_replacements(
                "I used Whisper Flow and whisperflow", replacements
            ),
            "I used Wispr Flow and whisperflow",
        )

    def test_replacements_apply_longest_heard_side_first_one_line_per_heard_side(self):
        # file order puts the short rule first and repeats a heard side; the iPhone's
        # rule (longest heard side first, the first line of a heard side) must win
        replacements = [
            ("york", "Yorkshire"),
            ("new york", "NYC"),
            ("York", "YORK"),
            ("big", "large"),
        ]

        self.assertEqual(
            config.ordered_replacements(replacements),
            [("new york", "NYC"), ("york", "Yorkshire"), ("big", "large")],
        )
        self.assertEqual(
            config.apply_replacements("new york and york are big", replacements),
            "NYC and Yorkshire are large",
        )
        self.assertEqual(
            config.replacements_fired("new york and york", replacements),
            ["new york => NYC", "york => Yorkshire"],
        )
        # lengths in code points, as the iPhone counts them (Unicode scalars): a decomposed
        # "á" is two, so "á b" is longer than "b cd" (tests/native/DictionarySyncTests.swift)
        self.assertEqual(
            config.apply_replacements("a\u0301 b cd", [("b cd", "Y"), ("a\u0301 b", "X")]),
            "X cd",
        )

    def test_dictionary_add_rereads_the_file_under_the_lock_the_icloud_sync_takes(self):
        config.write_dictionary(["Claude"], [])
        lock_path = config.dictionary_path().with_name("dictionary.lock")
        held = lock_path.open("a")
        fcntl.flock(held, fcntl.LOCK_EX)  # the menu app's sync, mid-merge
        output = io.StringIO()

        def add():
            with contextlib.redirect_stdout(output):
                cli.cmd_dictionary(["add", "marimo"])

        adding = threading.Thread(target=add)
        adding.start()
        time.sleep(0.2)
        with config.dictionary_path().open("a") as handle:  # the sync writes a download
            handle.write("Fluide\n")
        fcntl.flock(held, fcntl.LOCK_UN)
        held.close()
        adding.join(10)

        self.assertFalse(adding.is_alive())
        self.assertEqual(config.read_dictionary(), (["Claude", "Fluide", "marimo"], []))

    def test_replacements_are_literal_even_with_backslashes(self):
        text = config.apply_replacements(
            "path is c drive", [("c drive", r"C:\drive\1"), ("path", r"\g<0>")]
        )

        self.assertEqual(text, r"\g<0> is C:\drive\1")

    def test_dictionary_rewrite_keeps_user_comments(self):
        config.write_dictionary(["Alpha"], [])
        path = config.dictionary_path()
        path.write_text(path.read_text() + "# team names below\nBeta\n")

        config.write_dictionary(*config.read_dictionary())

        body = path.read_text()
        self.assertIn("# team names below", body)
        self.assertEqual(body.count("# v2t dictionary"), 1, "header emitted once")
        self.assertEqual(config.read_dictionary(), (["Alpha", "Beta"], []))

    def test_dictionary_apply_rewrites_a_transcript_and_reports_what_fired(self):
        config.write_dictionary(
            ["Parakeet"], [("Alpha Kive", "alphaXiv"), ("Gorel", "org-rl")]
        )
        transcript = Path(self.tempdir.name) / "raw.txt"
        transcript.write_text("Look at the Alpha Kive post, then alpha kive again.\n")

        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cli.cmd_dictionary(["apply", str(transcript)])

        self.assertEqual(code, 0)
        self.assertEqual(
            out.getvalue(), "Look at the alphaXiv post, then alphaXiv again.\n"
        )
        self.assertEqual(
            err.getvalue(), "1 of 2 replacements fired: Alpha Kive => alphaXiv\n"
        )

    def test_dictionary_apply_joins_spelled_acronyms_before_the_replacements(self):
        config.write_dictionary([], [("US", "U.S.")])

        out, err = io.StringIO(), io.StringIO()
        with (
            mock.patch.object(sys, "stdin", io.StringIO("in the U S office")),
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
        ):
            code = cli.cmd_dictionary(["apply"])

        self.assertEqual(code, 0)
        self.assertEqual(out.getvalue(), "in the U.S. office")
        self.assertEqual(err.getvalue(), "1 of 1 replacements fired: US => U.S.\n")

    def test_a_replacement_heard_as_spelled_letters_still_fires_after_the_join(self):
        config.write_dictionary([], [("A B testing", "A/B testing")])

        out, err = io.StringIO(), io.StringIO()
        with (
            mock.patch.object(sys, "stdin", io.StringIO("we ran A B testing")),
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(err),
        ):
            cli.cmd_dictionary(["apply"])

        self.assertEqual(out.getvalue(), "we ran A/B testing")
        self.assertEqual(err.getvalue(), "1 of 1 replacements fired: A B testing => A/B testing\n")

    def test_a_spelled_replacement_matches_spaced_lowercase_and_dotted_text(self):
        replacements = [
            ("A B testing", "A/B testing"), ("U.S.", "United States"), ("f a q page", "help page"), ("I B M", "IBM Corp"),
        ]

        for text, expected in [
            ("we ran a b testing", "we ran A/B testing"),
            ("in the US office", "in the United States office"),
            ("in the U.S. office", "in the United States office"),
            ("see the F A Q page", "see the help page"),
            ("so I B M said no", "so IBM Corp said no"),
        ]:
            with self.subTest(text=text):
                joined = config.join_spelled_acronyms(text)
                self.assertEqual(config.apply_replacements(joined, replacements), expected)

    def test_join_spelled_acronyms(self):
        cases = [
            # spaces, dots, hyphens, dot and space; two letters are enough
            ("try the C L I now", "try the CLI now"),
            ("an F.A.Q page", "an FAQ page"),
            ("the C-L-I flags", "the CLI flags"),
            ("ask the A. I. agent", "ask the AI agent"),
            ("a D B table", "a DB table"),
            ("all the F A Qs", "all the FAQs"),
            # a dotted acronym's last full stop stays only where a sentence can end
            ("the U.S. office", "the US office"),
            ("update the F.A.Q. Then ship", "update the F.A.Q. Then ship"),
            ("the U.S. Congress", "the U.S. Congress"),
            ("read the F.A.Q. 10 examples follow", "read the F.A.Q. 10 examples follow"),
            ("in the U. K. I've lived", "in the U. K. I've lived"),
            ("the U.K., for one", "the UK, for one"),
            ("open the F.A.Q.", "open the FAQ."),
            ("the U.V., for example", "the UV, for example"),
            # a space-separated run keeps the sentence's full stop
            ("from within B B. Next", "from within BB. Next"),
            # left alone: stutters, a clause's I, a sentence ending, single letters
            ("I I think so", "I I think so"),
            ("open the C L I I think", "open the CLI I think"),
            ("open the C L I I can use", "open the CLI I can use"),
            ("what does the C L I do?", "what does the CLI do?"),
            ("the F A Qs I wrote", "the FAQs I wrote"),
            ("the F A Qs' answers", "the FAQs' answers"),
            ("I S S H into the server", "I SSH into the server"),
            ("so I B M said no", "so IBM said no"),
            ("call the A. P. I endpoint", "call the A. P. I endpoint"),
            ("I chose option B. C was down", "I chose option B. C was down"),
            ("open the F.A.Q. I think", "open the FAQ. I think"),
            ("open the F.A.Q.\n", "open the FAQ.\n"),
            ('he said "see the F.A.Q."', 'he said "see the FAQ."'),
            ("the C L I and the agent", "the CLI and the agent"),
            ("go with option B. I think so", "go with option B. I think so"),
            ("plan B is fine", "plan B is fine"),
            ("the C L I's flags", "the CLI's flags"),
            ("the C L I'm using", "the C L I'm using"),
            ("a C L I-based tool", "a C L I-based tool"),
            ("Mr T and Mr B", "Mr T and Mr B"),
        ]
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(config.join_spelled_acronyms(text), expected)

    def test_dictionary_apply_reports_a_missing_file_instead_of_raising(self):
        config.write_dictionary([], [("a", "b")])

        err = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            code = cli.cmd_dictionary(["apply", "~/definitely-missing-transcript.txt"])

        self.assertEqual(code, 1)
        self.assertEqual(
            err.getvalue(),
            f"no such file: {Path.home() / 'definitely-missing-transcript.txt'}\n",
        )

    def test_dictionary_apply_reads_stdin_when_no_file_is_given(self):
        config.write_dictionary([], [("whisper flow", "Wispr Flow")])

        out = io.StringIO()
        with (
            mock.patch.object(sys, "stdin", io.StringIO("I use whisper flow daily")),
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = cli.cmd_dictionary(["apply"])

        self.assertEqual(code, 0)
        self.assertEqual(out.getvalue(), "I use Wispr Flow daily")

    def test_dictionary_edits_apply_without_a_restart(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.cleaner = mock.Mock(vocabulary=())
        config.write_dictionary(["Alpha"], [("a", "b")])

        voice.refresh_dictionary()
        self.assertEqual(voice.cleaner.vocabulary, ("Alpha",))

        config.write_dictionary(["Alpha", "Gamma"], [("a", "b")])
        os.utime(config.dictionary_path(), (1, 2_000_000_000))  # force a new mtime
        voice.refresh_dictionary()

        self.assertEqual(voice.cleaner.vocabulary, ("Alpha", "Gamma"))
        self.assertEqual(voice.replacements, [("a", "b")])

    def test_whisper_resolves_its_weights_once_and_transcribes_from_the_local_path(
        self,
    ):
        import types

        weights = Path(self.tempdir.name) / "snap"
        weights.mkdir()
        (weights / "weights.safetensors").write_bytes(b"w")
        whisper = types.SimpleNamespace(
            transcribe=mock.Mock(return_value={"text": " hi there "})
        )
        hub = types.SimpleNamespace(
            snapshot_download=mock.Mock(return_value=str(weights)),
            constants=types.SimpleNamespace(
                HF_HUB_CACHE=self.tempdir.name, HF_HUB_OFFLINE=False
            ),
        )
        with mock.patch.dict(
            sys.modules, {"mlx_whisper": whisper, "huggingface_hub": hub}
        ):
            stt = backends.WhisperSTT()
            self._patch_release_cache()
            text = stt.transcribe("a.wav")

        self.assertEqual(text, "hi there")
        hub.snapshot_download.assert_called_once_with(backends.WHISPER_DEFAULT)
        whisper.transcribe.assert_called_once_with(
            "a.wav", path_or_hf_repo=str(weights)
        )

    def test_whisper_uses_a_local_model_directory_as_is(self):
        import types

        local = Path(self.tempdir.name) / "whisper-local"
        local.mkdir()
        whisper = types.SimpleNamespace(
            transcribe=mock.Mock(return_value={"text": "ok"})
        )
        hub = types.SimpleNamespace(snapshot_download=mock.Mock())
        with mock.patch.dict(
            sys.modules, {"mlx_whisper": whisper, "huggingface_hub": hub}
        ):
            stt = backends.WhisperSTT(str(local))
            self._patch_release_cache()
            stt.transcribe("a.wav")

        hub.snapshot_download.assert_not_called()
        whisper.transcribe.assert_called_once_with("a.wav", path_or_hf_repo=str(local))

    def test_whisper_hands_back_mlx_freed_buffers_after_each_file(self):
        """Parakeet and Qwen3-ASR empty MLX's buffer cache after each piece; Whisper did not,
        so with Ollama or no cleanup the cache grew from dictation to dictation."""
        import types

        local = Path(self.tempdir.name) / "whisper-local"
        local.mkdir()
        whisper = types.SimpleNamespace(transcribe=mock.Mock(return_value={"text": "ok"}))
        with mock.patch.dict(sys.modules, {"mlx_whisper": whisper, "huggingface_hub": types.SimpleNamespace(snapshot_download=mock.Mock())}):
            stt = backends.WhisperSTT(str(local))
        release = self._patch_release_cache()
        self.assertEqual(stt.transcribe("a.wav"), "ok")
        release.assert_called_once_with()
        whisper.transcribe.side_effect = RuntimeError("Metal ran out")
        with self.assertRaises(RuntimeError):
            stt.transcribe("a.wav")
        self.assertEqual(release.call_count, 2, "a failed decode lets go of its buffers too")

    def test_whisper_snapshot_without_weights_is_retried_online(self):
        import types

        cache = Path(self.tempdir.name) / "hub"
        snapshot = cache / "models--org--w" / "snapshots" / "abc"
        snapshot.mkdir(parents=True)
        (snapshot / "config.json").write_text("{}")
        constants = types.SimpleNamespace(HF_HUB_CACHE=str(cache), HF_HUB_OFFLINE=False)
        seen = []

        def snapshot_download(_repo):
            seen.append(constants.HF_HUB_OFFLINE)
            if not constants.HF_HUB_OFFLINE:
                (snapshot / "weights.safetensors").write_bytes(b"w")
            return str(snapshot)

        hub = types.SimpleNamespace(
            snapshot_download=snapshot_download, constants=constants
        )
        whisper = types.SimpleNamespace(
            transcribe=mock.Mock(return_value={"text": "ok"})
        )
        with mock.patch.dict(
            sys.modules, {"mlx_whisper": whisper, "huggingface_hub": hub}
        ):
            stt = backends.WhisperSTT("org/w")

        self.assertEqual(seen, [True, False], "offline first, then online to finish")
        self.assertEqual(stt.model_path, str(snapshot))

    def test_dictionary_rewrite_dedupes_case_insensitively_and_keeps_comments_out(self):
        config.write_dictionary(["Orx", "orx", "GSK"], [("a", "b"), ("A", "B")])

        terms, replacements = config.read_dictionary()

        self.assertEqual((terms, replacements), (["Orx", "GSK"], [("a", "b")]))
        self.assertTrue(
            config.dictionary_path().read_text().startswith("# v2t dictionary")
        )

    def test_dictionary_import_merges_wispr_entries_read_only(self):
        import sqlite3

        db = Path(self.tempdir.name) / "flow.sqlite"
        con = sqlite3.connect(db)
        con.execute(
            "create table Dictionary (phrase text, replacement text, isDeleted int, frequencyUsed int)"
        )
        con.executemany(
            "insert into Dictionary values (?, ?, ?, ?)",
            [
                ("Parakeet", None, 0, 5),
                ("gsk", "GSK", 0, 9),
                ("Deleted", None, 1, 1),
                ("Same", "same", 0, 0),
            ],
        )
        con.commit()
        con.close()
        config.write_dictionary(["Existing"], [])

        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = cli.cmd_dictionary(["import-wispr", "--db", str(db)])

        terms, replacements = config.read_dictionary()
        self.assertEqual(code, 0)
        self.assertEqual(terms, ["Existing", "Parakeet"])
        self.assertEqual(replacements, [("gsk", "GSK"), ("Same", "same")])
        self.assertIn("imported 3 new entries", out.getvalue())

    def test_cached_models_load_without_hub_revision_checks(self):
        import types

        cache = Path(self.tempdir.name) / "hub"
        snapshot = cache / "models--org--cached" / "snapshots" / "abc"
        snapshot.mkdir(parents=True)
        (snapshot / "config.json").write_text("{}")
        constants = types.SimpleNamespace(HF_HUB_CACHE=str(cache), HF_HUB_OFFLINE=False)
        seen = []

        def loader():
            seen.append(constants.HF_HUB_OFFLINE)
            return "model"

        with mock.patch.dict(
            sys.modules, {"huggingface_hub": types.SimpleNamespace(constants=constants)}
        ):
            self.assertEqual(backends.load_cache_first("org/cached", loader), "model")
            self.assertEqual(backends.load_cache_first("org/missing", loader), "model")

        self.assertEqual(seen, [True, False], "offline only when the snapshot exists")
        self.assertFalse(constants.HF_HUB_OFFLINE, "flag restored afterwards")

    def test_partial_cache_falls_back_to_an_online_load(self):
        import types

        cache = Path(self.tempdir.name) / "hub"
        snapshot = cache / "models--org--partial" / "snapshots" / "abc"
        snapshot.mkdir(parents=True)
        (snapshot / "config.json").write_text("{}")
        constants = types.SimpleNamespace(HF_HUB_CACHE=str(cache), HF_HUB_OFFLINE=False)
        attempts = []

        def loader():
            attempts.append(constants.HF_HUB_OFFLINE)
            if constants.HF_HUB_OFFLINE:
                raise OSError("weights not in cache")
            return "model"

        with mock.patch.dict(
            sys.modules, {"huggingface_hub": types.SimpleNamespace(constants=constants)}
        ):
            self.assertEqual(backends.load_cache_first("org/partial", loader), "model")

        self.assertEqual(attempts, [True, False])
        self.assertFalse(constants.HF_HUB_OFFLINE)

    def _warm(self, make_stt, make_cleanup):
        """warmup, then the cleanup load run() makes once the hotkey is live."""
        config.ensure_dirs()
        voice = app.VoiceToText(config.Config())
        voice.cfg.preview = ""
        with (
            mock.patch.object(backends, "make_stt", side_effect=make_stt),
            mock.patch.object(backends, "make_cleanup", side_effect=make_cleanup),
        ):
            voice.warmup()
            voice._load_deferred_cleanup()
        return voice

    @staticmethod
    def _cleaner(*_args):
        return mock.Mock(model_id="cleaner", cleanup=mock.Mock(return_value=("Clean words.", 0.1, 0.2)))

    def test_warmup_loads_the_speech_model_and_leaves_cleanup_for_after_the_hotkey(self):
        config.ensure_dirs()
        voice = app.VoiceToText(config.Config())
        voice.cfg.preview = ""
        make_cleanup = mock.Mock(side_effect=self._cleaner)
        with (
            mock.patch.object(backends, "make_stt", side_effect=self._stt),
            mock.patch.object(backends, "make_cleanup", make_cleanup),
        ):
            voice.warmup()

        self.assertIsNotNone(voice.stt)
        make_cleanup.assert_not_called()
        self.assertTrue(voice.cleanup_pending)

    def test_warmup_with_cleanup_off_leaves_nothing_to_load(self):
        config.ensure_dirs()
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.cfg.preview = ""
        with mock.patch.object(backends, "make_stt", side_effect=self._stt):
            voice.warmup()

        self.assertFalse(voice.cleanup_pending)

    def test_the_hotkey_goes_live_before_the_cleanup_model_loads(self):
        """#212: the status says idle (with cleanup_loading) and the listener runs before
        the cleanup model loads; a setting changed during that load applies after it."""
        config.ensure_dirs()
        voice = app.VoiceToText(config.Config())
        voice.cfg.preview = ""
        events = []
        handlers = {}

        class Listener:
            def __init__(self, *_args, **_kwargs):
                pass

            def __enter__(self):
                events.append("listener")
                return self

            def __exit__(self, *_):
                pass

            def is_alive(self):
                return True

        def make_cleanup(*args):
            status = config.read_status()
            events.append(("cleanup", status["state"], status["cleanup_loading"]))
            handlers[signal.SIGHUP](signal.SIGHUP, None)  # a setting changes meanwhile
            return self._cleaner(*args)

        def apply():
            events.append(("apply", voice.cleaner is not None, config.read_status()["cleanup_loading"]))
            voice.stopping = True  # leave the loop

        with (
            mock.patch.object(app, "_listener", Listener),
            mock.patch.object(app, "_resolve_hotkey", return_value=object()),
            mock.patch.object(app, "globe_key_warning", return_value=""),
            mock.patch.object(app.signal, "signal", side_effect=lambda signum, handler: handlers.__setitem__(signum, handler)),
            mock.patch.object(voice, "_start_hotkey_thread"),
            mock.patch.object(backends, "make_stt", side_effect=self._stt),
            mock.patch.object(backends, "make_cleanup", side_effect=make_cleanup),
            mock.patch.object(voice, "_apply_settings", side_effect=apply),
        ):
            voice.run()

        self.assertEqual(events, ["listener", ("cleanup", "idle", True), ("apply", True, False)])

    def test_a_dictation_released_while_cleanup_loads_waits_for_it_then_pastes_it_cleaned(self):
        voice = app.VoiceToText(config.Config(save_history=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = mock.Mock(transcribe=mock.Mock(return_value="raw words"))
        voice.cleanup_pending = True
        voice.recording = True
        voice.frames = [np.ones((8, 1), dtype=np.float32)]

        voice.stop_recording()

        self.assertEqual(config.read_status()["state"], "loading-cleanup")
        with mock.patch.object(backends, "make_cleanup", side_effect=self._cleaner):
            voice._load_deferred_cleanup()
        self.assertEqual(config.read_status()["state"], "loading-cleanup")  # not Ready meanwhile
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_next(timeout=0)

        paste.assert_called_once_with("Clean words.")
        self.assertFalse(voice.processing)

    def test_a_failed_cleanup_load_keeps_a_waiting_dictation_in_history_unpasted(self):
        voice = app.VoiceToText(config.Config(save_history=True))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = mock.Mock(transcribe=mock.Mock(return_value="raw words"))
        voice.cleanup_pending = True
        voice.recording = True
        voice.frames = [np.full((8, 1), 0.1, dtype=np.float32)]
        voice.stop_recording()

        with (
            mock.patch.object(backends, "make_cleanup", side_effect=SystemExit("cleanup needs mlx-lm")),
            mock.patch.object(voice, "paste_to_cursor") as paste,
            mock.patch.object(app.config, "append_history") as history,
            self.assertRaises(SystemExit),
        ):
            voice._load_deferred_cleanup()

        paste.assert_not_called()
        row = history.call_args.args[0]
        self.assertEqual((row["raw"], row["outcome"]),
                         ("raw words", "error: cleanup model failed to load: cleanup needs mlx-lm"))
        self.assertTrue(voice.jobs.empty())
        self.assertTrue(voice.stopping)

    def test_a_stop_during_the_cleanup_load_is_not_taken_for_a_failed_load(self):
        voice = app.VoiceToText(config.Config(save_history=True))
        voice.startup_complete = True
        voice.cleanup_pending = True
        voice.recording = True  # the hotkey still held: Stop drops it

        with (
            mock.patch.object(backends, "make_cleanup", side_effect=lambda *_: voice._handle_signal(signal.SIGTERM)),
            mock.patch.object(app.config, "append_history") as history,
            self.assertRaises(SystemExit),
        ):
            voice._load_deferred_cleanup()

        history.assert_not_called()
        self.assertEqual(voice.cleanup_failed, "")

    def test_a_failed_cleanup_load_after_a_stop_still_keeps_the_waiting_dictation(self):
        """A Stop with a released dictation waiting lets the load go on; if it then fails
        with its own SystemExit, the dictation still goes to history."""
        voice = app.VoiceToText(config.Config(save_history=True))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.startup_complete = True
        voice.stt = mock.Mock(transcribe=mock.Mock(return_value="raw words"))
        voice.cleanup_pending = True
        voice.recording = True
        voice.frames = [np.full((8, 1), 0.1, dtype=np.float32)]
        voice.stop_recording()  # released: processing
        voice._handle_signal(signal.SIGTERM)  # does not raise: a dictation waits

        with (
            mock.patch.object(backends, "make_cleanup", side_effect=SystemExit("cleanup needs mlx-lm")),
            mock.patch.object(voice, "paste_to_cursor") as paste,
            mock.patch.object(app.config, "append_history") as history,
            self.assertRaises(SystemExit),
        ):
            voice._load_deferred_cleanup()

        paste.assert_not_called()
        self.assertEqual(history.call_args.args[0]["raw"], "raw words")

    def test_the_cleanup_load_ending_keeps_an_undo_window_on_screen(self):
        voice = app.VoiceToText(config.Config())
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.cleanup_pending = True
        voice._set_state("cancelled")

        with mock.patch.object(backends, "make_cleanup", side_effect=self._cleaner):
            voice._load_deferred_cleanup()

        self.assertEqual(config.read_status()["state"], "cancelled")
        self.assertFalse(voice.cleanup_pending)

    def test_a_stop_while_cleanup_loads_exits_at_once_unless_a_dictation_waits(self):
        voice = app.VoiceToText(config.Config())
        voice.startup_complete = True
        voice.cleanup_pending = True
        with self.assertRaises(SystemExit):
            voice._handle_signal(signal.SIGTERM)

        waiting = app.VoiceToText(config.Config())
        waiting.startup_complete = True
        waiting.cleanup_pending = True
        waiting.processing = True  # released: it is pasted before the engine stops
        waiting._handle_signal(signal.SIGTERM)
        self.assertTrue(waiting.stopping)

    @staticmethod
    def _stt(*_args):
        return mock.Mock(sample_rate=16000, decode=mock.Mock(return_value=""), streaming=False)

    class _Helper:
        """Stands in for the helper process that prepares Core ML's speech model (#244)."""

        def __init__(self, code=0, on_wait=None):
            self.pid, self.code, self.on_wait, self.killed = 4242, code, on_wait, False

        def wait(self):
            if self.on_wait:
                self.on_wait()
            return self.code

        def poll(self):
            return None if not self.killed and self.on_wait else self.code

        def kill(self):
            self.killed = True

    def test_only_core_ml_prepares_its_speech_model_in_a_helper_process(self):
        coreml = app.VoiceToText(config.Config(backend="parakeet-coreml", stt_model=""))
        mlx = app.VoiceToText(config.Config(backend="parakeet"))
        with mock.patch.object(app.subprocess, "Popen", return_value=self._Helper()) as popen:
            self.assertFalse(self.real_prime_stt(mlx))
            popen.assert_not_called()
            self.assertTrue(self.real_prime_stt(coreml))

        self.assertEqual(popen.call_args.args[0], [sys.executable, "-c", app.STT_PRIMER, "", ""])
        self.assertIs(coreml.stt_primer, popen.return_value)

        # with Nemotron's preview on, the helper prepares it too (Core ML as well)
        preview = app.VoiceToText(config.Config(backend="parakeet-coreml", stt_model="", preview="nemotron",
                                                preview_language="es"))
        with mock.patch.object(app.subprocess, "Popen", return_value=self._Helper()) as popen:
            self.real_prime_stt(preview)
        self.assertEqual(popen.call_args.args[0], [sys.executable, "-c", app.STT_PRIMER, "", "es"])

    def test_the_helper_script_prepares_the_speech_model_and_the_preview_it_is_given(self):
        """STT_PRIMER run as the helper runs it, with the models faked: the speech model
        always, Nemotron only with a language, and a failed preview is not fatal."""
        fake = (
            "import sys, types\n"
            "calls = []\n"
            "backends = types.SimpleNamespace(make_stt=lambda *a: calls.append(('stt',) + a))\n"
            "def stream(language):\n"
            "    calls.append(('nemotron', language))\n"
            "    if language == 'xx': raise RuntimeError('no such language')\n"
            "nemotron = types.SimpleNamespace(NemotronStream=stream)\n"
            "import v2t\n"
            "sys.modules['v2t.backends'], sys.modules['v2t.nemotron'] = backends, nemotron\n"
            "v2t.backends, v2t.nemotron = backends, nemotron\n"
            "import atexit; atexit.register(lambda: print(calls))\n"
        )
        for language, expected in (("", "[('stt', 'parakeet-coreml', 'm')]"),
                                   ("es", "[('stt', 'parakeet-coreml', 'm'), ('nemotron', 'es')]"),
                                   ("xx", "[('stt', 'parakeet-coreml', 'm'), ('nemotron', 'xx')]")):
            ran = subprocess.run([sys.executable, "-c", fake + app.STT_PRIMER, "m", language],
                                 capture_output=True, text=True)
            self.assertEqual((ran.returncode, ran.stdout.strip()), (0, expected))
            self.assertEqual("did not prepare" in ran.stderr, language == "xx")

    def test_the_hotkey_goes_live_while_a_helper_prepares_the_speech_model(self):
        """#244: Core ML's preparation holds the GIL for up to 28 s, so it runs in a helper
        process while the status says idle (with stt_loading) and the listener runs; the
        cleanup model loads meanwhile, and the engine loads the speech model after the helper."""
        config.ensure_dirs()
        voice = app.VoiceToText(config.Config())
        voice.cfg.preview = ""
        events = []

        class Listener:
            def __init__(self, *_args, **_kwargs):
                pass

            def __enter__(self):
                events.append("listener")
                return self

            def __exit__(self, *_):
                pass

            def is_alive(self):
                return True

        def helper_waits():
            status = config.read_status()
            events.append(("helper", status["state"], status["stt_loading"], voice.stt is None))

        def make_stt(*args):
            events.append("stt")
            voice.stopping = True  # leave the loop
            return self._stt(*args)

        def make_cleanup(*args):
            events.append(("cleanup", config.read_status()["stt_loading"]))
            return self._cleaner(*args)

        with (
            mock.patch.object(app, "_listener", Listener),
            mock.patch.object(app, "_resolve_hotkey", return_value=object()),
            mock.patch.object(app, "globe_key_warning", return_value=""),
            mock.patch.object(app.signal, "signal"),
            mock.patch.object(voice, "_start_hotkey_thread"),
            mock.patch.object(app.VoiceToText, "_prime_stt", self.real_prime_stt),
            mock.patch.object(app.subprocess, "Popen", return_value=self._Helper(on_wait=helper_waits)),
            mock.patch.object(backends, "make_stt", side_effect=make_stt),
            mock.patch.object(backends, "make_cleanup", side_effect=make_cleanup),
        ):
            voice.run()

        self.assertEqual(events, ["listener", ("cleanup", True), ("helper", "idle", True, True), "stt"])

    def test_a_dictation_released_while_the_speech_model_loads_waits_for_it_then_pastes(self):
        voice = app.VoiceToText(config.Config(save_history=False, cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt_pending, voice.stt_primer = True, self._Helper()
        voice.recording = True
        voice.frames = [np.ones((8, 1), dtype=np.float32)]

        voice.stop_recording()

        self.assertEqual(config.read_status()["state"], "loading-stt")
        stt = mock.Mock(sample_rate=16000, streaming=False, decode=mock.Mock(side_effect=["", "raw words"]))
        with mock.patch.object(backends, "make_stt", return_value=stt):
            voice._load_deferred_stt()
        self.assertEqual(config.read_status()["state"], "loading-stt")  # not Ready meanwhile
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_next(timeout=0)

        paste.assert_called_once_with("raw words")
        self.assertFalse(voice.stt_pending)

    def test_the_speech_model_and_preview_load_only_once_no_recording_is_open(self):
        """Core ML's load holds the GIL, which would stall an open recording's audio; the
        Nemotron preview is Core ML too."""
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.cfg.preview = "nemotron"
        voice.stt_pending, voice.stt_primer = True, self._Helper()
        voice.recording = True
        open_at_load = []

        def recording_ends(_seconds):
            voice.recording = False

        def make_stt(*args):
            open_at_load.append(("stt", voice.recording))
            return mock.Mock(sample_rate=16000, decode=mock.Mock(return_value=""), streaming=True)

        def load_preview():
            open_at_load.append(("preview", voice.recording))

        with (
            mock.patch.object(app.time, "sleep", side_effect=recording_ends) as sleep,
            mock.patch.object(backends, "make_stt", side_effect=make_stt),
            mock.patch.object(voice, "_load_preview", side_effect=load_preview),
        ):
            voice._load_deferred_stt()

        sleep.assert_called_once()
        self.assertEqual(open_at_load, [("stt", False), ("preview", False)])

    def test_escape_during_the_speech_model_load_does_not_wait_for_its_lock(self):
        """The load holds lifecycle_lock throughout; Esc on the event tap waited
        ESC_LOCK_WAIT_S for it each time, holding up every key."""
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.stt_pending, voice.stt_primer = True, self._Helper()
        waited = []

        def make_stt(*args):
            def press():
                began = time.perf_counter()
                voice.key_down(types.SimpleNamespace(name="esc"))
                waited.append((time.perf_counter() - began, voice.escape_consumed))

            tap = threading.Thread(target=press)
            tap.start()
            tap.join(5)
            return mock.Mock(sample_rate=16000, decode=mock.Mock(return_value=""), streaming=False)

        with mock.patch.object(backends, "make_stt", side_effect=make_stt):
            voice._load_deferred_stt()

        (seconds, consumed), = waited
        self.assertLess(seconds, app.ESC_LOCK_WAIT_S / 2)
        self.assertFalse(consumed, "nothing to cancel: the app gets it")
        self.assertFalse(voice.models_loading)

    def test_a_failed_speech_model_load_keeps_a_waiting_dictation_and_its_audio(self):
        voice = app.VoiceToText(config.Config(save_history=True))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt_pending, voice.stt_primer = True, self._Helper(code=1)
        voice.recording = True
        voice.frames = [np.full((1600, 1), 0.1, dtype=np.float32)]
        voice.stop_recording()

        with (
            mock.patch.object(backends, "make_stt", side_effect=SystemExit("no Core ML files")),
            mock.patch.object(app.config, "append_history") as history,
            self.assertRaises(SystemExit),
        ):
            voice._load_deferred_stt()

        self.assertEqual(history.call_args.args[0]["outcome"], "error: speech model failed to load: no Core ML files")
        self.assertEqual(wavfile.read(config.last_audio_path())[1].shape, (1600,))
        self.assertTrue(voice.jobs.empty())
        self.assertTrue(voice.stopping)

    def test_a_failed_cleanup_load_while_the_helper_prepares_still_keeps_the_waiting_dictation(self):
        """The cleanup model loads while the helper prepares the speech model (#244); if it
        fails, the speech model is loaded first so the dictation in hand reaches history."""
        voice = app.VoiceToText(config.Config(save_history=True))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt_pending, voice.stt_primer = True, self._Helper()
        voice.cleanup_pending = True
        voice.recording = True
        voice.frames = [np.full((8, 1), 0.1, dtype=np.float32)]
        voice.stop_recording()
        stt = mock.Mock(sample_rate=16000, streaming=False, decode=mock.Mock(side_effect=["", "raw words"]))

        with (
            mock.patch.object(backends, "make_cleanup", side_effect=SystemExit("cleanup needs mlx-lm")),
            mock.patch.object(backends, "make_stt", return_value=stt),
            mock.patch.object(voice, "paste_to_cursor") as paste,
            mock.patch.object(app.config, "append_history") as history,
            self.assertRaises(SystemExit),
        ):
            voice._load_deferred_cleanup()

        paste.assert_not_called()
        self.assertEqual(history.call_args.args[0]["raw"], "raw words")
        self.assertFalse(voice.stt_pending)

    def test_a_failed_helper_leaves_the_engine_to_load_the_speech_model_itself(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        voice.stt_pending, voice.stt_primer = True, self._Helper(code=1)
        with mock.patch.object(backends, "make_stt", side_effect=self._stt) as make_stt:
            voice._load_deferred_stt()

        make_stt.assert_called_once()
        self.assertIsNotNone(voice.stt)
        self.assertFalse(voice.stt_pending)

    def test_a_stop_while_the_helper_prepares_exits_at_once_and_ends_the_helper(self):
        config.ensure_dirs()
        voice = app.VoiceToText(config.Config())
        voice.startup_complete = True
        voice.stt_pending = True
        helper = voice.stt_primer = self._Helper(on_wait=lambda: None)
        with self.assertRaises(SystemExit):
            voice._handle_signal(signal.SIGTERM)

        voice.shutdown()

        self.assertTrue(helper.killed)

    def test_a_cleanup_model_that_fails_to_load_still_stops_the_engine(self):
        with self.assertRaises(SystemExit):
            self._warm(self._stt, mock.Mock(side_effect=SystemExit("cleanup needs mlx-lm")))

    def test_cleanup_benchmark_skips_a_missing_engine(self):
        with (
            mock.patch.object(
                backends, "make_cleanup", side_effect=SystemExit("missing dependency")
            ),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            results = bench.bench_cleanup(["mlx:model"], ["sample"], 1, "")

        self.assertIsNone(results["mlx:model"])

    def test_benchmark_repeat_must_be_positive(self):
        with (
            contextlib.redirect_stderr(io.StringIO()),
            self.assertRaises(SystemExit),
        ):
            bench.main(["--repeat", "0"])


    # --- a stream delivering at another rate than it was opened at (#241) -----------
    @staticmethod
    def _meter(*stretches):
        """A RateMeter fed (seconds, rate) stretches in 10 ms blocks; a rate of 0 is a
        gap of that many seconds with no blocks (a device going away)."""
        meter, now = app.RateMeter(), 100.0
        for seconds, rate in stretches:
            if not rate:
                now += seconds
                continue
            for _ in range(round(seconds / 0.01)):
                now += 0.01
                meter.add(now, round(rate * 0.01))
        return meter

    def test_the_rate_meter_finds_the_rate_frames_really_arrive_at(self):
        self.assertEqual(self._meter((3, 16000)).segments(16000), [(0, 48000, 16000)])
        self.assertEqual(self._meter((3, 48000)).segments(16000), [(0, 144000, 48000)])
        self.assertEqual(self._meter((3, 44100)).segments(16000), [(0, 132300, 44100)])
        # other rates CoreAudio devices run at (a 24 kHz headset, a 32 kHz one)
        self.assertEqual(self._meter((3, 24000)).segments(16000), [(0, 72000, 24000)])
        self.assertEqual(self._meter((3, 32000)).segments(16000), [(0, 96000, 32000)])
        self.assertEqual(self._meter((3, 22050)).segments(16000), [(0, 66000, 22050)])  # 220 frames a 10 ms block

    def test_the_rate_meter_splits_a_recording_whose_device_went_away_mid_stream(self):
        meter = self._meter((2, 16000), (1.0, 0), (3, 48000))
        self.assertEqual(meter.segments(16000), [(0, 32000, 16000), (32000, 176000, 48000)])

    def _assert_switch(self, meter, before_s: float, after_s: float, rate: int):
        """`meter` holds before_s at 16 kHz then after_s at `rate`: two runs, the switch
        placed within 20 ms (two blocks) of where it was."""
        runs = meter.segments(16000)
        switch = round(16000 * before_s)
        self.assertEqual([r for *_x, r in runs], [16000, rate], runs)
        self.assertEqual((runs[0][0], runs[-1][1]), (0, switch + round(rate * after_s)))
        self.assertLessEqual(abs(runs[0][1] - switch), round(rate * 0.02), runs)

    def test_the_rate_meter_places_a_switch_with_no_pause(self):
        for before in (2.0, 2.5, 2.3):
            with self.subTest(before=before):
                self._assert_switch(self._meter((before, 16000), (3, 48000)), before, 3, 48000)

    def test_the_rate_meter_corrects_a_short_mismatched_tail(self):
        for before, after in ((2.5, 1.7), (3.0, 1.2), (2.5, 0.8), (3.0, 0.4)):
            with self.subTest(before=before, after=after):
                self._assert_switch(self._meter((before, 16000), (after, 48000)), before, after, 48000)
        # after a pause, as when the microphone goes away, the tail is measured alone
        meter = self._meter((2, 16000), (1.0, 0), (0.4, 48000))
        self.assertEqual(meter.segments(16000), [(0, 32000, 16000), (32000, 51200, 48000)])

    def test_the_rate_meter_is_not_fooled_by_a_stalled_callback_and_its_burst(self):
        # the callback held back (a GC pass, a decode holding the GIL) while PortAudio
        # buffered, then the backlog arriving microseconds apart; a stall across a
        # window's end, a stall within one, and one past RATE_GAP_S
        for stall in (0.3, 0.45, 0.8):
            for at in (0.9, 1.5, 2.95):
                meter, now, sent = app.RateMeter(), 100.0, 0
                for index in range(500):  # 5 s of 16 kHz in 10 ms blocks
                    due = 100.0 + 0.01 * (index + 1)
                    if at <= due - 100.0 < at + stall:
                        due = 100.0 + at + stall + 1e-5 * index  # held back
                    now = max(now, due)
                    meter.add(now, 160)
                    sent += 160
                with self.subTest(stall=stall, at=at):
                    self.assertEqual(meter.segments(16000), [(0, sent, 16000)])

    def test_the_rate_meter_reads_jittery_stalled_recordings_at_the_rate_asked_for(self):
        import random

        rng = random.Random(11)
        misread = []
        for _ in range(300):  # 1 to 8 s at 16 kHz, one or two stalls of 50 ms to 1.2 s
            seconds = rng.uniform(1, 8)
            stalls = [(rng.uniform(0, seconds), rng.uniform(0.05, 1.2)) for _ in range(rng.randint(1, 2))]
            meter, now = app.RateMeter(), 100.0
            for index in range(int(seconds / 0.01)):
                due = 100.0 + 0.01 * (index + 1) + abs(rng.gauss(0, 0.002))  # arrival jitter
                for at, stall in stalls:
                    if at <= due - 100.0 < at + stall:
                        due = 100.0 + at + stall + 1e-5 * index
                now = max(now, due)
                meter.add(now, 160)
            if [rate for *_x, rate in meter.segments(16000)] != [16000]:
                misread.append((round(seconds, 2), stalls))
        self.assertEqual(misread, [])

    def test_the_rate_meter_does_not_judge_a_few_large_blocks(self):
        meter = app.RateMeter()
        for index, samples in enumerate((80000, 16000, 8000)):
            meter.add(100.0 + 0.3 * index, samples)
        self.assertEqual(meter.segments(16000), [(0, 104000, 16000)])

    def test_the_rate_meter_reads_sub_millisecond_blocks_with_jitter_at_the_rate_asked_for(self):
        # Built-in MacBook Pro microphone with blocksize=0 delivers 15 frames every
        # 0.9375 ms; occasional 1-3 ms scheduling delays must not be misread as 8 kHz.
        import random

        rng = random.Random(42)
        meter, now = app.RateMeter(), 100.0
        total = 0
        for index in range(10667):  # ~10 s at 16 kHz in 15-frame blocks
            due = 100.0 + (index + 1) * (15 / 16000)
            if rng.random() < 0.03:
                due += rng.uniform(0.0012, 0.003)
            else:
                due += abs(rng.gauss(0, 0.00005))
            if 4.0 <= (index + 1) * (15 / 16000) < 4.35:
                due = 104.35 + 1e-5 * index  # a 350 ms stall and catch-up burst
            now = max(now + 1e-6, due)
            meter.add(now, 15)
            total += 15
        self.assertEqual(meter.segments(16000), [(0, total, 16000)])

    def test_the_rate_meter_detects_switches_on_sub_millisecond_and_narrowband_streams(self):
        # Fixed 15-frame blocks switching from 16 kHz (0.9375 ms) to 48 kHz (0.3125 ms)
        meter, now = app.RateMeter(), 100.0
        for _ in range(2133):
            now += 15 / 16000
            meter.add(now, 15)
        switch = meter.frames
        for _ in range(6400):
            now += 15 / 48000
            meter.add(now, 15)
        runs = meter.segments(16000)
        self.assertEqual([rate for *_x, rate in runs], [16000, 48000], runs)
        self.assertLessEqual(abs(runs[0][1] - switch), 480, runs)

        # A genuine 8 kHz narrowband stream (e.g. Bluetooth HFP) is still detected
        narrow = self._meter((2, 16000), (1.0, 0), (2, 8000))
        self.assertEqual(narrow.segments(16000), [(0, 32000, 16000), (32000, 48000, 8000)])

    def test_the_rate_meter_places_a_switch_from_large_blocks_to_sub_millisecond_ones(self):
        # A Bluetooth headset at 16 kHz in 64 ms blocks, then (no pause) the built-in
        # microphone at 48 kHz in 0.9375 ms blocks: the small blocks soon outnumber the
        # large ones, which must still not read as stall waits (#314). Both orders.
        def blocks(meter, now, seconds, rate, block_s):
            frames = round(rate * block_s)
            for _ in range(round(seconds / block_s)):
                now += block_s
                meter.add(now, frames)
            return now

        for first, second in (((20, 16000, 0.064), (2, 48000, 45 / 48000)),
                              ((2, 48000, 45 / 48000), (20, 16000, 0.064))):
            with self.subTest(first=first):
                meter = app.RateMeter()
                now = blocks(meter, 100.0, *first)
                switch = meter.frames
                blocks(meter, now, *second)
                runs = meter.segments(16000)
                self.assertEqual([rate for *_x, rate in runs], [first[1], second[1]], runs)
                self.assertEqual((runs[0][0], runs[-1][1]), (0, meter.frames))
                self.assertLessEqual(abs(runs[0][1] - switch), round(first[1] * 0.13), runs)

    def test_the_rate_meter_handles_micro_bursts_and_degenerate_inputs(self):
        # Hardware delivering 3 rapid callbacks per 3 ms cycle at 16 kHz and 48 kHz
        for rate in (16000, 48000):
            meter, now = app.RateMeter(), 100.0
            per = rate * 3 // 1000 // 3
            for _ in range(1000):
                for dt in (0.0029, 0.00005, 0.00005):
                    now += dt
                    meter.add(now, per)
            with self.subTest(rate=rate):
                self.assertEqual(meter.segments(16000), [(0, meter.frames, rate)])

        # Frequent 100 ms stalls (every 200 ms) must not create a low-rate bias
        stalled, now = app.RateMeter(), 100.0
        for index in range(600):  # 6 s at 16 kHz in 10 ms blocks
            due = 100.0 + 0.01 * (index + 1)
            cycle = (index * 0.01) % 0.25
            if 0.15 <= cycle < 0.25:
                due = 100.0 + ((index * 0.01) // 0.25 + 1) * 0.25 + 1e-5 * index
            now = max(now + 1e-6, due)
            stalled.add(now, 160)
        self.assertEqual(stalled.segments(16000), [(0, 600 * 160, 16000)])

        # Empty, prefilled-only, single-block, frozen-clock, and zero-frame meters
        self.assertEqual(app.RateMeter().segments(16000), [])
        self.assertEqual(app.RateMeter(prefilled=500).segments(16000), [(0, 500, 16000)])
        one = app.RateMeter()
        one.add(100.0, 160)
        self.assertEqual(one.segments(16000), [(0, 160, 16000)])
        frozen = app.RateMeter()
        for _ in range(50):
            frozen.add(100.0, 160)
        self.assertEqual(frozen.segments(16000), [(0, 8000, 16000)])
        zeros = app.RateMeter()
        for index in range(50):
            zeros.add(100.0 + 0.01 * index, 0)
        self.assertEqual(zeros.segments(16000), [])

    @staticmethod
    def _speak(voice, clock, seconds: float, rate: int, level: float = 0.25) -> np.ndarray:
        """Deliver `seconds` of audio to the callback in 10 ms blocks of the wall clock,
        `rate` samples to each second, while v2t opened the stream at 16 kHz; the
        blocks delivered, joined."""
        samples = round(rate * 0.01)
        blocks = []
        for _ in range(round(seconds / 0.01)):
            clock.return_value += 0.01
            block = np.full((samples, 1), level, dtype=np.float32)
            blocks.append(block)
            voice.audio_callback(block, samples, None, None)
        return np.concatenate(blocks)

    @staticmethod
    def _whole_file_stt():
        stt = types.SimpleNamespace(sample_rate=16000, streaming=False)
        stt.decode = mock.Mock(side_effect=lambda audio: f"heard {len(audio)}")
        return stt

    def _held_dictation(self, voice, *stretches):
        """Hold the hotkey for (seconds, rate) stretches of audio (rate 0: a gap), release,
        and transcribe it whole-file; the audio the model got and the history row."""
        clock = app.time.perf_counter  # the _tapper's
        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        for seconds, rate in stretches:
            if rate:
                self._speak(voice, clock, seconds, rate)
            else:
                clock.return_value += seconds
        voice.on_release("HOTKEY")
        voice.stt = self._whole_file_stt()
        with mock.patch.object(voice, "paste_to_cursor"):
            voice.process_next(timeout=0)
        return voice.stt.decode.call_args[0][0], config.read_history()[-1]

    def test_a_stream_delivering_three_times_the_frames_is_resampled_before_decoding(self):
        voice, _tap = self._tapper()

        audio, record = self._held_dictation(voice, (3, 48000))

        self.assertEqual(len(audio), 48000, "3 s at 16 kHz, not 9 s")
        self.assertEqual(record["raw"], "heard 48000")
        self.assertEqual((record["measured_rate"], record["rate_mismatch"]), (48000, True))
        self.assertEqual(record["sample_rate"], 16000)
        self.assertNotIn("rate_segments", record, "one rate throughout")
        self.assertEqual(wavfile.read(config.last_audio_path())[1].shape, (48000,))
        self.assertTrue(voice.rate_mismatch_seen)

    def test_a_normal_recording_is_decoded_untouched(self):
        voice, _tap = self._tapper()
        clock = app.time.perf_counter
        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        said = self._speak(voice, clock, 3, 16000)
        voice.on_release("HOTKEY")
        voice.stt = self._whole_file_stt()
        with mock.patch.object(voice, "paste_to_cursor"):
            voice.process_next(timeout=0)

        np.testing.assert_array_equal(voice.stt.decode.call_args[0][0], said)
        record = config.read_history()[-1]
        self.assertFalse({"measured_rate", "rate_mismatch", "rate_segments"} & record.keys())
        self.assertFalse(voice.rate_mismatch_seen)

    def test_a_device_vanishing_mid_stream_keeps_recording_on_the_new_input_resampled(self):
        voice, _tap = self._tapper()
        clock = app.time.perf_counter
        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        self._speak(voice, clock, 2, 16000)  # the Bluetooth microphone, at 16 kHz
        # Bluetooth off: macOS moves to the built-in microphone, which the open stream
        # follows at its own 48 kHz after a second of nothing
        voice._set_state("recording", partial="so far")  # the live transcript's words
        app._default_input_id.return_value = 90
        names = {90: "MacBook Pro Microphone"}  # the Bluetooth one (89) is gone
        with (mock.patch.object(app, "_device_name", side_effect=names.get),
              mock.patch.object(app, "_device_ids", side_effect=lambda: list(names))):
            clock.return_value += 1.0
            voice._check_input()
            self.assertNotIn("notice", config.read_status(), "not before it is heard")
            self._speak(voice, clock, 3, 48000)
            voice._check_input()
            shown = config.read_status()
            clock.return_value += app.NOTICE_S
            voice._check_input()
            cleared = config.read_status()
        notice = shown.get("notice")
        self.assertEqual((shown.get("partial"), cleared.get("partial")), ("so far", "so far"))
        self.assertNotIn("notice", cleared)
        voice.on_release("HOTKEY")
        voice.stt = self._whole_file_stt()
        with mock.patch.object(voice, "paste_to_cursor"):
            voice.process_next(timeout=0)

        self.assertEqual(notice, "Switched to MacBook Pro Microphone")
        self.assertEqual(len(voice.stt.decode.call_args[0][0]), 32000 + 48000)
        record = config.read_history()[-1]
        self.assertEqual(record["input_switched_to"], "MacBook Pro Microphone")
        self.assertEqual(record["rate_segments"], [[0.0, 16000], [2.0, 48000]])
        self.assertEqual((record["measured_rate"], record["rate_mismatch"]), (48000, True))

    def test_a_microphone_that_gives_nothing_is_told_while_it_records(self):
        voice, _tap = self._tapper()
        clock, notices = app.time.perf_counter, []
        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        voice.input_device = "AirPods"
        silence = np.zeros((160, 1), dtype=np.float32)
        room = np.full((160, 1), 0.0003, dtype=np.float32)

        for block in (silence, silence, silence, silence, room, silence):  # 2 s, 4 s, ...
            clock.return_value += 2.0
            voice._take_block(block)
            voice._check_input()
            notices.append(config.read_status().get("notice"))

        told = "No sound from AirPods"
        self.assertEqual(notices, [None, told, told, told, None, None])
        self.assertEqual(config.read_status()["state"], "recording")

    def test_undo_remembers_whether_the_microphone_gave_sound(self):
        for level, sound in ((0.0, False), (0.0003, True)):
            blocks = [np.full((160, 1), level, dtype=np.float32)]
            self.assertEqual(app.Capture(blocks).has_sound, sound, "audio from elsewhere is looked at")
            self.assertEqual(app.Capture(app.Capture(blocks)).has_sound, sound)
        capture = app.Capture()
        capture.append(blocks[0])
        capture.has_sound = True
        self.assertTrue(app.Capture(capture).has_sound)

    def test_a_new_default_input_beside_the_one_recording_claims_no_switch(self):
        voice, _tap = self._tapper()
        clock = app.time.perf_counter
        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        self._speak(voice, clock, 1, 16000)
        # AirPods connect mid-dictation; the microphone recording (89) is still there,
        # so the open stream stays on it
        app._default_input_id.return_value = 91
        names = {89: "MacBook Pro Microphone", 91: "AirPods"}
        with (mock.patch.object(app, "_device_name", side_effect=names.get),
              mock.patch.object(app, "_device_ids", side_effect=lambda: list(names))):
            clock.return_value += 1.0
            voice._check_input()
            status = config.read_status()
            # the AirPods go again: the default is back on 89, which the stream never left
            app._default_input_id.return_value = 89
            del names[91]
            clock.return_value += 1.0
            voice._check_input()
            back = config.read_status()
        self._speak(voice, clock, 1, 16000)
        voice.on_release("HOTKEY")
        voice.stt = self._whole_file_stt()
        with mock.patch.object(voice, "paste_to_cursor"):
            voice.process_next(timeout=0)

        self.assertNotIn("notice", status)
        self.assertNotIn("notice", back)
        self.assertNotIn("input_switched_to", config.read_history()[-1])

    def test_the_recording_microphone_going_while_another_is_default_is_a_switch(self):
        voice, _tap = self._tapper()
        clock = app.time.perf_counter
        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        app._default_input_id.return_value = 91  # AirPods connect: the stream stays on 89
        names = {89: "MacBook Pro Microphone", 91: "AirPods"}
        with (mock.patch.object(app, "_device_name", side_effect=names.get),
              mock.patch.object(app, "_device_ids", side_effect=lambda: list(names))):
            clock.return_value += 1.0
            voice._check_input()
            del names[89]  # then the microphone recording goes away
            clock.return_value += 1.0
            voice._check_input()
            self._speak(voice, clock, 1, 48000)  # and the stream follows
            voice._check_input()

        self.assertEqual(config.read_status().get("notice"), "Switched to AirPods")
        self.assertEqual(voice.frames.switched_to, "AirPods")

    def test_a_streamed_recording_at_three_times_the_frames_is_decoded_resampled(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)
        voice.stt = self._held_stt()
        clock = mock.patch.object(app.time, "perf_counter", return_value=100.0)
        now = clock.start()
        self.addCleanup(clock.stop)
        with mock.patch.object(app.sd, "InputStream"):
            voice.start_recording()
        self.assertIsNotNone(voice.live)
        self._speak(voice, now, 3, 48000)
        voice.stop_recording()
        with mock.patch.object(voice, "paste_to_cursor") as paste:
            voice.process_next(timeout=0)

        paste.assert_called_once_with("heard 48000")
        record = config.read_history()[-1]
        self.assertEqual((record["raw"], record["streamed"]), ("heard 48000", False))
        self.assertEqual(record["measured_rate"], 48000)

    def test_the_next_tap_reopens_a_kept_stream_after_a_rate_mismatch(self):
        voice, _tap = self._tapper()
        first, second = mock.Mock(), mock.Mock()
        app.sd.InputStream.side_effect = [first, second]
        clock = app.time.perf_counter
        clock.return_value = 100.0
        voice.on_press("HOTKEY")
        clock.return_value = 100.1
        voice.on_release("HOTKEY")
        voice.rate_mismatch_seen = True  # the dictation before came at the wrong rate
        clock.return_value = 100.3
        voice.on_press("HOTKEY")
        clock.return_value = 100.4
        voice.on_release("HOTKEY")

        self.assertTrue(voice.latched)
        self.assertIs(voice.stream.stream, second)
        self.assertTrue(voice._await_mic_closed(5))
        first.close.assert_called_once()
        self.assertFalse(voice.rate_mismatch_seen, "the fresh stream starts clean")

    def test_the_next_tap_reopens_a_kept_stream_after_the_inputs_nominal_rate_changed(self):
        voice, _tap = self._tapper()
        first, second = mock.Mock(), mock.Mock()
        app.sd.InputStream.side_effect = [first, second]
        nominal = [16000.0]
        rate = mock.patch.object(app, "_input_nominal_rate", side_effect=lambda _device: nominal[0])
        rate.start()
        self.addCleanup(rate.stop)
        clock = app.time.perf_counter
        clock.return_value = 100.0
        voice.on_press("HOTKEY")
        clock.return_value = 100.1
        voice.on_release("HOTKEY")
        nominal[0] = 48000.0  # a call app set the microphone to 48 kHz between the taps
        clock.return_value = 100.3
        with mock.patch.object(voice, "_refresh_audio_devices", wraps=voice._refresh_audio_devices) as refresh:
            voice.on_press("HOTKEY")
        clock.return_value = 100.4
        voice.on_release("HOTKEY")

        self.assertIs(voice.stream.stream, second)
        self.assertTrue(voice._await_mic_closed(5))
        first.close.assert_called_once()
        # PortAudio's device list predates the new rate: re-read it before opening (#313)
        refresh.assert_called_once()
        self.assertEqual(voice.input_rate, 48000.0)

    def test_history_command_flags_a_dictation_resampled_from_another_rate(self):
        config.append_history(
            {"audio_s": 127.9, "clean": "Fine.", "measured_rate": 48000, "rate_mismatch": True,
             "input_switched_to": "MacBook Pro Microphone"}
        )
        config.append_history({"audio_s": 3.0, "clean": "Normal."})

        code, out, _err = self._history_output([])

        self.assertEqual(code, 0)
        first, second = out.split("\n\n")
        self.assertIn("mic sent 48 kHz, resampled", first)
        self.assertIn("switched to MacBook Pro Microphone", first)
        self.assertNotIn("resampled", second)

    def test_pinned_files_locks_within_limit_dedupes_and_handles_refusal(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            small = root / "decoder.bnnsir"
            small.write_bytes(b"a" * 32768)
            other = root / "joint.bnnsir"
            other.write_bytes(b"b" * 16384)
            too_big = root / "huge.bnnsir"
            too_big.write_bytes(b"c" * 65536)
            empty = root / "empty.bnnsir"
            empty.write_bytes(b"")

            ok_lib = mock.Mock(mlock=mock.Mock(return_value=0), munlock=mock.Mock(return_value=0))
            with mock.patch.object(priority, "_libc", return_value=ok_lib):
                pinned = priority.PinnedFiles.pin(
                    [small, small, empty, other, too_big], max_bytes=60000
                )
                try:
                    self.assertEqual(pinned.paths, [small, other])
                    self.assertEqual(pinned.bytes, 32768 + 16384)
                    self.assertEqual(ok_lib.mlock.call_count, 2)
                finally:
                    pinned.close()
                self.assertEqual(ok_lib.munlock.call_count, 2)
            self.assertEqual(pinned.bytes, 0)
            self.assertEqual(pinned.paths, [])

            refused_lib = mock.Mock(
                mlock=mock.Mock(return_value=-1), munlock=mock.Mock(return_value=0)
            )
            with mock.patch.object(priority, "_libc", return_value=refused_lib):
                refused = priority.PinnedFiles.pin([small], max_bytes=60000)
            self.assertEqual(refused.bytes, 0)
            self.assertEqual(refused.paths, [])
            refused_lib.mlock.assert_called_once()
            refused_lib.munlock.assert_not_called()

    def test_coreml_pins_newly_mapped_bnns_files_and_warms_only_after_idle(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in coreml.FILES[:4]:
                (folder / name).mkdir()
            (folder / coreml.FILES[4]).write_text("{}")
            existing = folder / "existing.bnnsir"
            existing.write_bytes(b"x" * 16384)
            decoder_bnns = folder / "decoder.bnnsir"
            decoder_bnns.write_bytes(b"y" * 32768)

            ok_lib = mock.Mock(mlock=mock.Mock(return_value=0), munlock=mock.Mock(return_value=0))
            with (
                mock.patch.object(priority, "_libc", return_value=ok_lib),
                mock.patch.object(
                    coreml, "_import_coreml_runtime", return_value=(mock.Mock(), "libcoremlpython")
                ),
                mock.patch.object(
                    priority,
                    "mapped_coreml_files",
                    side_effect=[[existing], [existing, decoder_bnns]],
                ),
                mock.patch.object(priority.PinnedFiles, "pin", wraps=priority.PinnedFiles.pin) as pin,
            ):
                model = coreml.CoreMLParakeet(folder)
                pin.assert_called_once_with([decoder_bnns])
                self.assertEqual([pinned.paths for pinned in model._pinned], [[decoder_bnns]])
                model.close()
            ok_lib.munlock.assert_called_once()
            self.assertEqual(model._pinned, ())

            calls = []
            model.window = lambda pcm: calls.append(len(pcm)) or ""
            with mock.patch.object(coreml.time, "perf_counter", side_effect=[100.0, 130.0, 200.0, 200.0, 200.05]):
                model._last_used = coreml.time.perf_counter()
                self.assertIsNone(model.warm_if_idle(idle_s=60.0))
                self.assertEqual(calls, [])
                elapsed = model.warm_if_idle(idle_s=60.0)
            self.assertAlmostEqual(elapsed, 0.05, places=2)
            self.assertEqual(calls, [coreml.SAMPLE_RATE])

    def test_live_dictation_prefetches_stt_warms_while_recording_and_ends_activity(self):
        voice, _tap = self._tapper()
        voice.stt = mock.Mock(streaming=True, sample_rate=16000)
        voice.cleaner = mock.Mock()

        voice.on_press("HOTKEY")
        voice.hold_timer.fire()

        voice.stt.prefetch.assert_called_once_with()
        voice.cleaner.prefetch.assert_called_once_with()

        live = app.LiveTranscription([np.full((1600, 1), 0.1, dtype=np.float32)])
        warmed = []

        def warm():
            warmed.append(not live.done.is_set())
            live.finish(0.1)

        voice.stt.warm_if_idle.side_effect = warm
        voice.stt.pieces.return_value = backends.PieceDecoder(lambda _a: "hello", 16000)
        voice.cleaner = None
        voice.paste_to_cursor = mock.Mock()
        token = object()
        with (
            mock.patch.object(priority, "set_thread_qos") as set_qos,
            mock.patch.object(priority, "begin_activity", return_value=token) as begin,
            mock.patch.object(priority, "end_activity") as end,
        ):
            voice.process_live(live)

        self.assertEqual(warmed, [True])
        set_qos.assert_called_with(priority.QOS_USER_INTERACTIVE)
        begin.assert_called_once_with("Voice2Text active dictation", latency_critical=True)
        end.assert_called_once_with(token)

    def test_non_streaming_recording_warms_stt_while_recording_on_model_thread(self):
        voice, _tap = self._tapper()
        voice.cfg = config.Config(sample_rate=48000, cleanup_enabled=False)
        voice.stt = mock.Mock(streaming=True, sample_rate=16000)
        voice.cleaner = None
        self.assertFalse(voice.can_stream())

        voice.on_press("HOTKEY")
        voice.hold_timer.fire()
        self.assertTrue(voice.recording)
        self.assertTrue(voice.jobs.empty())
        voice.stt.warm_if_idle.assert_not_called()

        warmed_while_recording = []
        voice.stt.warm_if_idle.side_effect = lambda: warmed_while_recording.append(voice.recording)
        self.assertTrue(voice.process_next(timeout=0))
        self.assertEqual(warmed_while_recording, [True])
        voice.stt.warm_if_idle.assert_called_once_with()

        voice.audio_callback(np.ones((8, 1), dtype=np.float32), 8, None, None)
        voice.stop_recording()
        frames, _duration = voice.jobs.get_nowait()
        self.assertEqual(len(frames), 1)

    def test_priority_helpers_are_safe_noops_off_darwin(self):
        priority.end_activity(None)
        priority.end_activity(object())
        if sys.platform == "darwin":
            token = priority.begin_activity("smoke test", latency_critical=True)
            self.assertIsNotNone(token)
            priority.end_activity(token)
            priority.end_activity(token)
        with mock.patch.object(priority.sys, "platform", "linux"):
            self.assertFalse(priority.set_thread_qos())
            self.assertFalse(priority.set_important_io())
            self.assertIsNone(priority.begin_activity("test"))
            priority.end_activity(object())
            self.assertEqual(priority.mapped_coreml_files(), [])
            pinned = priority.PinnedFiles.pin([Path("/nonexistent")])
            self.assertEqual(pinned.bytes, 0)

    def test_coreml_short_windows_selects_smallest_window_and_slices_mel(self):
        model = self._bare_coreml()
        model.vocab = {0: "\u2581ok"}
        mel_full = np.arange(1 * 128 * 1501, dtype=np.float32).reshape(1, 128, 1501)
        mel_len_box = [301]
        seen: list[tuple[str, tuple[int, ...], bool, int]] = []

        def make_enc(tag: str):
            def predict(inputs):
                arr = inputs["mel"]
                seen.append((tag, tuple(arr.shape), bool(arr.flags.c_contiguous), int(inputs["mel_length"].item())))
                return {
                    "encoder": np.zeros((1, 4, 1), np.float32),
                    "encoder_length": np.array([1], np.int32),
                }

            return types.SimpleNamespace(predict=predict)

        model.pre = types.SimpleNamespace(
            predict=lambda _in: {"mel": mel_full, "mel_length": np.array([mel_len_box[0]], np.int32)}
        )
        model.enc = make_enc("w15")
        model._short_encs = (
            coreml._ShortEncoder(501, make_enc("w5"), 501),
            coreml._ShortEncoder(801, make_enc("w8"), 801),
        )
        model.dec = types.SimpleNamespace(
            predict=lambda _in: {
                "decoder": np.zeros((1, 1, 1), np.float32),
                "h_out": np.zeros(coreml.DECODER_STATE, np.float32),
                "c_out": np.zeros(coreml.DECODER_STATE, np.float32),
            }
        )
        model.joint = types.SimpleNamespace(
            predict=lambda _in: {
                "token_id": np.array([0], np.int32),
                "duration": np.array([1], np.int32),
            }
        )

        for mlen, expected_tag, expected_frames in (
            (301, "w5", 501),
            (501, "w5", 501),
            (502, "w8", 801),
            (801, "w8", 801),
            (802, "w15", 1501),
            (1501, "w15", 1501),
        ):
            mel_len_box[0] = mlen
            self.assertEqual(model.window(np.zeros(1600, np.float32)), "ok")
            self.assertEqual(seen[-1], (expected_tag, (1, 128, expected_frames), True, mlen))

        # After close(), short encoders are cleared and window() falls back to 15 s.
        model.close()
        mel_len_box[0] = 301
        self.assertEqual(model.window(np.zeros(1600, np.float32)), "ok")
        self.assertEqual(seen[-1], ("w15", (1, 128, 1501), True, 301))

    def test_coreml_short_windows_mil_builder_resizes_shapes_and_center_slices_rel_pos(self):
        from coremltools.proto import Model_pb2
        from v2t import coreml_windows

        def make_valid_mil(const_7_val: str = "true") -> str:
            idx_vals = ", ".join(str(i) for i in range(188))
            mask_vals = ", ".join([const_7_val] * (188 * 188))
            return "\n".join(
                [
                    "program(1.0)",
                    "{",
                    "    func main<ios17>(tensor<fp32, [1, 128, 1501]> mel, tensor<int32, [1]> mel_length) {",
                    '            tensor<string, []> dt_fp16 = const()[name = tensor<string, []>("dt_fp16"), val = tensor<string, []>("fp16")];',
                    '            tensor<string, []> dt_fp32 = const()[name = tensor<string, []>("dt_fp32"), val = tensor<string, []>("fp32")];',
                    '            tensor<fp16, [1, 128, 1501]> mel16 = cast(dtype = dt_fp16, x = mel)[name = tensor<string, []>("mel16")];',
                    '            tensor<int32, [3]> p021 = const()[name = tensor<string, []>("p021"), val = tensor<int32, [3]>([0, 2, 1])];',
                    '            tensor<fp16, [1, 1501, 128]> mel_t = transpose(perm = p021, x = mel16)[name = tensor<string, []>("mel_t")];',
                    '            tensor<int32, [1]> ax1 = const()[name = tensor<string, []>("ax1"), val = tensor<int32, [1]>([1])];',
                    '            tensor<fp16, [1, 1, 1501, 128]> mel_4d = expand_dims(axes = ax1, x = mel_t)[name = tensor<string, []>("mel_4d")];',
                    '            tensor<fp16, [256, 1, 3, 3]> conv_w = const()[name = tensor<string, []>("conv_w"), val = tensor<fp16, [256, 1, 3, 3]>(BLOBFILE(path = tensor<string, []>("@model_path/weights/weight.bin"), offset = tensor<uint64, []>(64)))];',
                    '            tensor<fp16, [1, 256, 751, 64]> s1 = conv(weight = conv_w, x = mel_4d)[name = tensor<string, []>("s1")];',
                    '            tensor<fp16, [1, 256, 376, 32]> s2 = avg_pool(x = s1)[name = tensor<string, []>("s2")];',
                    '            tensor<fp16, [1, 256, 188, 16]> s3 = avg_pool(x = s2)[name = tensor<string, []>("s3")];',
                    '            tensor<int32, [3]> var_158 = const()[name = tensor<string, []>("op_158"), val = tensor<int32, [3]>([1, 188, -1])];',
                    '            tensor<fp16, [1, 188, 4096]> flat = reshape(shape = var_158, x = s3)[name = tensor<string, []>("flat")];',
                    '            tensor<int32, [4]> q_shape = const()[name = tensor<string, []>("q_shape"), val = tensor<int32, [4]>([1, 8, 188, 128])];',
                    '            tensor<fp16, [1, 8, 188, 128]> q = reshape(shape = q_shape, x = flat)[name = tensor<string, []>("q")];',
                    f'            tensor<int32, [1, 188]> expand_dims_0 = const()[name = tensor<string, []>("expand_dims_0"), val = tensor<int32, [1, 188]>([[{idx_vals}]])];',
                    '            tensor<int32, [3]> var_199 = const()[name = tensor<string, []>("op_199"), val = tensor<int32, [3]>([1, 188, 1])];',
                    f'            tensor<bool, [1, 188, 188]> const_7 = const()[name = tensor<string, []>("const_7"), val = tensor<bool, [1, 188, 188]>([[[{mask_vals}]]])];',
                    '            tensor<fp16, [1, 8, 128, 375]> op_273_to_fp16_quantized = constexpr_affine_dequantize()[axis = tensor<int32, []>(3), name = tensor<string, []>("op_273_to_fp16_quantized"), quantized_data = tensor<int8, [1, 8, 128, 375]>(BLOBFILE(path = tensor<string, []>("@model_path/weights/weight.bin"), offset = tensor<uint64, []>(128))), scale = tensor<fp16, [375]>(BLOBFILE(path = tensor<string, []>("@model_path/weights/weight.bin"), offset = tensor<uint64, []>(192))), zero_point = tensor<int8, [375]>(BLOBFILE(path = tensor<string, []>("@model_path/weights/weight.bin"), offset = tensor<uint64, []>(256)))];',
                    '            tensor<fp16, [1, 8, 188, 375]> x_7 = matmul(x = q, y = op_273_to_fp16_quantized)[name = tensor<string, []>("x_7")];',
                    '            tensor<int32, [4]> var_281 = const()[name = tensor<string, []>("op_281"), val = tensor<int32, [4]>([1, 8, -1, 188])];',
                    '            tensor<int32, [4]> var_285_end_0 = const()[name = tensor<string, []>("op_285_end_0"), val = tensor<int32, [4]>([1, 8, 376, 188])];',
                    '            tensor<int32, [4]> var_286 = const()[name = tensor<string, []>("op_286"), val = tensor<int32, [4]>([1, 8, 188, 375])];',
                    '            tensor<int32, [4]> matrix_bd_3_end_0 = const()[name = tensor<string, []>("matrix_bd_3_end_0"), val = tensor<int32, [4]>([1, 8, 188, 188])];',
                    '            tensor<int32, [3]> h_shape = const()[name = tensor<string, []>("h_shape"), val = tensor<int32, [3]>([1, 1024, 188])];',
                    '            tensor<fp16, [1, 1024, 188]> h = reshape(shape = h_shape, x = q)[name = tensor<string, []>("h")];',
                    '            tensor<fp16, [1, 1024, 196]> pad_conv = pad(x = h)[name = tensor<string, []>("pad_conv")];',
                    '            tensor<fp16, [1, 1024, 188]> h_out = avg_pool(x = pad_conv)[name = tensor<string, []>("h_out")];',
                    '            tensor<fp32, [1, 1024, 188]> encoder = cast(dtype = dt_fp32, x = h_out)[name = tensor<string, []>("cast_0")];',
                    '            tensor<int32, [1]> encoder_length = identity(x = mel_length)[name = tensor<string, []>("encoder_length")];',
                    "        } -> (encoder, encoder_length);",
                    "}",
                ]
            )

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            src_enc = root / "Encoder_v2.mlmodelc"
            (src_enc / "weights").mkdir(parents=True)
            (src_enc / "model.mil").write_text(make_valid_mil("true"), encoding="utf-8")
            (src_enc / "weights" / "weight.bin").write_bytes(b"\x01" * 256)

            pkg = root / "out.mlpackage"
            coreml_windows.build_short_package(src_enc, pkg)
            self.assertTrue(
                os.path.samefile(
                    src_enc / "weights" / "weight.bin",
                    pkg / "Data" / "com.apple.CoreML" / "weights" / "weight.bin",
                )
            )
            spec = Model_pb2.Model()
            spec.ParseFromString((pkg / "Data" / "com.apple.CoreML" / "model.mlmodel").read_bytes())
            self.assertEqual(spec.specificationVersion, 9)
            self.assertEqual([f.name for f in spec.description.functions], ["w5", "w8"])

            for fname, mframes, exp_t, exp_start, exp_end in (
                ("w5", 501, 63, 125, 250),
                ("w8", 801, 101, 87, 288),
            ):
                fn = spec.mlProgram.functions[fname]
                ops = {op.outputs[0].name: op for op in fn.block_specializations["CoreML8"].operations}
                self.assertEqual(
                    [d.constant.size for d in fn.inputs[0].type.tensorType.dimensions],
                    [1, 128, mframes],
                )
                self.assertEqual(
                    [d.constant.size for d in ops["encoder"].outputs[0].type.tensorType.dimensions],
                    [1, 1024, exp_t],
                )
                self.assertEqual(
                    list(ops["expand_dims_0"].attributes["val"].immediateValue.tensor.ints.values),
                    list(range(exp_t)),
                )
                c7 = list(ops["const_7"].attributes["val"].immediateValue.tensor.bools.values)
                self.assertEqual(len(c7), exp_t * exp_t)
                self.assertTrue(all(c7))
                # Relative-pos table is center-sliced to [1, 8, 128, 2*t - 1]
                self.assertEqual(
                    list(ops["op_273_to_fp16_quantized_cslice_begin"].attributes["val"].immediateValue.tensor.ints.values),
                    [0, 0, 0, exp_start],
                )
                self.assertEqual(
                    list(ops["op_273_to_fp16_quantized_cslice_end"].attributes["val"].immediateValue.tensor.ints.values),
                    [1, 8, 128, exp_end],
                )
                self.assertEqual(
                    ops["x_7"].inputs["y"].arguments[0].name,
                    "op_273_to_fp16_quantized_cslice",
                )
                self.assertEqual(
                    [d.constant.size for d in ops["pad_conv"].outputs[0].type.tensorType.dimensions],
                    [1, 1024, exp_t + 8],
                )

            # Causal/non-all-true const_7 must be refused rather than silently mis-resized.
            (src_enc / "model.mil").write_text(make_valid_mil("false"), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "all-true"):
                coreml_windows.build_short_package(src_enc, root / "bad.mlpackage")

    def test_coreml_short_windows_compiled_numerical_parity(self):
        from v2t import coreml_windows

        if coreml_windows._macos_major() < 15:
            self.skipTest("multifunction Core ML compilation and execution require macOS 15+")

        import coremltools as ct
        from coremltools.converters.mil import Builder as mb
        from coremltools.converters.mil.mil import types

        rng = np.random.default_rng(7)
        conv_w = (rng.standard_normal((256, 1, 3, 3)) * 0.05).astype(np.float16)
        rel_q = rng.integers(-60, 60, size=(1, 8, 128, 375), dtype=np.int8)
        rel_s = np.full((375,), 0.02, dtype=np.float16)
        rel_zp = np.zeros((375,), dtype=np.int8)

        @mb.program(
            input_specs=[
                mb.TensorSpec(shape=(1, 128, 1501), dtype=types.fp32),
                mb.TensorSpec(shape=(1,), dtype=types.int32),
            ],
            opset_version=ct.target.iOS17,
        )
        def prog(mel, mel_length):
            x = mb.cast(x=mel, dtype="fp16")
            x = mb.transpose(x=x, perm=[0, 2, 1])
            x = mb.expand_dims(x=x, axes=[1], name="mel_4d")
            x = mb.conv(x=x, weight=conv_w, strides=[2, 2], pad_type="custom", pad=[1, 1, 1, 1])
            x = mb.avg_pool(x=x, kernel_sizes=[3, 3], strides=[2, 2], pad_type="custom", pad=[1, 1, 1, 1])
            x = mb.avg_pool(x=x, kernel_sizes=[3, 3], strides=[2, 2], pad_type="custom", pad=[1, 1, 1, 1])
            x = mb.transpose(x=x, perm=[0, 2, 1, 3])
            x = mb.reshape(x=x, shape=np.array([1, 188, -1], dtype=np.int32))
            x = mb.slice_by_index(x=x, begin=[0, 0, 0], end=[1, 0, 1024], end_mask=[False, True, False])
            x = mb.reshape(x=x, shape=np.array([1, -1, 8, 128], dtype=np.int32))
            q = mb.transpose(x=x, perm=[0, 2, 1, 3])
            el = mel_length
            for _ in range(3):
                el = mb.add(x=mb.floor_div(x=mb.sub(x=el, y=np.int32(1)), y=np.int32(2)), y=np.int32(1))
            idx = mb.const(val=np.arange(188, dtype=np.int32).reshape(1, 188), name="expand_dims_0")
            valid = mb.less(x=idx, y=el)
            valid_q = mb.cast(x=mb.expand_dims(x=valid, axes=[1, 3], name="vq"), dtype="fp16")
            q = mb.mul(x=q, y=valid_q)
            rel = mb.constexpr_affine_dequantize(
                quantized_data=rel_q, zero_point=rel_zp, scale=rel_s, axis=3, name="rel_pos_quantized"
            )
            bd = mb.matmul(x=q, y=rel)
            bd_pad = mb.pad(x=bd, pad=np.array([0, 0, 0, 0, 0, 0, 1, 0], dtype=np.int32))
            bd_r1 = mb.reshape(x=bd_pad, shape=np.array([1, 8, -1, 188], dtype=np.int32))
            bd_s1 = mb.slice_by_index(
                x=bd_r1,
                begin=np.array([0, 0, 1, 0], dtype=np.int32),
                end=np.array([1, 8, 376, 188], dtype=np.int32),
                end_mask=[True, True, True, True],
            )
            bd_r2 = mb.reshape(x=bd_s1, shape=np.array([1, 8, 188, 375], dtype=np.int32))
            bd_s2 = mb.slice_by_index(
                x=bd_r2,
                begin=np.array([0, 0, 0, 0], dtype=np.int32),
                end=np.array([1, 8, 188, 188], dtype=np.int32),
                end_mask=[True, True, True, False],
            )
            c7 = mb.const(val=np.ones((1, 188, 188), dtype=bool), name="const_7")
            valid_k = mb.expand_dims(x=valid, axes=[1], name="vk")
            attn_mask = mb.logical_and(x=c7, y=valid_k)
            attn_mask_f = mb.cast(x=mb.expand_dims(x=attn_mask, axes=[1], name="am"), dtype="fp16")
            bd_masked = mb.mul(x=bd_s2, y=attn_mask_f)
            h = mb.reduce_sum(x=bd_masked, axes=[3], keep_dims=False)
            h = mb.tile(x=h, reps=[1, 128, 1])
            valid_h = mb.cast(x=mb.expand_dims(x=valid, axes=[1], name="vh"), dtype="fp16")
            h = mb.mul(x=h, y=valid_h)
            h_pad = mb.pad(x=h, pad=np.array([0, 0, 0, 0, 4, 4], dtype=np.int32))
            h_conv = mb.avg_pool(x=h_pad, kernel_sizes=[9], strides=[1], pad_type="valid")
            h_conv = mb.mul(x=h_conv, y=valid_h)
            encoder = mb.cast(x=h_conv, dtype="fp32", name="encoder")
            encoder_length = mb.identity(x=el, name="encoder_length")
            return encoder, encoder_length

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            mlmodel = ct.convert(
                prog,
                convert_to="mlprogram",
                minimum_deployment_target=ct.target.iOS17,
                skip_model_load=True,
            )
            src_pkg = root / "src.mlpackage"
            mlmodel.save(str(src_pkg))
            src_enc = root / "Encoder_v2.mlmodelc"
            ct.utils.compile_model(str(src_pkg), str(src_enc))

            target = root / "cache" / "Encoder_v2_short.mlmodelc"
            short_enc = coreml_windows.ensure_short_encoder(root, target=target)
            self.assertEqual(short_enc, target)
            self.assertTrue(
                os.path.samefile(src_enc / "weights" / "weight.bin", target / "weights" / "weight.bin")
            )

            m15 = ct.models.CompiledMLModel(str(src_enc), compute_units=ct.ComputeUnit.CPU_ONLY)
            m5 = ct.models.CompiledMLModel(str(target), compute_units=ct.ComputeUnit.CPU_ONLY, function_name="w5")
            m8 = ct.models.CompiledMLModel(str(target), compute_units=ct.ComputeUnit.CPU_ONLY, function_name="w8")
            owner = self._bare_coreml()
            self.addCleanup(owner._release_held)

            for mlen, fn, mf in (
                (160, m5, 501),
                (500, m5, 501),
                (501, m5, 501),
                (502, m8, 801),
                (800, m8, 801),
                (801, m8, 801),
            ):
                mel_full = np.zeros((1, 128, 1501), dtype=np.float32)
                mel_full[:, :, :mlen] = rng.standard_normal((1, 128, mlen)).astype(np.float32)
                ml_arr = np.array([mlen], dtype=np.int32)
                o15 = owner._predict(m15, {"mel": mel_full, "mel_length": ml_arr})
                os_ = owner._predict(fn, {"mel": mel_full[:, :, :mf], "mel_length": ml_arr})
                el15 = int(o15["encoder_length"].item())
                els = int(os_["encoder_length"].item())
                self.assertEqual(els, el15)
                valid_15 = o15["encoder"][:, :, :el15]
                valid_s = os_["encoder"][:, :, :els]
                self.assertGreater(float(np.max(np.abs(valid_15))), 0.1)
                np.testing.assert_allclose(valid_s, valid_15, atol=1e-4, rtol=0.0)

    def test_coreml_short_windows_immutable_cache_and_sync_load(self):
        from v2t import coreml_windows

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            folder = root / "model"
            for name in coreml.FILES[:4]:
                (folder / name).mkdir(parents=True)
            (folder / coreml.FILES[4]).write_text("{}")
            src_enc = folder / "Encoder_v2.mlmodelc"
            (src_enc / "weights").mkdir()
            (src_enc / "model.mil").write_text(coreml_windows._HEADER_SIG + "\n", encoding="utf-8")
            (src_enc / "weights" / "weight.bin").write_bytes(b"weights-data-123")

            with mock.patch.object(coreml_windows, "_macos_major", return_value=14):
                self.assertFalse(coreml_windows.can_build_short_windows(folder))
            with mock.patch.object(coreml_windows, "_macos_major", return_value=15):
                self.assertTrue(coreml_windows.can_build_short_windows(folder))

            # Weight deduplication hardlinks identical bytes and preserves differing bytes.
            same_copy = root / "same.bin"
            same_copy.write_bytes(b"weights-data-123")
            self.assertTrue(
                coreml_windows._deduplicate_weights(src_enc / "weights" / "weight.bin", same_copy)
            )
            self.assertTrue(os.path.samefile(src_enc / "weights" / "weight.bin", same_copy))
            diff_copy = root / "diff.bin"
            diff_copy.write_bytes(b"different-bytes!")
            self.assertFalse(
                coreml_windows._deduplicate_weights(src_enc / "weights" / "weight.bin", diff_copy)
            )
            self.assertFalse(os.path.samefile(src_enc / "weights" / "weight.bin", diff_copy))

            # Default cache paths are immutable and keyed by full content fingerprint, so two
            # concurrent model folders with identical model.mil and equal-sized different
            # weight.bin get separate directories that never overwrite each other.
            folder_b = root / "model_b"
            src_enc_b = folder_b / "Encoder_v2.mlmodelc"
            (src_enc_b / "weights").mkdir(parents=True)
            (src_enc_b / "model.mil").write_text(
                (src_enc / "model.mil").read_text(encoding="utf-8"), encoding="utf-8"
            )
            alt_weights = b"weights-data-999"
            self.assertEqual(len(alt_weights), len(b"weights-data-123"))
            (src_enc_b / "weights" / "weight.bin").write_bytes(alt_weights)
            self.assertNotEqual(
                coreml_windows.source_fingerprint(src_enc),
                coreml_windows.source_fingerprint(src_enc_b),
            )

            compile_calls: list[tuple[str, str]] = []
            active_weights = [b"weights-data-123"]

            def fake_compile(pkg_path: str, dst_path: str) -> None:
                self.assertTrue(dst_path.endswith(".mlmodelc"))
                compile_calls.append((pkg_path, dst_path))
                out = Path(dst_path)
                (out / "weights").mkdir(parents=True)
                (out / "coremldata.bin").write_bytes(b"meta")
                (out / "model.mil").write_text("compiled", encoding="utf-8")
                (out / "weights" / "weight.bin").write_bytes(active_weights[0])

            fake_ct = mock.Mock()
            fake_ct.utils.compile_model.side_effect = fake_compile
            cache_root = root / "v2t-home" / "models" / "parakeet-v3-short-windows"
            with (
                mock.patch.object(coreml_windows, "_macos_major", return_value=15),
                mock.patch.object(coreml_windows, "short_encoder_root", return_value=cache_root),
                mock.patch.object(coreml_windows, "build_short_package"),
                mock.patch.object(coreml, "_import_coremltools", return_value=fake_ct),
            ):
                path_a = coreml_windows.ensure_short_encoder(folder)
                self.assertIsNotNone(path_a)
                self.assertEqual(len(compile_calls), 1)
                # Second call for model A hits cache without recompiling or reading its weights again.
                with mock.patch.object(
                    coreml_windows, "_file_sha256", side_effect=AssertionError("read the weights")
                ):
                    self.assertEqual(coreml_windows.ensure_short_encoder(folder), path_a)
                self.assertEqual(len(compile_calls), 1)
                # A damaged record only costs a read.
                (cache_root / "source-weights.json").write_text("[]", encoding="utf-8")
                self.assertEqual(coreml_windows.ensure_short_encoder(folder), path_a)
                self.assertEqual(len(compile_calls), 1)
                # Model B builds into its own immutable directory; model A stays intact.
                active_weights[0] = alt_weights
                path_b = coreml_windows.ensure_short_encoder(folder_b)
                self.assertIsNotNone(path_b)
                self.assertNotEqual(path_a, path_b)
                self.assertEqual(len(compile_calls), 2)
                self.assertTrue(
                    os.path.samefile(src_enc / "weights" / "weight.bin", path_a / "weights" / "weight.bin")
                )
                self.assertTrue(
                    os.path.samefile(src_enc_b / "weights" / "weight.bin", path_b / "weights" / "weight.bin")
                )
                # New weights of the same size at the same path are read again, so they get their own copy.
                active_weights[0] = b"weights-data-555"
                source = src_enc_b / "weights" / "weight.bin"
                staged = root / "new-weights.bin"
                staged.write_bytes(active_weights[0])
                os.replace(staged, source)
                path_c = coreml_windows.ensure_short_encoder(folder_b)
                self.assertNotIn(path_c, (path_a, path_b))
                self.assertEqual((path_c / "weights" / "weight.bin").read_bytes(), active_weights[0])
                self.assertEqual(len(compile_calls), 3)
                # Changing model.mil produces a fresh fingerprint and cache path.
                (src_enc_b / "model.mil").write_text(
                    coreml_windows._HEADER_SIG + "\n// changed\n", encoding="utf-8"
                )
                path_b2 = coreml_windows.ensure_short_encoder(folder_b)
                self.assertNotIn(path_b2, (path_b, path_c))
                self.assertEqual(len(compile_calls), 4)

            # Direct _MLModelProxy runtime forwards function_name without importing coremltools.
            proxy_calls: list[tuple] = []

            class FakeProxy:
                def __init__(self, path, unit, fn_name, hints, asset):
                    proxy_calls.append((path, unit, fn_name, hints, asset))

            with mock.patch.object(
                coreml, "_import_libcoremlpython", return_value=mock.Mock(_MLModelProxy=FakeProxy)
            ):
                rt, label = coreml._import_coreml_runtime()
                self.assertEqual(label, "libcoremlpython")
                rt.models.CompiledMLModel(
                    str(path_a), compute_units=rt.ComputeUnit.CPU_AND_NE, function_name="w5"
                )
            self.assertEqual(proxy_calls, [(str(path_a), "CPU_AND_NE", "w5", {}, None)])

            # CoreMLParakeet loads w5/w8 in __init__ when asked to (tests/test_short_windows.py has
            # the other way), falls back cleanly to 15 s on error, and close() releases the handles.
            loaded_fns: list[str] = []

            def fake_compiled_model(path: str, compute_units=None, function_name=None):
                if function_name is not None:
                    loaded_fns.append(function_name)
                return mock.Mock(path=path, function_name=function_name)

            fake_ct.models.CompiledMLModel.side_effect = fake_compiled_model
            with (
                mock.patch.object(
                    coreml, "_import_coreml_runtime", return_value=(fake_ct, "libcoremlpython")
                ),
                mock.patch.object(coreml_windows, "can_build_short_windows", return_value=True),
                mock.patch.object(coreml_windows, "ensure_short_encoder", return_value=path_a),
            ):
                parakeet = coreml.CoreMLParakeet(folder)
                self.assertEqual([e.max_frames for e in parakeet._short_encs], [501, 801])
                self.assertEqual(loaded_fns, ["w5", "w8"])
                parakeet.close()
                self.assertEqual(parakeet._short_encs, ())

            with (
                mock.patch.object(
                    coreml, "_import_coreml_runtime", return_value=(fake_ct, "libcoremlpython")
                ),
                mock.patch.object(coreml_windows, "can_build_short_windows", return_value=True),
                mock.patch.object(
                    coreml_windows, "ensure_short_encoder", side_effect=RuntimeError("boom")
                ),
            ):
                fallback = coreml.CoreMLParakeet(folder)
                self.assertEqual(fallback._short_encs, ())
                fallback.close()

    def test_bark_pro_startup_helper_primes_bark_model_without_blocking_hotkey(self):
        voice = app.VoiceToText(
            config.Config(backend="parakeet-coreml", stt_model=coreml.BARK_PRO_REPO, cleanup_enabled=False)
        )
        with (
            mock.patch.object(app.VoiceToText, "_prime_stt", self.real_prime_stt),
            mock.patch.object(app.subprocess, "Popen") as popen,
        ):
            self.assertTrue(voice._prime_stt())

        self.assertEqual(
            popen.call_args.args[0],
            [sys.executable, "-c", app.STT_PRIMER, coreml.BARK_PRO_REPO, ""],
        )

    def test_bark_pro_builtin_short8_detection_and_window_dispatch(self):
        from v2t import coreml_windows

        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for name in coreml.FILES:
                p = folder / name
                if name.endswith(".mlmodelc"):
                    p.mkdir(parents=True)
                else:
                    p.write_text('{"0": "\\u2581ok"}', encoding="utf-8")
            mil_path = folder / "Encoder_v2.mlmodelc" / "model.mil"

            # Parakeet v3 single-function MIL has no built-in short8.
            mil_path.write_text(coreml_windows._HEADER_SIG + "\n", encoding="utf-8")
            with mock.patch.object(coreml_windows, "_macos_major", return_value=15):
                self.assertEqual(coreml_windows.builtin_short_windows(folder), ())

            # Bark 3.0 Pro multifunction MIL declares short8 taking the full 1501-frame mel.
            mil_path.write_text(
                "program(1.3) {\n"
                "    func full15<ios18>(tensor<fp32, [1, 128, 1501]> mel, tensor<int32, [1]> mel_length) {}\n"
                "    func short8<ios18>(tensor<fp32, [1, 128, 1501]> mel, tensor<int32, [1]> mel_length) {}\n"
                "}\n",
                encoding="utf-8",
            )
            with mock.patch.object(coreml_windows, "_macos_major", return_value=14):
                self.assertEqual(coreml_windows.builtin_short_windows(folder), ())
            with mock.patch.object(coreml_windows, "_macos_major", return_value=15):
                self.assertEqual(
                    coreml_windows.builtin_short_windows(folder),
                    (("short8", 801, 1501),),
                )

            # CoreMLParakeet loads short8 from Encoder_v2.mlmodelc and dispatches <= 801 without slicing mel.
            seen: list[tuple[str, tuple[int, ...], int]] = []
            mel_full = np.zeros((1, 128, 1501), dtype=np.float32)
            mel_len_box = [400]

            def make_enc(tag: str):
                def predict(inputs):
                    seen.append((tag, tuple(inputs["mel"].shape), int(inputs["mel_length"].item())))
                    return {
                        "encoder": np.zeros((1, 4, 1), np.float32),
                        "encoder_length": np.array([1], np.int32),
                    }

                return types.SimpleNamespace(predict=predict)

            loaded_calls: list[tuple[str, object, str | None]] = []

            def fake_compiled(path: str, compute_units=None, function_name=None):
                loaded_calls.append((Path(path).name, compute_units, function_name))
                name = Path(path).name
                if name == "Preprocessor.mlmodelc":
                    return types.SimpleNamespace(
                        predict=lambda _in: {
                            "mel": mel_full,
                            "mel_length": np.array([mel_len_box[0]], np.int32),
                        }
                    )
                if name == "Encoder_v2.mlmodelc":
                    return make_enc(function_name or "full15")
                if name == "Decoder.mlmodelc":
                    return types.SimpleNamespace(
                        predict=lambda _in: {
                            "decoder": np.zeros((1, 1, 1), np.float32),
                            "h_out": np.zeros(coreml.DECODER_STATE, np.float32),
                            "c_out": np.zeros(coreml.DECODER_STATE, np.float32),
                        }
                    )
                return types.SimpleNamespace(
                    predict=lambda _in: {
                        "token_id": np.array([0], np.int32),
                        "duration": np.array([1], np.int32),
                    }
                )

            fake_ct = types.SimpleNamespace(
                ComputeUnit=coreml._ComputeUnit,
                models=types.SimpleNamespace(CompiledMLModel=fake_compiled),
            )
            with (
                mock.patch.object(
                    coreml, "_import_coreml_runtime", return_value=(fake_ct, "libcoremlpython")
                ),
                mock.patch.object(coreml_windows, "_macos_major", return_value=15),
            ):
                bark = coreml.CoreMLParakeet(folder, lead_silence_s=0.25)
                self.assertEqual(
                    [(e.max_frames, e.input_frames) for e in bark._short_encs],
                    [(801, 1501)],
                )
                self.assertIn(("Encoder_v2.mlmodelc", coreml._ComputeUnit.CPU_AND_NE, None), loaded_calls)
                self.assertIn(("Encoder_v2.mlmodelc", coreml._ComputeUnit.CPU_AND_NE, "short8"), loaded_calls)

                for mlen, expected_tag in ((400, "short8"), (801, "short8"), (802, "full15"), (1501, "full15")):
                    mel_len_box[0] = mlen
                    self.assertEqual(bark.window(np.zeros(1600, np.float32)), "ok")
                    # Full 1501-frame mel is passed to Bark's short8 (never truncated to 801)
                    self.assertEqual(seen[-1], (expected_tag, (1, 128, 1501), mlen))
                bark.close()

                no_short = coreml.CoreMLParakeet(folder, short_windows=False)
                self.assertEqual(no_short._short_encs, ())
                no_short.close()

    def test_bark_pro_quantize_multifunction_int8_and_compiled_execution(self):
        """Real synthetic Bark-shaped fp16 multifunction Encoder.mlpackage -> int8
        quantisation (weight-shared full15 + short8, default full15) and compiled
        Core ML execution on macOS 15+ (CPU_ONLY, <1 MB scratch, zero e5bundlecache)."""
        import coremltools as ct
        from coremltools.converters.mil import Builder as mb
        from coremltools.converters.mil.mil import types
        from coremltools.proto import Model_pb2
        from v2t import coreml_windows

        rng = np.random.default_rng(13)
        weight = (rng.standard_normal((64, 128)) * 0.1).astype(np.float16)

        @mb.program(
            input_specs=[
                mb.TensorSpec(shape=(1, 128, 1501), dtype=types.fp32),
                mb.TensorSpec(shape=(1,), dtype=types.int32),
            ],
            opset_version=ct.target.iOS18,
        )
        def prog_full(mel, mel_length):
            x = mb.cast(x=mel, dtype="fp16")
            x = mb.slice_by_index(x=x, begin=[0, 0, 0], end=[1, 128, 1501], stride=[1, 1, 8])
            x = mb.transpose(x=x, perm=[0, 2, 1])
            y = mb.linear(x=x, weight=weight)
            y = mb.transpose(x=y, perm=[0, 2, 1])
            enc = mb.cast(x=y, dtype="fp32", name="encoder")
            el = mb.add(x=mb.floor_div(x=mel_length, y=np.int32(8)), y=np.int32(1))
            el = mb.minimum(x=el, y=np.int32(188), name="encoder_length")
            return enc, el

        @mb.program(
            input_specs=[
                mb.TensorSpec(shape=(1, 128, 1501), dtype=types.fp32),
                mb.TensorSpec(shape=(1,), dtype=types.int32),
            ],
            opset_version=ct.target.iOS18,
        )
        def prog_short(mel, mel_length):
            x = mb.slice_by_index(x=mel, begin=[0, 0, 0], end=[1, 128, 801])
            x = mb.cast(x=x, dtype="fp16")
            x = mb.slice_by_index(x=x, begin=[0, 0, 0], end=[1, 128, 801], stride=[1, 1, 8])
            x = mb.transpose(x=x, perm=[0, 2, 1])
            y = mb.linear(x=x, weight=weight)
            y = mb.transpose(x=y, perm=[0, 2, 1])
            enc = mb.cast(x=y, dtype="fp32", name="encoder")
            el = mb.add(x=mb.floor_div(x=mel_length, y=np.int32(8)), y=np.int32(1))
            el = mb.minimum(x=el, y=np.int32(101), name="encoder_length")
            return enc, el

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            p_full, p_short = root / "full15.mlpackage", root / "short8.mlpackage"
            ct.convert(prog_full, minimum_deployment_target=ct.target.iOS18, skip_model_load=True).save(str(p_full))
            ct.convert(prog_short, minimum_deployment_target=ct.target.iOS18, skip_model_load=True).save(str(p_short))

            desc = ct.utils.MultiFunctionDescriptor()
            desc.add_function(str(p_full), src_function_name="main", target_function_name="full15")
            desc.add_function(str(p_short), src_function_name="main", target_function_name="short8")
            desc.default_function_name = "full15"
            fp16_pkg = root / "Encoder.mlpackage"
            ct.utils.save_multifunction(desc, str(fp16_pkg))

            int8_pkg = root / "Encoder_int8.mlpackage"
            work_dir = root / "work"
            # Verify quantize_multifunction_int8 works without coremltools.libcoremlpython (Linux CI).
            with mock.patch.dict(sys.modules, {"coremltools.libcoremlpython": None}):
                coreml_windows.quantize_multifunction_int8(fp16_pkg, int8_pkg, work_dir=work_dir)
            self.assertFalse(work_dir.exists())
            # No stray hidden staging directory left in root beside int8_pkg.
            self.assertEqual(
                sorted(p.name for p in root.iterdir()),
                ["Encoder.mlpackage", "Encoder_int8.mlpackage", "full15.mlpackage", "short8.mlpackage"],
            )

            spec = Model_pb2.Model()
            spec.ParseFromString((int8_pkg / "Data/com.apple.CoreML/model.mlmodel").read_bytes())
            self.assertEqual(spec.description.defaultFunctionName, "full15")
            self.assertEqual([f.name for f in spec.description.functions], ["full15", "short8"])

            fp16_w = (fp16_pkg / "Data/com.apple.CoreML/weights/weight.bin").stat().st_size
            int8_w = (int8_pkg / "Data/com.apple.CoreML/weights/weight.bin").stat().st_size
            # Weight-shared int8 must shrink the fp16 weight blob substantially (~0.5x).
            self.assertLess(int8_w, int(fp16_w * 0.7))

            if coreml_windows._macos_major() < 15:
                return

            fp16_comp = root / "fp16.mlmodelc"
            int8_comp = root / "Encoder_v2.mlmodelc"
            ct.utils.compile_model(str(fp16_pkg), str(fp16_comp))
            ct.utils.compile_model(str(int8_pkg), str(int8_comp))

            self.assertEqual(coreml_windows.builtin_short_windows(root), (("short8", 801, 1501),))

            rt, _ = coreml._import_coreml_runtime()
            m_fp16 = rt.models.CompiledMLModel(str(fp16_comp), compute_units=rt.ComputeUnit.CPU_ONLY)
            m_full = rt.models.CompiledMLModel(str(int8_comp), compute_units=rt.ComputeUnit.CPU_ONLY)
            m_short = rt.models.CompiledMLModel(
                str(int8_comp), compute_units=rt.ComputeUnit.CPU_ONLY, function_name="short8"
            )
            owner = self._bare_coreml()
            self.addCleanup(owner._release_held)

            mel = np.zeros((1, 128, 1501), dtype=np.float32)
            mel[:, :, :1000] = rng.standard_normal((1, 128, 1000)).astype(np.float32)

            # Default function is full15 (188 frames, not truncated to 101).
            o_long = owner._predict(m_full, {"mel": mel, "mel_length": np.array([1000], dtype=np.int32)})
            self.assertEqual(o_long["encoder"].shape, (1, 64, 188))
            self.assertEqual(int(o_long["encoder_length"].item()), 126)

            # short8 accepts the full [1, 128, 1501] mel, returns 101 frames, and matches fp16 closely.
            o_fp16 = owner._predict(m_fp16, {"mel": mel, "mel_length": np.array([400], dtype=np.int32)})
            o_short = owner._predict(m_short, {"mel": mel, "mel_length": np.array([400], dtype=np.int32)})
            self.assertEqual(o_short["encoder"].shape, (1, 64, 101))
            self.assertEqual(int(o_short["encoder_length"].item()), 51)
            np.testing.assert_allclose(
                o_short["encoder"][:, :, :51], o_fp16["encoder"][:, :, :51], atol=0.05, rtol=0.0
            )


if __name__ == "__main__":
    unittest.main()
