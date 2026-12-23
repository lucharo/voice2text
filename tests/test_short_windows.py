"""Core ML's shorter windows arriving after the speech model is ready: coreml.ShortWindows with its
helper process and Core ML faked, and the two programs that use it (the app and `v2t serve`)."""

import contextlib
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
from loguru import logger

from v2t import app, backends, config, coreml, serve

W5, W8 = ("w5", 501, 501), ("w8", 801, 801)
PLENTY = 50_000_000_000


class Helper:
    """The helper process: at work until `code` is set."""

    def __init__(self, command, code=None):
        self.command, self.code, self.killed, self.pid = command, code, False, 4242

    def poll(self):
        return self.code

    def kill(self):
        self.killed, self.code = True, -9

    def wait(self):
        return self.code


class Harness(unittest.TestCase):
    def setUp(self):
        self.helpers: list[Helper] = []
        self.spare = PLENTY
        self.loaded: list[str] = []  # windows loaded into the model in use
        self.load_fails = False

        def popen(command, **_kwargs):
            self.helpers.append(Helper(command))
            return self.helpers[-1]

        def load(_folder, window):
            if self.load_fails:
                raise RuntimeError("no such function")
            self.loaded.append(window[0])
            return coreml._ShortEncoder(window[1], window[0], window[2]), 0.2

        for patch in (
            mock.patch.object(coreml.subprocess, "Popen", side_effect=popen),
            mock.patch.object(coreml, "spare_disk_bytes", side_effect=lambda: self.spare),
            mock.patch.object(coreml, "short_windows", return_value=[W5, W8]),
            mock.patch.object(coreml, "load_short_window", side_effect=load),
            mock.patch.object(coreml.priority, "mapped_coreml_files", return_value=[]),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    @contextlib.contextmanager
    def log(self):
        lines: list[str] = []
        sink = logger.add(lambda message: lines.append(message.record["message"]), level="INFO")
        try:
            yield lines
        finally:
            logger.remove(sink)

    def model(self) -> coreml.CoreMLParakeet:
        model = object.__new__(coreml.CoreMLParakeet)
        model.folder, model.enc = Path("/models"), "15s"
        model._short_encs, model._pinned, model._held = (), (), {}
        return model

    def helped(self) -> list[str]:
        return [helper.command[-1] for helper in self.helpers]


class ShortWindowsTests(Harness):
    def test_each_window_is_added_once_a_helper_has_read_it_from_the_cache(self):
        model = self.model()
        windows = coreml.ShortWindows(model)

        self.assertFalse(windows.ready())
        self.assertFalse(windows.ready())  # still at work: no second helper
        self.assertEqual(
            [helper.command for helper in self.helpers],
            [[sys.executable, "-c", coreml.WINDOW_PRIMER, "/models", "w5"]],
        )
        self.assertEqual(model._encoder_for(300), ("15s", None))  # meanwhile the 15 s window takes it

        self.helpers[0].code = 0
        self.assertTrue(windows.ready())
        windows.add()
        self.assertEqual([model._encoder_for(n) for n in (300, 700)], [("w5", 501), ("15s", None)])

        self.assertFalse(windows.ready())
        self.helpers[1].code = 0
        self.assertTrue(windows.ready())
        windows.add()
        self.assertEqual([model._encoder_for(n)[0] for n in (300, 700, 900)], ["w5", "w8", "15s"])
        self.assertFalse(windows.ready())
        self.assertEqual(self.helped(), ["w5", "w8"])

    def test_a_window_that_had_to_be_prepared_is_added_only_after_a_second_helper_reads_it(self):
        windows = coreml.ShortWindows(self.model())
        windows.ready()
        self.helpers[0].code = coreml.HAD_TO_PREPARE
        self.spare = 0  # what was just prepared took the room: reading it back needs none
        self.assertFalse(windows.ready())
        self.assertEqual(self.helped(), ["w5", "w5"])
        self.helpers[1].code = 0
        self.assertTrue(windows.ready())
        windows.add()
        self.spare = PLENTY

        # the next window gets its own two tries
        windows.ready()
        self.helpers[2].code = coreml.HAD_TO_PREPARE
        self.assertFalse(windows.ready())
        self.assertEqual(self.helped(), ["w5", "w5", "w8", "w8"])
        self.assertEqual(self.loaded, ["w5"])

    def test_windows_macos_does_not_keep_or_a_helper_cannot_load_are_left_out(self):
        for codes, said in (([coreml.HAD_TO_PREPARE] * 2, "macOS does not keep"), ([1], "exited with 1")):
            with self.subTest(codes=codes), self.log() as lines:
                self.helpers.clear()
                windows = coreml.ShortWindows(self.model())
                windows.ready()
                for code in codes:
                    self.helpers[-1].code = code
                    self.assertFalse(windows.ready())
                self.assertFalse(windows.ready())
                self.assertEqual(len(self.helpers), len(codes))
                (line,) = [line for line in lines if "Leaving out" in line]
                self.assertIn("(w5 and w8)", line)
                self.assertIn(said, line)
        self.assertEqual(self.loaded, [])

    def test_too_little_disk_leaves_the_windows_out_with_one_line(self):
        self.spare = coreml.WINDOW_DISK_BYTES - 1
        with self.log() as lines:
            windows = coreml.ShortWindows(self.model())
            self.assertEqual([windows.ready() for _ in range(3)], [False] * 3)
        self.assertEqual(self.helpers, [])
        self.assertEqual(len(lines), 1)
        self.assertIn("the disk is nearly full", lines[0])

        for enough in (coreml.WINDOW_DISK_BYTES, None):  # None: macOS does not say
            self.spare = enough
            coreml.ShortWindows(self.model()).ready()
        self.assertEqual(self.helped(), ["w5", "w5"])

    def test_a_window_that_fails_to_load_leaves_the_model_as_it_was(self):
        model = self.model()
        windows = coreml.ShortWindows(model)
        windows.ready()
        self.helpers[0].code, self.load_fails = 0, True
        self.assertTrue(windows.ready())
        windows.add()
        self.assertFalse(windows.ready())
        self.assertEqual((model._encoder_for(300), len(self.helpers)), (("15s", None), 1))

    def test_close_ends_a_helper_at_work_and_starts_no_other(self):
        windows = coreml.ShortWindows(self.model())
        windows.ready()
        windows.close()
        self.assertTrue(self.helpers[0].killed)
        self.assertFalse(windows.ready())
        self.assertEqual(len(self.helpers), 1)

    def test_close_from_another_thread_ends_a_helper_that_is_just_starting(self):
        windows = coreml.ShortWindows(self.model())
        starting, go_on = threading.Event(), threading.Event()
        self.addCleanup(go_on.set)

        def slow_popen(command, **_kwargs):
            starting.set()
            go_on.wait(5)
            self.helpers.append(Helper(command))
            return self.helpers[-1]

        with mock.patch.object(coreml.subprocess, "Popen", side_effect=slow_popen):
            starter = threading.Thread(target=windows.ready)
            starter.start()
            self.assertTrue(starting.wait(5))
            closer = threading.Thread(target=windows.close)
            closer.start()
            closer.join(0.2)  # it must wait for the helper, so it is still running here
            go_on.set()
            starter.join(5)
            closer.join(5)
            self.assertFalse(windows.ready())
        self.assertEqual([helper.killed for helper in self.helpers], [True])


class HelperTests(unittest.TestCase):
    def test_the_helper_says_whether_core_ml_had_to_prepare_the_window(self):
        for seconds, code in ((0.3, 0), (coreml.PREPARED_S + 1, coreml.HAD_TO_PREPARE)):
            with (
                mock.patch.object(coreml, "short_windows", return_value=[W5, W8]),
                mock.patch.object(coreml, "load_short_window", return_value=(None, seconds)) as load,
            ):
                self.assertEqual(coreml.prime_short_window("/models", "w8"), code)
            load.assert_called_once_with(Path("/models"), W8)

    @unittest.skipUnless(sys.platform == "darwin", "macOS's own reading of the disk")
    def test_macos_says_how_much_disk_it_can_spare(self):
        self.assertGreaterEqual(coreml.spare_disk_bytes(), 0)


class MakeSttTests(unittest.TestCase):
    def test_the_speech_model_loads_without_its_shorter_windows_unless_asked(self):
        with (
            mock.patch.object(coreml, "CoreMLParakeet") as load,
            mock.patch.object(coreml, "model_folder", return_value=Path("/models")),
        ):
            stt = backends.make_stt("parakeet-coreml")
            backends.make_stt("parakeet-coreml", short_windows=True)
        self.assertEqual([call.kwargs["short_windows"] for call in load.call_args_list], [False, True])
        stt.coreml.folder = Path("/models")
        with mock.patch.object(coreml, "short_windows", return_value=[W5]):
            self.assertEqual(backends.add_short_windows(stt).waiting, [W5])
        self.assertIsNone(backends.add_short_windows(object()))


class InUse(Harness):
    """A real ParakeetCoreMLSTT over a faked model."""

    def setUp(self):
        super().setUp()
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        env = mock.patch.dict("os.environ", {"V2T_HOME": home.name})
        env.start()
        self.addCleanup(env.stop)
        self.core = self.model()
        self.core.decode = lambda audio: "words"
        self.core.favour = lambda terms: None
        self.stt = object.__new__(backends.ParakeetCoreMLSTT)
        self.stt.coreml = self.core


class AppTests(InUse):
    def setUp(self):
        super().setUp()
        config.ensure_dirs()
        execv = mock.patch.object(app.os, "execv")  # a restart must never replace the test run
        self.execv = execv.start()
        self.addCleanup(execv.stop)

    def voice(self) -> app.VoiceToText:
        voice = app.VoiceToText(config.Config(backend="parakeet-coreml", cleanup_enabled=False))
        with mock.patch.object(backends, "make_stt", return_value=self.stt):
            voice._load_stt(announce=False)
        return voice

    def test_the_app_is_ready_with_the_15_s_window_and_adds_the_others_between_dictations(self):
        voice = self.voice()
        self.assertEqual((voice.stt, self.helpers), (self.stt, []))  # ready before any helper starts

        voice._add_short_window()
        self.helpers[0].code = 0
        for busy in ("recording", "starting", "processing", "hotkey_pending"):
            setattr(voice, busy, True)
            voice._add_short_window()
            setattr(voice, busy, False)
            self.assertEqual(self.loaded, [], busy)
        voice.jobs.put(None)
        voice._add_short_window()
        self.assertEqual(self.loaded, [], "a dictation waits")
        voice.jobs.get()

        voice._add_short_window()
        self.assertEqual(self.loaded, ["w5"])
        self.assertFalse(voice.models_loading)

    def test_the_main_loop_adds_them(self):
        voice = self.voice()
        voice.cfg.preview = ""

        class Listener(mock.MagicMock):
            def is_alive(self):
                return True

        listener = Listener()
        listener.__enter__.return_value = listener
        turns = []

        def process_next(timeout=None):
            turns.append(timeout)
            for helper in self.helpers:
                helper.code = 0
            voice.stopping = len(turns) > 5
            return True

        with (
            mock.patch.object(app, "_listener", return_value=listener),
            mock.patch.object(app, "_resolve_hotkey", return_value=object()),
            mock.patch.object(app, "globe_key_warning", return_value=""),
            mock.patch.object(app.signal, "signal"),
            mock.patch.object(voice, "_start_hotkey_thread"),
            mock.patch.object(voice, "warmup"),
            mock.patch.object(voice, "process_next", side_effect=process_next),
        ):
            voice.run()

        self.assertEqual(self.loaded, ["w5", "w8"])

    def test_a_new_speech_model_a_restart_and_a_stop_each_end_the_helper(self):
        voice = self.voice()
        voice._add_short_window()
        voice._reload()
        self.execv.assert_called_once()
        self.assertTrue(self.helpers[0].killed)

        voice = self.voice()
        voice._add_short_window()
        new = config.Config(backend="parakeet", cleanup_enabled=False)
        other = mock.Mock(sample_rate=16000, decode=mock.Mock(return_value=""), streaming=False)
        voice.reloading = True
        with mock.patch.object(config, "load", return_value=new), mock.patch.object(backends, "make_stt", return_value=other):
            voice._apply_settings()
        self.execv.assert_called_once()  # applied in place
        self.assertTrue(self.helpers[1].killed)
        self.assertIsNone(voice.short_windows)

        voice = self.voice()
        voice._add_short_window()
        voice.shutdown()
        self.assertTrue(self.helpers[2].killed)


class ServeTests(InUse):
    def test_serve_answers_with_the_15_s_window_and_adds_the_others_between_requests(self):
        started, added = threading.Event(), threading.Event()
        cfg = config.load({"backend": "parakeet-coreml"})
        engine = serve.Engine(cfg, make_stt=lambda *_: self.stt)
        self.addCleanup(engine.close)
        add = self.core.add_short_window

        def add_and_tell(window):
            seconds = add(window)
            if window == W8:
                added.set()
            return seconds

        self.core.add_short_window = add_and_tell
        ready = coreml.ShortWindows.ready

        def ready_and_tell(windows):
            answer = ready(windows)
            started.set()
            return answer

        with mock.patch.object(coreml.ShortWindows, "ready", ready_and_tell):
            engine.load().result(5)
            self.assertTrue(started.wait(5))
            self.assertEqual((engine.ready.is_set(), self.loaded), (True, []))
            self.assertEqual(engine._submit(self.stt.decode, np.zeros(16)).result(5), "words")
            for _ in (W5, W8):
                while not self.helpers or self.helpers[-1].code is not None:
                    self.assertTrue(started.wait(5))
                    started.clear()
                self.helpers[-1].code = 0
            self.assertTrue(added.wait(5))
        self.assertEqual(self.loaded, ["w5", "w8"])


if __name__ == "__main__":
    unittest.main()
