"""The benchmark scripts (utils/asr_grid): the grid, the timings and the cleanup report, without a model."""

from __future__ import annotations

import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
from scipy.io import wavfile
from v2t import backends, coreml

from utils.asr_grid import grid  # puts its folder on the path

import bench  # isort: skip


class TestGrid(unittest.TestCase):
    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tempdir.cleanup)
        home = mock.patch.dict(os.environ, {"V2T_HOME": self.tempdir.name})
        home.start()
        self.addCleanup(home.stop)

    def test_parakeet_fine_tunes_do_not_vote_on_each_others_references(self):
        family = grid.family("parakeet-v3-coreml")
        for system in ("ribbon-1", "ribbon-1-coreml", "ribbon-1-coreml-clean",
                       "transcribepsy2", "transcribepsy2-clean", "transcribepsy2-coreml"):
            with self.subTest(system=system):
                self.assertEqual(grid.family(system), family)
        self.assertNotEqual(grid.family("cohere-transcribe-2-coreml"), family)

    def test_fluid_audio_sends_the_right_model_folder_and_prompt(self):
        # A real helper takes its weights directory at launch, then the arm and
        # prompt on stdin. In particular, both sizes of Cohere can use fp16.
        cases = [
            ("cohere-transcribe-2-nano-coreml-f16", "cohere-nano", "cohere-transcribe-2-nano-coreml", None),
            ("cohere-transcribe-2-coreml", "cohere-2", "cohere-transcribe-2-coreml", None),
            ("cohere-transcribe-2-coreml-clean", "cohere-2", "cohere-transcribe-2-coreml", "clean"),
            ("ribbon-1-coreml", "ribbon-1", "ribbon-1-coreml", None),
            ("ribbon-1-coreml-clean", "ribbon-1", "ribbon-1-coreml-clean", "clean"),
            ("transcribepsy2-coreml", "transcribepsy2", "transcribepsy2-coreml", None),
            ("nemotron-unified-int8", "nemotron", "nemotron-unified-coreml/coreml", None),
        ]
        for system, arm, folder, transcript in cases:
            with self.subTest(system=system), mock.patch.object(grid.FluidAudio, "helper", Path(sys.executable)), \
                    mock.patch.object(subprocess, "Popen") as launch:
                proc = launch.return_value
                proc.stdin = io.StringIO()
                proc.stdout = io.StringIO('@@ {"text":"hola","decode_s":0.1,"peak_mem_gb":0.2}\n')
                runtime, repo, mode = grid.SYSTEMS[system]
                engine = grid.RUNTIMES[runtime](repo, mode)
                result = engine.run({"path": "sample.wav", "lang": "es"})
                flag = "cohere" if arm.startswith("cohere") else "nemotron" if arm == "nemotron" else "parakeet"
                self.assertEqual(launch.call_args.args[0][1:], [
                    f"--{flag}-dir", str(grid.EVAL / "grid-models" / folder),
                ])
                request = json.loads(proc.stdin.getvalue())
                self.assertEqual((request["arm"], request["lang"], request.get("transcript")), (arm, "es", transcript))
                if arm.startswith("cohere"):
                    self.assertEqual(request["precision"], "f16")
                self.assertEqual(result, {"offline": "hola", "offline_s": 0.1, "peak_mem_gb": 0.2})

    def test_nemo_references_use_local_checkpoints_and_only_fold_clean_on_request(self):
        root = Path(self.tempdir.name)
        nemo = mock.Mock()
        psy = mock.Mock()
        modules = {"nemo.collections.asr.models": nemo, "transcribepsy2": psy}
        with mock.patch.dict(sys.modules, modules), mock.patch.object(grid, "EVAL", root):
            for system, name in [("ribbon-1", "ribbon-1"), ("transcribepsy2", "TranscribePsy2-0.6B"),
                                 ("transcribepsy2-clean", "TranscribePsy2-0.6B")]:
                runtime, repo, mode = grid.SYSTEMS[system]
                path = root / "grid-models" / name / f"{name}.nemo"
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
                engine = grid.RUNTIMES[runtime](repo, mode)
                if system == "ribbon-1":
                    nemo.ASRModel.restore_from.assert_called_once_with(str(path), map_location="cpu")
                else:
                    psy.load.assert_called_with(str(path), map_location="cpu", clean_mode=system.endswith("-clean"))
                self.assertEqual(engine.model.cfg.decoding.strategy, "greedy_batch")
                engine.model.transcribe.return_value = [types.SimpleNamespace(text=" hola ")]
                self.assertEqual(engine.decode(np.zeros(16000, dtype=np.float32)), "hola")
            path.unlink()
            psy.reset_mock()
            with self.assertRaises(FileNotFoundError):
                grid.RUNTIMES[runtime](repo, mode)
            psy.load.assert_not_called()

    def test_grid_compute_uses_the_shipped_short_and_long_clip_paths(self):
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
        from oasr import score_pair  # on sys.path once grid is imported

        compound = grid.edits(grid.normalise("We go to night.", "en"), grid.normalise("we go tonight", "en"))
        spanish_numbers = score_pair("En 1960 llegó.", "en mil novecientos sesenta llegó", "es")
        wrong_word = score_pair("The cat sat.", "the dog sat", "en")

        self.assertEqual(compound, 0)
        self.assertEqual(spanish_numbers, (0, 5))
        self.assertEqual(wrong_word, (1, 3))

    def test_grid_fleurs_references_keep_the_words_inside_parentheses(self):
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
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "sets").mkdir()
            (root / "sets" / "fleurs-es-full.jsonl").write_text(json.dumps({"id": "c", "lang": "es", "duration_s": 5}) + "\n")
            with mock.patch.object(grid, "SETS", root / "sets"), mock.patch.dict(grid.RUNTIMES, {"fermion": mock.Mock(side_effect=AssertionError("loaded"))}):
                with self.assertRaisesRegex(SystemExit, "English only"):
                    grid.run("phonon-2", "fleurs-es-full", None)

    def test_grid_empty_cell_has_no_scored_results(self):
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

        # The probes, which are other processes, find this module.
        env = bench._probe_env()
        self.assertEqual(env["PYTHONPATH"].split(os.pathsep)[0], str(Path(bench.__file__).parent))

    def test_grid_run_records_machine_load_and_peak_memory_in_sidecar_and_report(self):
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

    def test_apples_model_is_not_run_through_the_app(self):
        with (
            mock.patch.object(bench, "bench_cleanup") as ran,
            contextlib.redirect_stdout(io.StringIO()),
            self.assertRaisesRegex(SystemExit, "utils/mac_afm"),
        ):
            bench.main(["--cleanup", "--cleanup-models", "apple:apple-intelligence"])
        ran.assert_not_called()


if __name__ == "__main__":
    unittest.main()
