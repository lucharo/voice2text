"""Unit tests for configurable microphone selection (`audio.device`)."""

from __future__ import annotations

import os
import tempfile
import threading
import unittest
from unittest import mock

import numpy as np

from v2t import app, config, mic


class InputDeviceConfigTests(unittest.TestCase):
    def test_audio_device_defaults_blank_and_roundtrips(self):
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(
            os.environ, {"V2T_HOME": directory, "V2T_CONFIG": f"{directory}/config.toml"}
        ):
            self.assertEqual(config.load().input_device, "")

            cfg = config.set_value("audio.device", "BuiltInMicrophoneDevice")
            self.assertEqual(cfg.input_device, "BuiltInMicrophoneDevice")
            self.assertEqual(config.load().input_device, "BuiltInMicrophoneDevice")
            self.assertEqual(config.settings(cfg)["audio.device"], "BuiltInMicrophoneDevice")

            cfg = config.set_value("audio.device", "MacBook Pro Microphone")
            self.assertEqual(cfg.input_device, "MacBook Pro Microphone")

            cfg = config.set_value("audio.device", "")
            self.assertEqual(cfg.input_device, "")

    def test_audio_device_rejects_non_string_value(self):
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(
            os.environ, {"V2T_HOME": directory, "V2T_CONFIG": f"{directory}/config.toml"}
        ):
            config.write_config("[audio]\ndevice = 42\n")
            with self.assertRaises(SystemExit) as caught:
                config.load()
            self.assertIn("input_device must be a string", str(caught.exception))


class InputDeviceResolutionTests(unittest.TestCase):
    CA_DEVICES = [
        (81, "BuiltInMicrophoneDevice", "MacBook Pro Microphone"),
        (109, "USB-MIC-1", "Desk Mic"),
        (110, "USB-MIC-2", "Desk Mic"),
    ]
    PA_DEVICES = [
        {"name": "MacBook Pro Microphone", "max_input_channels": 1},
        {"name": "Desk Mic", "max_input_channels": 1},
        {"name": "Desk Mic", "max_input_channels": 0},  # output side ignored
        {"name": "Desk Mic", "max_input_channels": 1},
        {"name": "MacBook Pro Speakers", "max_input_channels": 0},
    ]

    def test_matches_exact_uid_and_case_insensitive_name(self):
        self.assertEqual(
            app._match_coreaudio_device("BuiltInMicrophoneDevice", self.CA_DEVICES),
            (81, "BuiltInMicrophoneDevice", "MacBook Pro Microphone"),
        )
        self.assertEqual(
            app._match_coreaudio_device("macbook pro microphone", self.CA_DEVICES),
            (81, "BuiltInMicrophoneDevice", "MacBook Pro Microphone"),
        )
        self.assertEqual(app._match_coreaudio_device("  Desk Mic ", self.CA_DEVICES), (109, "USB-MIC-1", "Desk Mic"))
        self.assertIsNone(app._match_coreaudio_device("Missing Mic", self.CA_DEVICES))
        self.assertIsNone(app._match_coreaudio_device("   ", self.CA_DEVICES))

    def test_portaudio_index_tells_microphones_with_one_name_apart(self):
        for uid, index in (("BuiltInMicrophoneDevice", 0), ("USB-MIC-1", 1), ("USB-MIC-2", 3)):
            chosen = app._match_coreaudio_device(uid, self.CA_DEVICES)
            self.assertEqual(app._portaudio_input_index(chosen, self.CA_DEVICES, self.PA_DEVICES), index)

    def test_a_portaudio_list_from_before_a_microphone_came_or_went_names_none(self):
        second = (110, "USB-MIC-2", "Desk Mic")
        # the other Desk Mic went since: PortAudio still lists both, and the first of them is gone
        self.assertIsNone(app._portaudio_input_index(second, [second], self.PA_DEVICES))
        # it was plugged in after PortAudio looked, so it is on neither list
        self.assertIsNone(app._portaudio_input_index(second, self.CA_DEVICES[:2], self.PA_DEVICES[:2]))

    def test_buffers_without_a_channel_are_no_microphone(self):
        def buffers(*channels):
            head = len(channels).to_bytes(4, "little") + bytes(4)
            return head + b"".join(n.to_bytes(4, "little") + bytes(12) for n in channels)

        self.assertEqual(
            [app._hears(data) for data in (None, b"", buffers(), buffers(0), buffers(2), buffers(0, 1))],
            [False, False, False, False, True, True],
        )


