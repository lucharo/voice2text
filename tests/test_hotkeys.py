"""Test chord matching without a global keyboard tap or real input."""

import os
import sys
import tempfile
import types
import unittest
from unittest import mock

from v2t import app, config
from v2t.hotkeys import KEY_CODES, MODIFIERS, PRESETS, parse_shortcut


class HotkeyConfigTests(unittest.TestCase):
    def test_presets_and_normalized_chords(self):
        for preset in PRESETS:
            self.assertEqual(parse_shortcut(preset), preset)
        for raw, name, keycode in [
            (" Cmd + U ", "cmd+u", 32),
            ("ctrl + m", "ctrl+m", 46),
            ("SHIFT+command+option+4", "alt+shift+cmd+4", 21),
            ("Control + F18", "ctrl+f18", 79),
            ("option+left", "alt+left", 123),
        ]:
            with self.subTest(raw=raw):
                parsed = parse_shortcut(raw)
                self.assertEqual((parsed.name, parsed.keycode), (name, keycode))

    def test_reject_bare_unknown_duplicate_and_reserved_shortcuts(self):
        for value in ("", "u", "shift+u", "ctrl++u", "cmd+cmd+u", "ctrl+Control+u", "hyper+u",
                      "cmd+esc", "cmd+v", "command + z", "option + control + v", {}, 2):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "invalid hotkey"):
                parse_shortcut(value)

    def test_config_roundtrip_and_rejection_leave_previous_binding_intact(self):
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(
            os.environ, {"V2T_HOME": directory, "V2T_CONFIG": f"{directory}/config.toml"}
        ):
            config.write_config('[hotkey]\nkey = "fn"\n')
            config.set_value("hotkey.key", " Command + U ")
            self.assertEqual(config.config_path().read_text(), '[hotkey]\nkey = "cmd+u"\n')
            self.assertEqual(config.load().hotkey, "cmd+u")
            with self.assertRaisesRegex(SystemExit, "reserved for paste"):
                config.set_value("hotkey.key", "cmd+v")
            self.assertEqual(config.load().hotkey, "cmd+u")
            config.write_config('[hotkey]\nkey = "Shift + Control + M"\n')
            self.assertEqual(config.load().hotkey, "ctrl+shift+m")


@unittest.skipUnless(sys.platform == "darwin", "Quartz and pynput's Darwin callback")
class QuartzShortcutTests(unittest.TestCase):
    def test_control_m_matches_raw_events_without_sending_keys_to_the_os(self):
        import Quartz

        shortcut = parse_shortcut("ctrl+m")
        received = []
        listener = app._listener(
            lambda key: received.append(("down", key.name)),
            lambda key: received.append(("up", key.name)),
            current_hotkey=lambda: shortcut,
        )
        for down, repeat in [(True, False), (True, True), (False, False)]:
            # Call the real pynput callback with real Quartz objects, without
            # creating a global event tap, posting events, or needing TCC grants.
            event = Quartz.CGEventCreateKeyboardEvent(None, 46, down)
            Quartz.CGEventSetFlags(event, Quartz.kCGEventFlagMaskControl)
            Quartz.CGEventSetIntegerValueField(event, Quartz.kCGKeyboardEventAutorepeat, int(repeat))
            kind = Quartz.kCGEventKeyDown if down else Quartz.kCGEventKeyUp
            self.assertIsNone(listener._handler(None, kind, event, None))
        self.assertEqual(received, [("down", "ctrl+m"), ("up", "ctrl+m")])


