"""What a crash leaves of a dictation, and what v2t makes of it when it starts again (#452)."""

import contextlib
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

from v2t import app, config, unfinished

RATE = 16000
HOLD_S = app.RATE_HOLD_S
# An engine that records, says how much it has heard, and dies as a crash would end it.
CRASH = """
import os, signal, sys, time
from unittest import mock
import numpy as np
from v2t import app, config, unfinished
unfinished.Saving.__init__.__defaults__, app.RATE_HOLD_S = (0.02,), 0  # what is measured takes its time
config.ensure_dirs()
lock = config.acquire_instance_lock()
voice = app.VoiceToText(config.Config(cleanup_enabled=False, keep_last_audio=False))
with mock.patch.object(app.mic, "InputStream"):
    voice.start_recording()
for n in range(1, 4):  # what comes later is added to what is there
    voice._take_block(np.full((16000, 1), n / 10, dtype=np.float32))
    while not (files := unfinished.left()) or files[0].stat().st_size < 44 + n * 32000:
        time.sleep(0.005)
os.kill(os.getpid(), signal.SIGKILL)
"""


def said(seconds: float = 1.0, level: float = 0.1) -> np.ndarray:
    return np.full((int(seconds * RATE), 1), level, dtype=np.float32)


class UnfinishedTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        for patch in (
            mock.patch.dict(os.environ, {"V2T_HOME": home.name}),
            mock.patch.object(app, "_frontmost_app", return_value=(None, None)),
            mock.patch.object(app.mic, "InputStream"),
            mock.patch.object(app, "RATE_HOLD_S", 0),  # what comes is saved at once
        ):
            patch.start()
            self.addCleanup(patch.stop)
        notify = mock.patch.object(app, "_notify")
        self.notify = notify.start()
        self.addCleanup(notify.stop)
        config.ensure_dirs()
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)

    def engine(self, **settings) -> app.VoiceToText:
        voice = app.VoiceToText(config.Config(**{"cleanup_enabled": False, **settings}))
        self.addCleanup(voice.live_socket.close)
        voice.stt = mock.Mock(sample_rate=RATE, decode=mock.Mock(return_value="buy milk"))
        paste = mock.patch.object(voice, "paste_to_cursor")
        voice.pasted = paste.start()
        self.addCleanup(paste.stop)
        return voice

    def recording(self, **settings) -> app.VoiceToText:
        """An engine that records, with a second of it saved."""
        voice = self.engine(**settings)
        voice.can_stream = lambda: False
        voice.start_recording()
        voice._take_block(said())
        voice.frames.saving.save()
        self.assertEqual(len(unfinished.left()), 1)
        return voice

    def cut_off(self, audio: np.ndarray, rate: int = RATE, stamp: str = "2026-12-24T10-00-00Z") -> Path:
        """What a crash at the end of `audio` leaves."""
        saving = unfinished.Saving(app.Capture([audio]), rate)
        saving.finish()
        saving.thread.join(10)
        return saving.path.rename(saving.path.with_name(f"{stamp}-0123abcd.wav"))

    @staticmethod
    def took(blocks: app.Capture, level: float) -> None:
        """A second more from the microphone."""
        blocks.append(said(level=level))
        blocks.meter.add(100.0 + len(blocks), RATE)

    def recover(self, voice: app.VoiceToText) -> None:
        voice.cut_off = unfinished.left()
        voice._recover_unfinished()

    def test_what_was_said_before_a_crash_is_in_the_history_after_the_next_start(self):
        with subprocess.Popen([sys.executable, "-c", CRASH], cwd=Path(__file__).parents[1],
                              env={**os.environ, "V2T_HOME": os.environ["V2T_HOME"] + "/other"}) as crashed:
            self.addCleanup(crashed.kill)
            self.assertEqual(crashed.wait(60), -signal.SIGKILL)
        os.environ["V2T_HOME"] += "/other"
        file = unfinished.left()[0]
        self.assertEqual((file.stat().st_mode & 0o777, file.parent.stat().st_mode & 0o777), (0o600, 0o700))
        voice = self.engine()

        self.recover(voice)

        heard = voice.stt.decode.call_args.args[0]
        np.testing.assert_allclose(heard, np.concatenate([said(level=n / 10) for n in (1, 2, 3)]), atol=1e-4)
        row = config.read_history()[-1]
        self.assertEqual((row["clean"], row["outcome"], row["audio_s"], row["ts"]),
                         ("buy milk", "recovered", 3.0, unfinished.began(file)))
        voice.pasted.assert_not_called()  # the cursor is somewhere else by now
        self.notify.assert_called_once_with(
            "v2t stopped while you were dictating", "What you had said is in Recent Dictations.")
        self.assertEqual((unfinished.left(), len(config.kept_recordings()), voice.state), ([], 1, ""))

    def test_nothing_is_left_once_a_dictation_is_over(self):
        def pastes(voice):
            voice.stop_recording()
            voice.process_next(timeout=1)
            voice.pasted.assert_called_once()

        def fails(voice):
            voice.stt.decode.side_effect = RuntimeError("no")
            voice.stop_recording()
            voice.process_next(timeout=1)

        ends = {"pasted": pastes, "failed": fails, "Esc": lambda voice: voice.cancel_dictation(),
                "a chord": lambda voice: voice.cancel_recording(), "Stop": lambda voice: voice.shutdown()}
        for name, end in ends.items():
            with self.subTest(name):
                voice = self.recording()
                saving = voice.frames.saving
                end(voice)
                saving.thread.join(10)
                self.assertEqual(unfinished.left(), [])
                voice._withdraw_undo()

    def test_a_recording_streamed_while_it_goes_on_leaves_nothing_either(self):
        voice = self.engine()
        voice.start_recording()
        live = app.LiveTranscription(voice.frames)
        voice._take_block(said())
        voice.frames.saving.save()
        live.cancel()
        voice.process_live(live)
        self.assertEqual(unfinished.left(), [])

    def test_an_engine_that_fails_keeps_what_was_said_to_the_end(self):
        voice = self.recording()
        voice._take_block(said(0.5))
        voice.failed = True

        voice.shutdown()

        self.assertEqual(len(unfinished.read(unfinished.left()[0])), 1.5 * RATE)

    def test_undo_saves_all_of_it_again(self):
        voice = self.recording()
        voice.cancel_dictation()
        voice.undo_cancelled()
        voice._take_block(said())
        voice.frames.saving.save()
        self.assertEqual([len(unfinished.read(file)) for file in unfinished.left()], [2 * RATE])

    def test_nothing_is_saved_that_could_not_be_given_back(self):
        voice = self.engine(keep_last_audio=False, save_history=False)
        voice.start_recording()
        self.assertIsNone(voice.frames.saving)

    def test_one_that_crashes_v2t_again_is_tried_once_more_and_no_more(self):
        self.cut_off(said())
        for left in (1, 1, 0):
            voice = self.engine(keep_last_audio=False)
            voice.stt.decode.side_effect = KeyboardInterrupt  # nothing after it runs, as in a crash
            with contextlib.suppress(KeyboardInterrupt):
                self.recover(voice)
            self.assertEqual((len(unfinished.left()), voice.stt.decode.call_count), (left, left))
        self.notify.assert_not_called()

    def test_it_is_there_until_the_history_has_its_text(self):
        """A full disk or a locked database at the start after the crash, and no kept recordings to fall back on."""
        file = self.cut_off(said())
        for _ in range(3):  # however often: nothing crashed
            with mock.patch.object(config, "append_history", side_effect=OSError(28, "No space left on device")):
                self.recover(self.engine(keep_last_audio=False))
            self.assertEqual(unfinished.left(), [file])
        self.notify.assert_not_called()
        self.recover(self.engine(keep_last_audio=False))
        self.assertEqual(([row["clean"] for row in config.read_history()], unfinished.left()), (["buy milk"], []))
        self.notify.assert_called_once_with(
            "v2t stopped while you were dictating", "What you had said is in Recent Dictations.")

    def test_a_kept_recording_without_its_text_is_told(self):
        for name, broken in {
            "history": lambda voice: mock.patch.object(config, "append_history", side_effect=OSError(28, "full")),
            "model": lambda voice: mock.patch.object(voice.stt, "decode", side_effect=ValueError("no")),
        }.items():
            with self.subTest(name):
                self.notify.reset_mock()
                self.cut_off(said())
                voice = self.engine()
                with broken(voice):
                    self.recover(voice)
                self.assertEqual((unfinished.left(), len(config.kept_recordings())), ([], 1))
                self.notify.assert_called_once_with(
                    "v2t stopped while you were dictating", "Its recording is kept: v2t transcribe writes it.")
                config.delete_recordings()

    def test_a_model_that_fails_leaves_it_for_the_next_start(self):
        self.cut_off(said())
        voice = self.engine(keep_last_audio=False)
        voice.stt.decode.side_effect = ValueError("no")
        self.recover(voice)
        self.assertEqual(len(unfinished.left()), 1)
        self.recover(self.engine(keep_last_audio=False))
        self.assertEqual((len(config.read_history()), unfinished.left()), (1, []))

    def test_a_microphone_that_gives_another_rate_is_saved_at_the_speed_of_the_voice(self):
        """As its text is made from it (RateMeter): 16 kHz as asked for, then a headset at 48 kHz."""
        for every in (43, 81):  # blocks: a save 150 ms after the change, and one that leaves 70 ms from before it
            with self.subTest(every), mock.patch.object(app, "RATE_HOLD_S", HOLD_S):
                self.speak_at_two_rates(every)

    def speak_at_two_rates(self, every: int) -> None:
        tone, rates = 440, [RATE] * 200 + [48000] * 400  # 10 ms blocks: 2 s, then 4 s
        capture, now, phase = app.Capture(), 100.0, 0.0
        saving = unfinished.Saving(capture, RATE, every=3600)
        self.addCleanup(saving.remove)
        for n, rate in enumerate(rates, 1):
            count = rate // 100
            block = 0.5 * np.sin(phase + 2 * np.pi * tone * np.arange(count) / rate)
            phase, now = phase + 2 * np.pi * tone * 0.01, now + 0.01
            capture.append(block.astype(np.float32).reshape(-1, 1))
            capture.meter.add(now, count)
            if n % every == 0:
                saving.save()
        saving.finish()
        saving.thread.join(10)
        audio = unfinished.read(saving.path)[:, 0]
        self.assertAlmostEqual(len(audio) / RATE, 6.0, delta=0.02)
        for second in range(6):
            part = audio[second * RATE : (second + 1) * RATE]
            crossings = np.count_nonzero(np.diff(np.signbit(part)))
            self.assertAlmostEqual(crossings / 2 / (len(part) / RATE), tone, delta=5)

    def test_it_waits_while_the_user_dictates(self):
        self.cut_off(said())
        voice = self.engine()
        voice.can_stream = lambda: False
        voice.cut_off = unfinished.left()
        voice.start_recording()
        voice._recover_unfinished()
        voice.stt.decode.assert_not_called()
        voice.cancel_recording()
        voice._recover_unfinished()
        voice.stt.decode.assert_called_once()

    def test_silence_and_files_that_are_no_recording_are_passed_over(self):
        silent = self.cut_off(np.zeros((RATE, 1), dtype=np.float32))
        broken = silent.with_name("2026-12-24T11-00-00Z-0123abcd.wav")
        broken.write_bytes(b"RIFF")
        voice = self.engine(keep_last_audio=False)
        voice.cut_off = unfinished.left()
        for _ in range(3):
            voice._recover_unfinished()
        voice.stt.decode.assert_not_called()
        self.notify.assert_not_called()
        self.assertEqual((config.read_history(), unfinished.left()), ([], []))

    def test_without_a_history_the_recording_is_kept_instead(self):
        self.cut_off(said())
        voice = self.engine(save_history=False)
        self.recover(voice)
        voice.stt.decode.assert_not_called()
        self.assertEqual([path.name for path in config.kept_recordings()], ["2026-12-24T10-00-00Z.wav"])
        self.notify.assert_called_once()

    def test_it_is_cleaned_like_any_other(self):
        self.cut_off(said(0.5, 0.2), rate=2 * RATE)  # made while audio.sample_rate was another
        voice = self.engine()
        voice.cleaner = mock.Mock(cleanup=mock.Mock(return_value=("Buy milk.", 0, 0)))
        voice.cfg.cleanup_enabled = True
        self.recover(voice)
        row = config.read_history()[-1]
        self.assertEqual((row["raw"], row["clean"], row["audio_s"]), ("buy milk", "Buy milk.", 0.25))

    def test_a_disk_that_was_full_for_a_while_leaves_no_gap(self):
        blocks = app.Capture()
        self.took(blocks, 0.1)
        saving = unfinished.Saving(blocks, RATE)
        self.addCleanup(saving.remove)
        saving.save()
        self.took(blocks, 0.2)
        sync = os.fsync
        with mock.patch.object(unfinished.os, "fsync", side_effect=OSError(28, "No space left on device")):
            saving.save()  # it may have written some of it
        self.took(blocks, 0.3)
        self.assertIs(unfinished.os.fsync, sync)
        saving.save()
        np.testing.assert_allclose(unfinished.read(saving.path), np.concatenate([said(level=n / 10) for n in (1, 2, 3)]), atol=1e-4)

    def test_the_file_is_as_the_swift_engine_writes_it(self):
        file = self.cut_off(np.array([[0], [1]], dtype=np.float32))
        self.assertEqual(file.read_bytes(), b"RIFF\x24\0\0\0WAVEfmt \x10\0\0\0\1\0\1\0\x80\x3e\0\0\0\x7d\0\0"
                         b"\2\0\x10\0data\0\0\0\0" b"\0\0\xff\x7f")  # engine/Tests/V2TStoreTests/StoreTests.swift

    @unittest.skipUnless(sys.platform == "darwin", "Time Machine is macOS's")
    def test_time_machine_leaves_it_out(self):
        file = self.cut_off(said())
        answer = subprocess.run(["tmutil", "isexcluded", file.parent], capture_output=True, text=True, check=True)
        self.assertIn("[Excluded]", answer.stdout)


if __name__ == "__main__":
    unittest.main()