class ChosenMicrophoneTests(unittest.TestCase):
    """An engine whose `audio.device` is Desk Mic (109), beside the Mac's own microphone (81), the default."""

    BUILT_IN = (81, "BuiltInMicrophoneDevice", "MacBook Pro Microphone")
    DESK = (109, "USB-MIC-1", "Desk Mic")

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.connected = [self.BUILT_IN, self.DESK]
        self.default = self.BUILT_IN
        self.opened = []  # what each stream was opened on: a name, or None for the default input
        self.fails = lambda device: False
        self.listed = []  # PortAudio's list: as it was when it last looked
        self.clock = mock.Mock(return_value=100.0)
        for patch in (
            mock.patch.dict(os.environ, {"V2T_HOME": folder.name, "V2T_CONFIG": f"{folder.name}/config.toml"}),
            mock.patch.object(app, "_coreaudio_input_devices", lambda: list(self.connected)),
            mock.patch.object(app, "_default_input_id", lambda: self.default[0]),
            mock.patch.object(app, "_device_ids", lambda: [d[0] for d in self.connected]),
            mock.patch.object(app, "_device_name", lambda i: {d[0]: d[2] for d in self.connected}.get(i)),
            mock.patch.object(app, "_input_nominal_rate", return_value=48000.0),
            mock.patch.object(app, "_frontmost_app", return_value=(None, None)),
            mock.patch.object(app, "_notify"),
            mock.patch.object(app.subprocess, "run"),
            mock.patch.object(app.time, "perf_counter", self.clock),
            mock.patch.object(app.sd, "_terminate"),
            mock.patch.object(app.sd, "_initialize", self._look),
            mock.patch.object(app.sd, "query_devices", self._query),
            mock.patch.object(app.sd, "InputStream", self._open, create=True),
            mock.patch.object(app.unfinished, "Saving"),  # its thread can still write once the folder is going
            mock.patch.object(mic, "_usual_device_blocks"),  # asks and sets the Mac's own devices
            mock.patch.object(mic, "POLL_S", 60),  # what waits in PortAudio's buffer is read only when asked for
        ):
            patch.start()
            self.addCleanup(patch.stop)
        self.voice = app.VoiceToText(config.Config(input_device="USB-MIC-1", cleanup_enabled=False))
        self.addCleanup(self.voice.live_socket.close)
        self.addCleanup(self._close)
        lock = config.acquire_instance_lock()
        self.addCleanup(lock.close)

    def _close(self):
        self.voice.cancel_recording()
        self.voice._close_stream()
        self.assertTrue(self.voice._await_mic_closed(5))

    def _look(self):
        self.listed = [{"name": name, "max_input_channels": 1} for _id, _uid, name in self.connected]

    def _query(self, kind=None):
        return {"name": self.default[2]} if kind else self.listed

    def _open(self, device=None, **settings):
        name = None if device is None else self.listed[device]["name"]
        self.opened.append(name)
        if self.fails(name):
            raise RuntimeError("Invalid Property Value")
        return mock.Mock(active=True, read_available=0)

    def _unplug(self):
        self.connected.remove(self.DESK)

    def _speak(self, value, seconds=1.0):
        for _ in range(round(seconds * 100)):
            self.clock.return_value += 0.01
            self.voice.audio_callback(np.full((160, 1), value, dtype=np.float32), 160, None, None)

    def _check_after(self, seconds):
        self.clock.return_value += seconds
        self.voice._check_input()

    def test_it_is_opened_whatever_the_default_input_is(self):
        self.voice.start_recording()
        self.assertEqual((self.opened, self.voice.input_device), (["Desk Mic"], "Desk Mic"))
        self.assertNotIn("notice", config.read_status())

        # AirPods connect and become the default: nothing is read again, and the next one is the same
        self.default = (120, "AIRPODS", "AirPods")
        self.assertTrue(self.voice._devices_current())
        self.assertFalse(self.voice._reopen_needed())

    def test_another_of_its_name_plugged_in_since_is_not_mistaken_for_it(self):
        self.voice.start_recording(show=False)
        self.voice.cancel_recording()
        self.connected.insert(1, (130, "USB-MIC-0", "Desk Mic"))
        indexes = []
        with mock.patch.object(app.sd, "InputStream", lambda device, **_: indexes.append(device) or mock.Mock()):
            self.voice.start_recording(show=False)
        self.assertEqual(indexes, [1], "its place in the list PortAudio made before the other came")

    def test_missing_it_records_with_the_default_and_says_so_once(self):
        self._unplug()
        notices = []
        for _ in range(2):
            self.voice.start_recording()
            notices.append(config.read_status().get("notice"))
            self.voice.cancel_recording()
        self.assertEqual(self.opened, [None, None])
        self.assertEqual(notices, ["Microphone missing, using MacBook Pro Microphone", None])

        self.connected.append(self.DESK)  # back, and used at once; the next time it goes is told again
        self.voice.start_recording()
        self.voice.cancel_recording()
        self._unplug()
        self.voice.start_recording()
        self.assertEqual(self.opened[2:], ["Desk Mic", None])
        self.assertEqual(config.read_status().get("notice"), "Microphone missing, using MacBook Pro Microphone")

    def test_a_tap_that_shows_nothing_leaves_the_notice_to_the_first_one_that_does(self):
        self._unplug()
        self.voice.start_recording(show=False)
        self.voice.cancel_recording()
        self.voice.start_recording()
        self.assertEqual(config.read_status().get("notice"), "Microphone missing, using MacBook Pro Microphone")

    def test_one_that_does_not_open_leaves_the_default(self):
        self.fails = lambda device: device == "Desk Mic"
        self.voice.start_recording()
        self.assertEqual(self.opened, ["Desk Mic", None])
        self.assertTrue(self.voice.recording)
        self.assertEqual(self.voice.recording_input_id, 81)

    def test_one_that_never_opens_is_told_once(self):
        self.fails = lambda device: device == "Desk Mic"
        notices = []
        for _ in range(2):
            self.voice.start_recording()
            notices.append(config.read_status().get("notice"))
            self.voice.cancel_recording()
        self.assertEqual(notices, ["Microphone missing, using MacBook Pro Microphone", None])

    def test_one_that_comes_back_before_another_opens_goes_on_as_itself(self):
        self.voice.start_recording()
        self.voice.stream.stream.active = False
        self.fails = lambda device: True
        self._check_after(app.INPUT_CHECK_S)
        self.fails = lambda device: False
        self._check_after(app.INPUT_CHECK_S)
        self.assertNotIn("notice", config.read_status())
        self.assertIsNone(self.voice.frames.switched_to)

    def test_unplugged_mid_dictation_what_was_said_stays_and_the_rest_comes_from_another(self):
        self.voice.start_recording()
        self._speak(0.25)
        self._unplug()
        self.voice.stream.stream.active = False  # PortAudio ends a stream whose device is gone
        self._check_after(0.01)  # without waiting for the next look at the microphones
        self.assertEqual(config.read_status().get("notice"), "Switched to MacBook Pro Microphone")
        self._speak(0.5)
        self._check_after(app.INPUT_CHECK_S)
        self.voice.stop_recording()

        self.assertEqual(self.opened, ["Desk Mic", None], "one stream in its place, and no more")
        capture, _duration = self.voice.current_audio
        self.assertEqual([float(v) for v in np.unique(np.concatenate(capture))], [0.25, 0.5])
        self.assertEqual(sum(map(len, capture)), 32000)
        self.assertEqual((self.voice.input_device, capture.switched_to), ("Desk Mic", "MacBook Pro Microphone"))
        self.assertEqual(capture.meter.segments(16000), [(0, 32000, 16000)], "the gap is not a slow stretch")

    def test_unplugged_its_stream_can_go_on_in_silence_and_is_replaced_at_once(self):
        self.voice.start_recording()
        self._leave_in_the_buffer(0.25)
        self._unplug()
        self._speak(0.0, app.INPUT_CHECK_S)
        self.voice._check_input()
        self.assertEqual(self.opened, ["Desk Mic", None])
        self.assertEqual(config.read_status().get("notice"), "Switched to MacBook Pro Microphone")
        self.assertEqual(float(self.voice.frames[-1][0, 0]), 0.25)

    def test_one_still_heard_is_kept_while_macos_does_not_answer(self):
        self.voice.start_recording()
        with (mock.patch.object(app, "_device_ids", return_value=None), mock.patch.object(app, "_device_name", return_value=None),
              mock.patch.object(app, "_coreaudio_input_devices", return_value=[])):
            for default in (None, 81):
                with mock.patch.object(app, "_default_input_id", return_value=default):
                    self._speak(0.25, app.INPUT_CHECK_S)
                    self.voice._check_input()
        self.assertEqual((self.opened, self.voice.stream.active), (["Desk Mic"], True))
        self.assertIsNone(config.read_status().get("notice"))
        self._unplug()
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(self.opened, ["Desk Mic", None])

    def test_a_microphone_that_gives_no_sound_is_named_unless_there_is_more_to_say_of_it(self):
        self.voice.start_recording()

        def told(level, seconds):
            self._speak(level, seconds)
            self.voice._check_input()
            return config.read_status().get("notice")

        self.assertEqual(told(0.0, app.DEAD_INPUT_S), "No sound from Desk Mic")
        self._unplug()
        self.assertEqual(told(0.0, app.INPUT_CHECK_S), "Switched to MacBook Pro Microphone")
        self.assertEqual(told(0.0, app.NOTICE_S), "No sound from MacBook Pro Microphone")
        self.fails, self.voice.stream.stream.active = lambda device: True, False
        self.assertEqual(told(0.0, app.INPUT_CHECK_S), "No microphone, trying again")
        self.fails = lambda device: False
        self.assertEqual(told(0.0, app.INPUT_CHECK_S), "No sound from MacBook Pro Microphone")
        self.assertIsNone(told(0.25, app.INPUT_CHECK_S))

    def _leave_in_the_buffer(self, value):
        stream = self.voice.stream.stream

        def read(frames):
            stream.read_available = 0
            self.clock.return_value += 0.001
            return np.full((frames, 1), value, dtype=np.float32), False

        stream.configure_mock(read_available=160, read=read)

    def _lose_the_default(self, next_one=BUILT_IN, said=0.25):
        self.voice.cfg.input_device, self.default = "", self.DESK
        self.voice.start_recording()
        self._speak(said)
        self._unplug()
        self.default = next_one
        self._leave_in_the_buffer(0.25)  # heard before it went, so no sign that it follows
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(self.opened, [None], "it may still follow")
        self.assertIsNone(config.read_status().get("notice"), "nor is it known to have")
        self.assertIsNone(self.voice.frames.switched_to)

    def test_a_default_stream_that_goes_on_in_silence_is_replaced_after_a_while(self):
        self._lose_the_default()
        for _ in range(2):  # and the new one, still quiet as a Bluetooth headset's first moment is, is left alone
            self._speak(0.0, app.INPUT_FOLLOW_S)
            self.voice._check_input()
            self.assertEqual(self.opened, [None, None])
            self.assertEqual(config.read_status().get("notice"), "Switched to MacBook Pro Microphone")

    def test_the_first_sound_there_is_can_be_the_last_of_the_microphone_that_went(self):
        self._lose_the_default(said=0.0)
        self._speak(0.0, app.INPUT_FOLLOW_S)
        self.voice._check_input()
        self.assertEqual(self.opened, [None, None])
        self.assertIn(0.25, [float(block[0, 0]) for block in self.voice.frames])

    def test_a_default_stream_whose_read_hangs_as_its_microphone_goes_is_replaced_and_its_sound_kept(self):
        self.voice.cfg.input_device, self.default = "", self.DESK
        self.voice.start_recording()
        self._leave_in_the_buffer(0.25)
        stream, reading, go_on = self.voice.stream, threading.Event(), threading.Event()
        self.addCleanup(go_on.set)
        read = stream.stream.read
        stream.stream.read = lambda frames: (reading.set(), go_on.wait(5), read(frames))[-1]
        reader = threading.Thread(target=stream.drain)
        reader.start()
        self.assertTrue(reading.wait(5))
        self._unplug()
        self.default = self.BUILT_IN
        with mock.patch.object(mic, "READ_WAIT_S", 0.01):
            self._check_after(app.INPUT_CHECK_S)
        go_on.set()
        reader.join(5)
        self.voice._await_mic_closed(5)
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(self.opened, [None, None], "its last sound is no sign that it follows")
        self.assertIn(0.25, [float(block[0, 0]) for block in self.voice.frames])

    def test_sound_still_in_the_buffer_when_the_wait_is_over_says_it_followed(self):
        self._lose_the_default()
        self._leave_in_the_buffer(0.5)
        self._check_after(app.INPUT_FOLLOW_S)
        self.assertEqual(self.opened, [None])
        self.assertEqual(float(self.voice.frames[-1][0, 0]), 0.5)

    def test_what_a_stream_heard_before_it_ended_is_kept_and_another_opened_however_often_it_takes(self):
        self._lose_the_default()
        self._leave_in_the_buffer(0.5)
        self.voice.stream.stream.active = False
        self.fails = lambda device: True
        self._check_after(0.01)
        self.fails = lambda device: False
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual((self.opened, self.voice.stream.active), ([None] * 3, True))
        self.assertEqual(float(self.voice.frames[-1][0, 0]), 0.5)

    def test_a_default_stream_with_no_microphone_to_follow_to_says_so_after_a_while(self):
        self._lose_the_default(next_one=(None, None, None))
        self.fails = lambda device: True
        for _ in range(3):
            self._speak(0.0, app.INPUT_CHECK_S)
            self.voice._check_input()
        self.assertEqual(config.read_status().get("notice"), "No microphone, trying again")

    def test_a_default_stream_that_follows_macos_to_another_microphone_is_kept(self):
        self._lose_the_default()
        self._speak(0.5)
        self._check_after(app.INPUT_FOLLOW_S)
        self.assertEqual(self.opened, [None])
        self.assertEqual(config.read_status().get("notice"), "Switched to MacBook Pro Microphone")
        self.assertEqual(self.voice.frames.switched_to, "MacBook Pro Microphone")
        self.connected.remove(self.default)  # and the one it followed to goes as well, in silence
        self.default = self.DESK
        self._check_after(app.INPUT_CHECK_S)
        self._check_after(app.INPUT_FOLLOW_S)
        self.assertEqual(self.opened, [None, None])

    def test_a_default_stream_beside_a_chosen_microphone_that_does_not_open_is_named_for_what_it_follows(self):
        airpods = (120, "BT-1", "AirPods")
        self.fails = lambda device: device == "Desk Mic"
        self.voice.start_recording()
        for lost, next_one in ((self.BUILT_IN, airpods), (airpods, self.BUILT_IN)):
            self.connected.remove(lost)
            self.connected.append(next_one)
            self.default = next_one
            self._check_after(app.INPUT_CHECK_S)
            self._speak(0.5)
            self.voice._check_input()
            self.assertEqual(config.read_status().get("notice"), f"Switched to {next_one[2]}")
            self.assertEqual(self.voice.frames.switched_to, next_one[2])
        self.assertEqual(self.opened, ["Desk Mic", None])

    def test_a_stop_that_hangs_keeps_the_check_away_from_the_devices(self):
        self.voice.start_recording()
        self._speak(0.25)
        self._unplug()
        hangs = threading.Event()
        self.addCleanup(hangs.set)
        self.voice.stream.stream.stop = hangs.wait
        with mock.patch.object(app, "MIC_REOPEN_WAIT_S", 0):
            self._check_after(app.INPUT_CHECK_S)
        with mock.patch.object(app, "_coreaudio_input_devices", side_effect=AssertionError("held up")):
            self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(config.read_status().get("notice"), "No microphone, trying again")
        hangs.set()  # it ended after all
        self.assertTrue(self.voice._await_mic_closed(5))
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(self.opened, ["Desk Mic", None])

    def test_the_check_can_come_just_as_a_stop_begins_to_close_the_microphone(self):
        self.voice.start_recording()
        asked, start = [], threading.Thread.start

        def check_then_start(thread):
            asked.append(self.voice._await_mic_closed(0))
            start(thread)

        with mock.patch.object(app.threading.Thread, "start", check_then_start):
            self.voice._close_stream()
        self.assertEqual(asked, [True])

    def test_what_was_seen_of_a_dictation_that_is_over_leaves_the_next_one_alone(self):
        self.voice.start_recording()
        self.voice.stream.stream.active = False

        looks = []

        def look():
            looks.append(1)
            if len(looks) == 1:  # Esc and the key again, while the check asks for the devices
                self.voice.cancel_recording()
                self.voice.start_recording()
            return list(self.connected)

        with mock.patch.object(app, "_coreaudio_input_devices", look):
            self._check_after(app.INPUT_CHECK_S)
        self.assertEqual((self.opened, self.voice.stream.active), (["Desk Mic", "Desk Mic"], True))

    def test_the_only_microphone_goes_and_the_recording_waits_for_another(self):
        self.connected.remove(self.BUILT_IN)
        self.default = (None, None, None)
        self.voice.start_recording()
        self._unplug()
        self.fails = lambda device: True
        self._speak(0.0, app.INPUT_CHECK_S)
        self.voice._check_input()
        self.assertEqual(config.read_status().get("notice"), "No microphone, trying again")
        self.fails, self.default = lambda device: False, self.BUILT_IN
        self.connected.append(self.BUILT_IN)
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(config.read_status().get("notice"), "Switched to MacBook Pro Microphone")

    def test_with_nothing_to_open_yet_the_recording_waits_for_one(self):
        self.voice.start_recording()
        self._speak(0.25)
        self._unplug()
        self.voice.stream.stream.active = False
        self.fails = lambda device: True
        for seconds in (app.INPUT_CHECK_S, app.NOTICE_S + 1):  # and says so for as long as it takes
            self._check_after(seconds)
            self.assertEqual(config.read_status().get("notice"), "No microphone, trying again")
        self.assertTrue(self.voice.recording)
        self.assertIsNone(self.voice.frames.switched_to)
        self.fails = lambda device: False
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(config.read_status().get("notice"), "Switched to MacBook Pro Microphone")
        self._speak(0.5)
        self.voice.stop_recording()
        self.assertEqual(self.voice.current_audio[0].switched_to, "MacBook Pro Microphone")
        self.assertEqual(sum(map(len, self.voice.current_audio[0])), 32000)

    def test_a_stream_that_ends_beside_its_microphone_is_opened_again(self):
        self.voice.start_recording()
        self.voice.stream.stream.active = False
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(self.opened, ["Desk Mic", "Desk Mic"])
        self.assertNotIn("notice", config.read_status())

    def _start_by_wake_phrase(self):
        listener = mock.Mock()
        listener.name = "Studio Display Microphone"
        self.voice._record_from((listener, lambda block: block), show=True, resume=None)

    def test_a_dictation_the_wake_phrase_starts_opens_nothing_for_the_last_ones_lost_microphone(self):
        self.voice.start_recording()
        self._unplug()
        self.voice.stream.stream.active = False
        self._check_after(app.INPUT_CHECK_S)
        self.voice.cancel_recording()
        self.opened.clear()
        self._start_by_wake_phrase()
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual((self.opened, self.voice.input_device), ([], "Studio Display Microphone"))

    def test_a_dictation_the_wake_phrase_starts_says_nothing_of_the_missing_choice(self):
        self._unplug()
        self.voice.start_recording(show=False)  # a tap: its notice waits for a recording that shows
        self.voice.cancel_recording()
        self._start_by_wake_phrase()
        self.assertNotIn("notice", config.read_status())

    def test_another_choice_that_is_missing_too_is_told_again(self):
        self._unplug()
        self.voice.reloadable = True
        self.voice.start_recording()
        self.voice.cancel_recording()
        with mock.patch.object(config, "load", return_value=config.Config(input_device="AirPods", cleanup_enabled=False)):
            self.voice._apply_settings()
        self.voice.start_recording()
        self.assertEqual(config.read_status().get("notice"), "Microphone missing, using MacBook Pro Microphone")

    def test_a_default_stream_that_ends_after_its_microphone_went_is_replaced_at_once(self):
        self._lose_the_default()
        self.voice.stream.stream.active = False
        self._check_after(0.01)
        self.assertEqual(self.opened, [None, None])

    def test_one_that_ends_and_does_not_open_again_leaves_the_default(self):
        self.voice.start_recording()
        self.voice.stream.stream.active = False
        self.fails = lambda device: device == "Desk Mic"
        self._check_after(app.INPUT_CHECK_S)
        self.assertEqual(self.opened[-1], None)
        self.assertEqual(config.read_status().get("notice"), "Switched to MacBook Pro Microphone")
        self.assertEqual(self.voice.frames.switched_to, "MacBook Pro Microphone")

    def test_another_choice_applies_in_place_from_the_next_recording(self):
        self.voice.reloadable = True
        self.voice.start_recording(show=False)
        self.voice.cancel_recording()
        with (
            mock.patch.object(config, "load", return_value=config.Config(cleanup_enabled=False)),
            mock.patch.object(self.voice, "_reload") as restart,
        ):
            self.voice._apply_settings()
        self.voice.start_recording(show=False)
        restart.assert_not_called()
        self.assertEqual(self.opened, ["Desk Mic", None])


if __name__ == "__main__":
    unittest.main()