class ShortcutTapTests(unittest.TestCase):
    DOWN, UP, FLAGS = 10, 11, 12
    CMD, CTRL, SHIFT, ALT = (MODIFIERS[name] for name in ("cmd", "ctrl", "shift", "alt"))

    def setUp(self):
        class Listener:
            _MODIFIER_FLAGS = {}

            def __init__(self, **options):
                self.intercept = options["darwin_intercept"]

            def _handle_message(self, *_args):
                pass  # legacy pynput key handling is covered by test_smoke

        keyboard = types.SimpleNamespace(
            Listener=Listener, KeyCode=types.SimpleNamespace(from_vk=lambda value: value),
            Key=types.SimpleNamespace(esc=types.SimpleNamespace(value=types.SimpleNamespace(vk=53))),
        )
        self.hardware_down = False
        self.hardware_flags = 0
        self.counted = {self.UP: 7, self.FLAGS: 5}
        quartz = types.SimpleNamespace(
            kCGEventFlagMaskSecondaryFn=1 << 23,
            kCGEventFlagMaskAlternate=self.ALT, kCGEventFlagMaskCommand=self.CMD,
            kCGEventFlagMaskControl=self.CTRL, kCGEventFlagMaskShift=self.SHIFT,
            kCGEventKeyDown=self.DOWN, kCGEventKeyUp=self.UP, kCGEventFlagsChanged=self.FLAGS,
            kCGKeyboardEventKeycode=0, kCGKeyboardEventAutorepeat=2, kCGEventSourceUserData=3,
            kCGEventSourceStateHIDSystemState=1,
            CGEventSourceKeyState=lambda *_: self.hardware_down,
            CGEventSourceCounterForEventType=lambda _source, kind: self.counted[kind],
            CGEventSourceFlagsState=lambda *_: self.hardware_flags,
            CGEventGetIntegerValueField=lambda event, field: event[field],
            CGEventGetFlags=lambda event: event[1],
        )
        modules = mock.patch.dict(sys.modules, {"pynput": types.SimpleNamespace(keyboard=keyboard), "Quartz": quartz})
        self.addCleanup(modules.stop)
        modules.start()
        self.chord = parse_shortcut("cmd+u")
        self.events = []
        self.paused = False
        self.listener = app._listener(
            lambda key: self.events.append(("down", key.name)),
            lambda key: self.events.append(("up", key.name)),
            current_hotkey=lambda: self.chord, paused=lambda: self.paused,
        )

    def event(self, kind, keycode, flags=0, repeat=False, tag=0):
        event = (keycode, flags, repeat, tag)
        self.listener._handle_message(None, kind, event, None, False)
        return self.listener.intercept(kind, event) is None

    def test_captures_only_an_exact_fresh_press_and_its_matching_up(self):
        u = KEY_CODES["u"]
        self.assertFalse(self.event(self.DOWN, u))
        self.assertFalse(self.event(self.DOWN, u, self.CMD | self.SHIFT))
        self.assertFalse(self.event(self.DOWN, u, self.CMD, repeat=True))
        self.assertTrue(self.event(self.DOWN, u, self.CMD | (1 << 16)))  # Caps Lock is ignored
        self.assertTrue(self.event(self.DOWN, u, self.CMD, repeat=True))
        self.assertFalse(self.event(self.DOWN, KEY_CODES["a"], self.CMD))
        self.assertFalse(self.event(self.UP, KEY_CODES["a"], self.CMD))
        self.assertTrue(self.event(self.UP, u, self.CMD))
        self.assertEqual(self.events, [("down", "cmd+u"), ("up", "cmd+u")])

    def test_extra_system_flags_on_function_keys_do_not_prevent_matching(self):
        self.chord = parse_shortcut("ctrl+left")
        flags = self.CTRL | (1 << 21) | (1 << 23)  # numeric pad and Fn flags attached to arrows
        self.assertTrue(self.event(self.DOWN, KEY_CODES["left"], flags))
        self.assertTrue(self.event(self.UP, KEY_CODES["left"], flags))
        self.assertEqual(self.events, [("down", "ctrl+left"), ("up", "ctrl+left")])

    def test_alt_or_control_character_does_not_matter_and_modifier_up_ends_hold(self):
        self.chord = parse_shortcut("control + option + m")
        m = KEY_CODES["m"]
        self.assertTrue(self.event(self.DOWN, m, self.CTRL | self.ALT))
        self.assertFalse(self.event(self.FLAGS, 58, self.CTRL))  # Option up, Control still held
        self.assertEqual(self.events, [("down", "ctrl+alt+m"), ("up", "ctrl+alt+m")])
        self.assertTrue(self.event(self.DOWN, m, 0, repeat=True))
        self.assertTrue(self.event(self.UP, m))
        self.assertFalse(self.event(self.DOWN, m, 0))
        self.assertEqual(len(self.events), 2, "key up after modifier up does not release twice")

    def test_keeps_captured_release_balanced_after_changing_the_binding(self):
        u, m = KEY_CODES["u"], KEY_CODES["m"]
        self.assertTrue(self.event(self.DOWN, u, self.CMD))
        self.chord = parse_shortcut("ctrl+m")
        self.assertTrue(self.event(self.UP, u, self.CMD))
        self.assertFalse(self.event(self.DOWN, u, self.CMD))
        self.assertTrue(self.event(self.DOWN, m, self.CTRL))
        self.assertTrue(self.event(self.UP, m, self.CTRL))
        self.assertEqual(self.events, [("down", "cmd+u"), ("up", "cmd+u"), ("down", "ctrl+m"), ("up", "ctrl+m")])

    def test_a_disabled_tap_does_not_leave_a_stuck_shortcut(self):
        u = KEY_CODES["u"]
        self.assertTrue(self.event(self.DOWN, u, self.CMD))
        self.listener._handle_message(None, 0xFFFFFFFE, None, None, False)
        self.assertEqual(self.events, [("down", "cmd+u"), ("up", "cmd+u")])
        self.assertTrue(self.event(self.DOWN, u, self.CMD))
        self.assertTrue(self.event(self.UP, u, self.CMD))
        self.assertEqual(len(self.events), 4)

    def test_counts_the_releases_it_was_not_given(self):
        start = self.listener.unheard()
        for kind, keycode in ((self.FLAGS, 63), (self.DOWN, 0), (self.UP, 0)):
            if kind != self.DOWN:
                self.counted[kind] += 1
            self.event(kind, keycode)
        self.assertEqual(self.listener.unheard(), start, "given every one")
        self.event(self.UP, 0)  # another app posted it past the keyboard's count
        self.assertEqual(self.listener.unheard(), start)
        self.counted[self.FLAGS] += 1
        self.assertEqual(self.listener.unheard(), start + 1)
        self.counted[self.UP] += 1
        self.event(self.UP, 0)
        self.assertEqual(self.listener.unheard(), start + 1, "a key typed after it does not hide it")

    def test_a_listener_that_was_off_may_have_missed_a_release(self):
        start = self.listener.unheard()
        self.listener._handle_message(None, 0xFFFFFFFE, None, None, False)
        self.assertEqual(self.listener.unheard(), start + 1)

    def test_a_hotkey_is_up_only_when_its_flag_and_its_key_are(self):
        key = types.SimpleNamespace
        fn, right = key(vk=63), key(name="cmd_r", value=key(vk=54))
        for hotkey, down, flags, up in (
            (fn, True, 0, False), (fn, False, 1 << 23, False), (fn, False, self.CMD, True),
            (right, False, self.CMD, False),  # macOS never has a right-hand key as down
            (right, False, 1 << 23, True),
            (self.chord, True, self.CMD | self.SHIFT, False), (self.chord, False, self.CMD, True), (self.chord, True, 0, True),
        ):
            with self.subTest(hotkey=hotkey, down=down, flags=flags):
                self.hardware_down, self.hardware_flags = down, flags
                self.assertEqual(bool(app._hotkey_is_up(hotkey)), up)

    def test_v2t_paste_after_a_modifier_release_keeps_the_held_key_captured(self):
        self.chord = parse_shortcut("ctrl+v")
        v = KEY_CODES["v"]
        self.assertTrue(self.event(self.DOWN, v, self.CTRL))
        self.assertFalse(self.event(self.FLAGS, 59, 0))  # Control up while V is still held
        self.assertEqual(self.events, [("down", "ctrl+v"), ("up", "ctrl+v")])
        # v2t pastes: its own Cmd+V passes through and leaves the physical V alone
        self.assertFalse(self.event(self.DOWN, v, self.CMD, tag=app.V2T_EVENT_TAG))
        self.assertFalse(self.event(self.UP, v, self.CMD, tag=app.V2T_EVENT_TAG))
        self.assertTrue(self.event(self.DOWN, v, 0, repeat=True), "V's repeats never reach the app")
        self.assertTrue(self.event(self.UP, v))
        self.assertFalse(self.event(self.DOWN, v, 0))
        self.assertEqual(len(self.events), 2)

    def test_recording_a_shortcut_in_settings_lets_the_current_one_through(self):
        u = KEY_CODES["u"]
        self.paused = True
        self.assertFalse(self.event(self.DOWN, u, self.CMD), "the recorder gets cmd+u")
        self.assertFalse(self.event(self.UP, u, self.CMD))
        self.paused = False
        self.assertTrue(self.event(self.DOWN, u, self.CMD))
        self.paused = True  # opened mid-hold: the hold still ends normally
        self.assertTrue(self.event(self.DOWN, u, self.CMD, repeat=True))
        self.assertTrue(self.event(self.UP, u, self.CMD))
        self.assertEqual(self.events, [("down", "cmd+u"), ("up", "cmd+u")])


