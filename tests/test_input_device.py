"""Unit tests for configurable microphone selection (`audio.device`)."""

from __future__ import annotations

import os
import tempfile
import unittest
from unittest import mock

from v2t import app, config


class InputDeviceConfigTests(unittest.TestCase):
    def test_audio_device_defaults_blank_and_roundtrips(self):
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(
            os.environ, {"V2T_HOME": directory, "V2T_CONFIG": f"{directory}/config.toml"}
        ):
            self.assertEqual(config.load().input_device, "")

            cfg = config.set_value("audio.device", "  BuiltInMicrophoneDevice  ")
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
        self.assertIsNone(app._match_coreaudio_device("Missing Mic", self.CA_DEVICES))
        self.assertIsNone(app._match_coreaudio_device("   ", self.CA_DEVICES))

    def test_portaudio_index_disambiguates_duplicate_names(self):
        first = app._match_coreaudio_device("USB-MIC-1", self.CA_DEVICES)
        second = app._match_coreaudio_device("USB-MIC-2", self.CA_DEVICES)
        self.assertEqual(
            app._portaudio_input_index(first, "USB-MIC-1", self.CA_DEVICES, self.PA_DEVICES),
            (1, "Desk Mic"),
        )
        self.assertEqual(
            app._portaudio_input_index(second, "USB-MIC-2", self.CA_DEVICES, self.PA_DEVICES),
            (3, "Desk Mic"),
        )

    def test_open_stream_uses_configured_device_and_falls_back_when_missing(self):
        voice = app.VoiceToText(config.Config(input_device="USB-MIC-2"))
        fake_stream = mock.MagicMock()
        with (
            mock.patch.object(app, "_coreaudio_input_devices", return_value=self.CA_DEVICES),
            mock.patch.object(app.sd, "query_devices", return_value=self.PA_DEVICES),
            mock.patch.object(app.sd, "InputStream", return_value=fake_stream) as input_stream,
        ):
            voice._open_stream(refresh=False)

        self.assertEqual(input_stream.call_args.kwargs["device"], 3)
        self.assertEqual(voice.input_device, "Desk Mic")
        self.assertEqual(voice.missing_input_notice, "")

        # When the pinned mic is unplugged, fall back to the default input and surface a notice.
        voice_missing = app.VoiceToText(config.Config(input_device="Gone Mic"))
        with (
            mock.patch.object(app, "_coreaudio_input_devices", return_value=self.CA_DEVICES),
            mock.patch.object(app.sd, "query_devices", return_value=self.PA_DEVICES),
            mock.patch.object(app, "_default_input_name", return_value="MacBook Pro Microphone"),
            mock.patch.object(app.sd, "InputStream", return_value=fake_stream) as input_stream,
        ):
            voice_missing._open_stream(refresh=False)

        self.assertNotIn("device", input_stream.call_args.kwargs)
        self.assertEqual(voice_missing.input_device, "MacBook Pro Microphone")
        self.assertIn("Gone Mic unavailable", voice_missing.missing_input_notice)

    def test_pinned_device_ignores_system_default_changes(self):
        voice = app.VoiceToText(config.Config(input_device="USB-MIC-1"))
        voice.devices_input_id = 109
        with (
            mock.patch.object(app, "_coreaudio_input_devices", return_value=self.CA_DEVICES),
            mock.patch.object(app, "_default_input_id", return_value=81),
        ):
            self.assertTrue(voice._devices_current())
            self.assertFalse(voice._input_changed())

    def test_reloading_input_device_applies_in_place_and_closes_parked_stream(self):
        voice = app.VoiceToText(config.Config(input_device=""))
        voice.reloadable = True
        voice.parked = True
        voice.devices_input_id = 81
        new_cfg = config.Config(input_device="USB-MIC-1")
        with (
            mock.patch.object(config, "load", return_value=new_cfg),
            mock.patch.object(voice, "_close_stream") as close_stream,
            mock.patch.object(voice, "_reload") as reload_proc,
            mock.patch.object(voice, "_set_state"),
        ):
            voice._apply_settings()

        reload_proc.assert_not_called()
        close_stream.assert_called_once()
        self.assertIsNone(voice.devices_input_id)
        self.assertEqual(voice.cfg.input_device, "USB-MIC-1")


if __name__ == "__main__":
    unittest.main()