class HotkeyPauseFileTests(unittest.TestCase):
    def test_pause_needs_a_live_app_process(self):
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(os.environ, {"V2T_HOME": directory}):
            marker = config.run_dir() / app.HOTKEY_PAUSE_FILE
            self.assertFalse(app.hotkey_paused())
            marker.parent.mkdir(parents=True, exist_ok=True)
            marker.write_text(f"{os.getpid()}\n")
            self.assertTrue(app.hotkey_paused())
            marker.write_text("not a pid")
            self.assertFalse(app.hotkey_paused())
            marker.write_text("99999999")
            self.assertFalse(app.hotkey_paused(), "a stale file from an app that has quit")
            marker.write_text("0")
            self.assertFalse(app.hotkey_paused())


@unittest.skipUnless(sys.platform == "darwin", "Quartz")
class PasteTagTests(unittest.TestCase):
    def test_v2t_paste_events_carry_the_tag(self):
        import Quartz

        down, up = app._command_v_events()
        for event, is_down in ((down, True), (up, False)):
            self.assertEqual(Quartz.CGEventGetIntegerValueField(event, Quartz.kCGEventSourceUserData), app.V2T_EVENT_TAG)
            self.assertEqual(Quartz.CGEventGetIntegerValueField(event, Quartz.kCGKeyboardEventKeycode), 9)
            self.assertTrue(Quartz.CGEventGetFlags(event) & Quartz.kCGEventFlagMaskCommand)
            self.assertEqual(Quartz.CGEventGetType(event) == Quartz.kCGEventKeyDown, is_down)
