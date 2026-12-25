"""The push-to-talk engine: record on hotkey, transcribe, clean up, paste.

macOS-only at runtime (native pasteboard, System Events paste, global hotkey).
"""

from __future__ import annotations

import array
import bisect
import collections
import ctypes
import dataclasses
import faulthandler
import gc
import json
import math
import os
import queue
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

import numpy as np
import sounddevice as sd
from loguru import logger
from scipy.io import wavfile

from . import backends, config, mic, permissions, priority, unfinished, wake
from .config import Config
from .hotkeys import MODIFIERS, Shortcut, ShortcutPress, parse_shortcut
from .mic import PropertyAddress as _PropertyAddress
from .unfinished import pcm16


MIC_PANE = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
FN_VK = 0x3F  # kVK_Function: the Fn / Globe key, bottom-left on Apple keyboards
GLOBE_KEY_FIX = (
    "System Settings → Keyboard → Press 🌐 key to → Do Nothing "
    "(the setting only takes effect from that pane, or after logging out and in; "
    "`defaults write com.apple.HIToolbox AppleFnUsageType -int 0` alone does not apply)"
)
LOUD_RMS = 0.01  # a 100 ms frame above this holds speech-level sound (full scale 1)
LEVEL_INTERVAL_S = 0.02  # the pill's waveform: at most one input level per 20 ms
# How long a cancelled dictation stays recoverable (pill, menu, Cmd+Z) before the
# audio is dropped: Gmail's default undo-send window, inside Material Design's
# 4-10 s snackbar range.
UNDO_WINDOW_S = 5.0
Z_VK = 6  # kVK_ANSI_Z
# Stamped in kCGEventSourceUserData on the keys v2t posts itself (the paste), so the
# shortcut capture tells them from the keyboard's: "v2t\0" as an integer
V2T_EVENT_TAG = 0x76327400
# Written by the menu app, holding its process id, while Settings records a new
# shortcut: the hotkey then starts nothing, so the keys reach the recorder
HOTKEY_PAUSE_FILE = "hotkey-paused"
# PortAudio's stop can deadlock inside CoreAudio on macOS 26 (PortAudio#1174, open
# as of 19.7: Pa_StopStream holds the AudioUnit lock while the HAL IO thread holds
# its own and asks for the AudioUnit one). So the microphone stops on its own thread,
# never on the hotkey listener's (2026-10-07: the listener froze inside
# FinishStoppingStream, Fn and Esc died with it, and quitting the app left the mic
# held). A healthy stop took 105 ms at the median and 110 ms at most over 20 cycles
# on the built-in mic (2026-10-07); one still running after MIC_STUCK_S, thirty times
# that, is the deadlock, and the engine restarts itself once idle to free the mic.
MIC_STUCK_S = 3.0
# How long a new press waits for the last stop before declining to open the mic.
MIC_REOPEN_WAIT_S = 0.3
# macOS turns off an event tap whose callback runs too long (kCGEventTapDisabledByTimeout)
# and never turns it back on by itself; pynput 1.8.1 does not either, so every key after
# that, Fn included, was lost until v2t restarted: a hands-free dictation could not be
# stopped (2026-11-02). Opening the microphone ran inside the callback (a Bluetooth input
# can take seconds to start). Keys (Esc's cancel and the hold timer too) now go to the
# hotkey thread in order, and a turned-off tap is
# turned back on (proved with a 2.5 s callback on macOS 26: off for good without the
# re-enable, keys back at once with it). A handler slower than this is logged.
SLOW_KEY_S = 0.25
# A listener found off this many checks in a row (4 a second) does not come back by itself: in two
# months of logs 33 of 36 were back within 2 checks, and the others stayed off until v2t was reopened.
HOTKEY_OFF_CHECKS = 20
HOTKEY_OFF = (
    "macOS lets no key through to v2t. Quit v2t and open it again; if that does not help, turn it off and on "
    "under System Settings, Privacy & Security, Accessibility."
)
# How often a hotkey that is held is looked at, in case macOS never tells of its release: it does not for a key that
# came up while the listener was off, and once kept it back with the listener on (a GitHub Mac, 24 Dec 2026). The
# recording then ran on with nobody holding the key.
HELD_CHECK_S = 0.25
# and how long a key macOS has counted may take to reach the listener
HELD_SETTLE_S = 0.03
# How long an Esc on the tap waits for the lifecycle lock before queueing its cancel:
# more than a paste holds it (0.31 s in the log while the restore below ran inside it).
ESC_LOCK_WAIT_S = 0.5
# How long the dictated text stays on the clipboard after the synthetic Cmd+V before the
# user's own clipboard comes back. The target app reads the clipboard only when it handles
# the keystroke; v2t used to restore after a fixed 0.3 s, and an app slower than that pasted
# the restored clipboard instead of the dictation (#276). v2t's own paste took up to 1.69 s
# in the maintainer's log (285 pastes to 2026-12-09), so a busy Mac stalls that long. The
# restore runs on its own thread, so this wait holds up nothing; it is skipped when anything
# else writes the clipboard first, and a next paste brings the clipboard back at once.
CLIPBOARD_RESTORE_S = 2.0
SOUND_PANE = "x-apple.systempreferences:com.apple.Sound-Settings.extension"
# How a changed config.toml reaches a running engine on SIGHUP (_apply_settings). These
# replace one model each; every other setting but the capture rate is read where it is
# used (each dictation, each key event, each status write), so a new value just applies.
SPEECH_SETTINGS = ("backend", "stt_model")
CLEANUP_SETTINGS = ("cleanup_enabled", "cleanup_engine", "cleanup_model", "ollama_url")
PREVIEW_SETTINGS = ("preview", "preview_language")
# The microphone opens at this rate (held audio is resampled only when the stream
# delivered at another one, #241), so a new rate restarts the engine as every change
# did before.
RESTART_SETTINGS = ("sample_rate",)
# A cleanup slower than 5 s plus one second per 200 characters has stalled. Qwen3.5-2B
# usually cleans 600 to 1,200 characters a second (the 0.8B default is faster); 11 of 1,217 MLX cleanups in the
# maintainer's history crossed this mark, the 28.1 s one for 2,177 characters on
# 2026-11-08 among them, which a fresh process cleaned again in 1.7 s.
CLEANUP_STALL_BASE_S = 5.0
CLEANUP_STALL_CHARS_PER_S = 200.0
# A stream can deliver frames at another rate than it was opened at, labelled as the
# rate asked for: a Bluetooth microphone switched off mid-dictation moved macOS to the
# built-in one, and the open stream went on at its 48 kHz while v2t counted 16 kHz, so
# two minutes of speech came out as four words (#241). The real rate is measured from
# when blocks arrive, grouped into wall-clock buckets of RATE_BUCKET_S (50 ms) inside
# each continuous stretch (pauses over RATE_GAP_S start a new stretch). Bucketing keeps
# the total frames over total wall time regardless of callback block size — CoreAudio on
# the built-in MacBook Pro microphone delivers 15 frames every 0.9375 ms, which an older
# fixed 2 ms burst cutoff discarded entirely so only jitter-delayed blocks (>= 2 ms,
# <= 7,500 Hz) survived and real 16 kHz speech was misread as 8 kHz and upsampled 2x into
# half-speed word salad. Inside each bucket normal jitter and its immediate catch-up
# cancel out; buckets dominated by a stall wait or a catch-up burst right after a stall
# or pause (blocks arriving faster than 4x the highest real rate) are excluded, then a
# 5-bucket rolling median removes residual impulses while keeping step edges sharp. A
# non-expected run must last at least RATE_MIN_RUN_S across RATE_MIN_BUCKETS steady
# buckets and RATE_MIN_BLOCKS blocks, snapped to the rate asked for within RATE_TOLERANCE
# or the nearest standard CoreAudio rate; a switch with no pause is placed at the block
# maximising cumulative frame separation between the two rates (RateMeter.segments).
RATE_BUCKET_S = 0.05
RATE_MIN_RUN_S = 0.25
RATE_MIN_BUCKETS = 4
RATE_MIN_BLOCKS = 10
RATE_TOLERANCE = 0.2
RATE_GAP_S = 0.5
# A recording saved as it goes on is judged a stretch at a time, with this much before the stretch and after it.
RATE_NEAR_S = 3.0
RATE_HOLD_S = 0.5
STANDARD_RATES = (8000, 11025, 16000, 22050, 24000, 32000, 44100, 48000)
# How often a shown recording looks for the default input changing under it, and how
# long the pill then names the new one.
INPUT_CHECK_S = 0.5
NOTICE_S = 4.0
# A recording quieter than this throughout came from a microphone that gives nothing (a working one hears its
# room), and after how long of that the pill says so. A Bluetooth headset takes up to 2 s to give its first sound.
DEAD_PEAK = 1e-4
DEAD_INPUT_S = 3.0
# How long a stream whose microphone went may take to follow macOS to another before
# v2t opens one itself. The one seen to follow took about a second (#241).
INPUT_FOLLOW_S = 1.5
NO_INPUT_NOTICE = "No microphone, trying again"


# The helper process _prime_stt starts: it loads Core ML's speech model (argv[1] is
# transcription.model) and, when argv[2] names a language, Nemotron's preview models (Core ML
# on the Neural Engine too), then exits, leaving Core ML's cache prepared for the engine's own
# loads. A preview that fails here is only logged: the engine loads it as before. The shorter
# windows get a helper each, once the model is in use (_add_short_window).
STT_PRIMER = """\
import sys
from v2t import backends
backends.make_stt("parakeet-coreml", sys.argv[1])
if sys.argv[2]:
    try:
        from v2t import nemotron
        nemotron.NemotronStream(language=sys.argv[2])
    except Exception as error:
        print(f"The helper did not prepare Nemotron's preview: {error}", file=sys.stderr)
"""


def cleanup_stall_s(text: str) -> float:
    """Seconds after which a cleanup of `text` counts as stalled."""
    return CLEANUP_STALL_BASE_S + len(text) / CLEANUP_STALL_CHARS_PER_S


def _resolve_hotkey(name: str):
    from pynput import keyboard

    keys = {
        "fn": keyboard.KeyCode.from_vk(FN_VK),
        "cmd_r": keyboard.Key.cmd_r,
        "cmd_l": keyboard.Key.cmd_l,
        "alt_r": keyboard.Key.alt_r,
        "alt_l": keyboard.Key.alt_l,
        "ctrl_r": keyboard.Key.ctrl_r,
        "ctrl_l": keyboard.Key.ctrl_l,
    }
    try:
        shortcut = parse_shortcut(name)
    except ValueError as error:
        raise SystemExit(str(error)) from None
    return keys[shortcut] if isinstance(shortcut, str) else shortcut


def _hotkey_is_up(hotkey) -> bool:
    """Whether macOS has the hotkey as let go. It never shows a right-hand Command, Option or Control as a key that is
    down, only as its flag. A key another app posts can make it forget a hotkey that is still held, so alone this
    proves nothing (_release_if_missed)."""
    import Quartz

    source = Quartz.kCGEventSourceStateHIDSystemState
    flags = Quartz.CGEventSourceFlagsState(source)
    if isinstance(hotkey, Shortcut):
        return flags & hotkey.modifiers != hotkey.modifiers or not Quartz.CGEventSourceKeyState(source, hotkey.keycode)
    flag = MODIFIERS.get(getattr(hotkey, "name", "").partition("_")[0], Quartz.kCGEventFlagMaskSecondaryFn)
    return not flags & flag and not Quartz.CGEventSourceKeyState(source, getattr(hotkey, "value", hotkey).vk)


def hotkey_paused() -> bool:
    """Whether the menu app is recording a new shortcut (HOTKEY_PAUSE_FILE names a live app)."""
    try:
        pid = int((config.run_dir() / HOTKEY_PAUSE_FILE).read_text().strip())
        if pid <= 0:
            return False
        os.kill(pid, 0)
    except (OSError, ValueError):
        return False  # no file, or the app that wrote it has gone
    return True


def _command_v_events() -> tuple:
    """The Cmd+V down and up v2t posts to paste, tagged as its own (V2T_EVENT_TAG)."""
    import Quartz

    events = Quartz.CGEventCreateKeyboardEvent(None, 9, True), Quartz.CGEventCreateKeyboardEvent(None, 9, False)
    for event in events:
        Quartz.CGEventSetFlags(event, Quartz.kCGEventFlagMaskCommand)
        Quartz.CGEventSetIntegerValueField(event, Quartz.kCGEventSourceUserData, V2T_EVENT_TAG)
    return events


def _listener(
    on_press, on_release, suppress_escape=None, undo_shortcut=None, *, current_hotkey=None, paused=None
):
    """pynput's global listener, taught the Fn key and modifier-plus-key chords.

    Fn arrives as a flags-changed event but pynput has no flag on record for
    it. Chords use raw key codes and flags before pynput translates the event
    into a (possibly layout- or modifier-dependent) character.
    """
    from pynput import keyboard
    from Quartz import kCGEventFlagMaskSecondaryFn

    import Quartz

    # the event types macOS sends as it turns a tap off (CGEventTypes.h: 0xFFFFFFFE, 0xFFFFFFFF)
    by_timeout = getattr(Quartz, "kCGEventTapDisabledByTimeout", 0xFFFFFFFE)
    turned_off = (by_timeout, getattr(Quartz, "kCGEventTapDisabledByUserInput", 0xFFFFFFFF))
    press = ShortcutPress()
    captured_event = False
    releases = (Quartz.kCGEventFlagsChanged, Quartz.kCGEventKeyUp)

    def send_release(flags: int, *, key_down: bool = True) -> None:
        if shortcut := press.release(flags, key_down=key_down):
            on_release(shortcut)

    def recover_shortcut() -> None:
        if (keycode := press.captured_key) is not None:
            # A disabled tap may miss either half of a release. Reconcile with
            # the hardware state before taking more input, lest a hold get stuck.
            source = Quartz.kCGEventSourceStateHIDSystemState
            flags = Quartz.CGEventSourceFlagsState(source)
            send_release(flags, key_down=Quartz.CGEventSourceKeyState(source, keycode))

    def capture(event_type, event) -> bool:
        if current_hotkey is None:
            return False
        binding = current_hotkey()
        shortcut = binding if isinstance(binding, Shortcut) else None
        if shortcut is None and press.captured_key is None:
            return False
        if event_type == Quartz.kCGEventFlagsChanged:
            send_release(Quartz.CGEventGetFlags(event))
            return False  # modifier keys and other chords still reach the front app
        if event_type not in (Quartz.kCGEventKeyDown, Quartz.kCGEventKeyUp):
            return False
        if Quartz.CGEventGetIntegerValueField(event, Quartz.kCGEventSourceUserData) == V2T_EVENT_TAG:
            return False  # v2t's own paste: the held key stays captured until its real release
        keycode = Quartz.CGEventGetIntegerValueField(event, Quartz.kCGKeyboardEventKeycode)
        flags = Quartz.CGEventGetFlags(event)
        if event_type == Quartz.kCGEventKeyUp:
            if keycode != press.captured_key:
                return False
            send_release(flags, key_down=False)
            return True
        repeat = bool(Quartz.CGEventGetIntegerValueField(event, Quartz.kCGKeyboardEventAutorepeat))
        if not repeat and keycode == press.captured_key:
            send_release(flags, key_down=False)  # a fresh down means we missed the last up
        fresh = not repeat and press.captured_key is None
        if fresh and shortcut is not None and keycode == shortcut.keycode and paused is not None and paused():
            return False  # Settings is recording a shortcut: the key goes to it
        if not press.key_down(shortcut, keycode, flags, repeat):
            return False
        if not repeat:
            on_press(shortcut)
        return True

    class Listener(keyboard.Listener):
        _MODIFIER_FLAGS = {
            **keyboard.Listener._MODIFIER_FLAGS,
            keyboard.KeyCode.from_vk(FN_VK): kCGEventFlagMaskSecondaryFn,
        }
        _v2t_tap = None
        _heard = 0

        def releases(self) -> tuple[int, int]:
            """How many key-ups and modifier changes macOS has had from the keyboard since it started, and how many
            this listener was given since it did."""
            source = Quartz.kCGEventSourceStateHIDSystemState
            return sum(Quartz.CGEventSourceCounterForEventType(source, kind) for kind in releases), self._heard

        def _create_event_tap(self):
            priority.set_thread_qos(priority.QOS_USER_INTERACTIVE)
            self._v2t_tap = super()._create_event_tap()
            return self._v2t_tap

        def _handle_message(self, proxy, event_type, event, refcon, *rest):
            nonlocal captured_event
            captured_event = False
            if event_type in turned_off:
                # macOS sends this once, as it turns the tap off: turn it straight back on
                recover_shortcut()
                if self._v2t_tap is not None:
                    Quartz.CGEventTapEnable(self._v2t_tap, True)
                reason = "a slow key handler" if event_type == by_timeout else "user input"
                logger.warning(f"macOS turned the hotkey listener off ({reason}); turned it back on")
                return
            t0 = time.perf_counter()
            self._heard += event_type in releases
            captured_event = capture(event_type, event)
            if not captured_event:
                super()._handle_message(proxy, event_type, event, refcon, *rest)
            took = time.perf_counter() - t0
            if took > SLOW_KEY_S:
                logger.warning(f"A key event took {took:.2f}s to handle; macOS may turn the hotkey listener off")

        def ensure_enabled(self) -> bool:
            """Turn the tap back on if it is off; False when it was off."""
            tap = self._v2t_tap
            if tap is None or Quartz.CGEventTapIsEnabled(tap):
                return True
            recover_shortcut()
            Quartz.CGEventTapEnable(tap, True)
            return False

    options = {}
    if suppress_escape is not None or current_hotkey is not None:
        from Quartz import (
            CGEventGetFlags,
            CGEventGetIntegerValueField,
            kCGEventFlagMaskAlternate,
            kCGEventFlagMaskCommand,
            kCGEventFlagMaskControl,
            kCGEventFlagMaskShift,
            kCGEventKeyUp,
            kCGKeyboardEventKeycode,
        )

        others = kCGEventFlagMaskShift | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate

        def intercept(_event_type, event):
            if _event_type in turned_off:
                return event
            # pynput 1.8.1 calls on_press/on_release BEFORE darwin_intercept
            # (_util/darwin.py:290). Swallow the chosen chord, Esc handled by
            # dictation, and Cmd+Z while a cancelled dictation can be recovered.
            if captured_event:
                return None
            keycode = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode)
            released = _event_type == kCGEventKeyUp
            if keycode == keyboard.Key.esc.value.vk and suppress_escape is not None and suppress_escape(released):
                return None
            if keycode == Z_VK and undo_shortcut is not None:
                flags = CGEventGetFlags(event)
                plain_command = flags & kCGEventFlagMaskCommand and not flags & others
                if (plain_command or released) and undo_shortcut(released):
                    return None
            return event

        options["darwin_intercept"] = intercept
    return Listener(on_press=on_press, on_release=on_release, **options)


def globe_key_warning() -> str:
    """Why a tap of Fn may still do something else, or '' when the key is free.

    System Settings → Keyboard → "Press 🌐 key to" opens the emoji picker or
    switches input source on a tap unless it is "Do Nothing"
    (AppleFnUsageType 0, which is not written until the setting is changed).
    """
    try:
        result = subprocess.run(
            ["defaults", "read", "com.apple.HIToolbox", "AppleFnUsageType"],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:  # no `defaults`: not macOS, nothing to warn about
        return ""
    if result.returncode == 0 and result.stdout.strip() == "0":
        return ""
    return (
        'System Settings → Keyboard → "Press 🌐 key to" is not "Do Nothing", so a tap '
        f"of Fn may also open the emoji picker or switch input source. Fix: {GLOBE_KEY_FIX}"
    )


def audio_levels(audio: np.ndarray, sample_rate: int) -> dict:
    """Level facts about one recording, for its history row and the input warning.

    `loud_frac` is the share of 100 ms frames inside a run of three or more
    whose RMS is above LOUD_RMS: speech, not a click or the pop of a Bluetooth
    link opening. A dictation into a working microphone sits well above 0.1; a
    dead Bluetooth or virtual input gives about 0.
    """
    x = np.asarray(audio, dtype=np.float32).reshape(-1)
    if x.size == 0:
        return {"rms": 0.0, "peak": 0.0, "zero_frac": 1.0, "loud_frac": 0.0}
    frame = max(1, sample_rate // 10)
    frames = x[: x.size // frame * frame].reshape(-1, frame)
    loud = 0.0
    if len(frames):
        above = np.sqrt((frames**2).mean(axis=1)) > LOUD_RMS
        in_run = np.zeros(len(above), dtype=bool)
        edges = np.flatnonzero(np.diff(np.concatenate(([0], above.astype(int), [0]))))
        for start, stop in zip(edges[::2], edges[1::2]):  # each run of loud frames
            if stop - start >= 3:
                in_run[start:stop] = True
        loud = float(in_run.mean())
    return {
        "rms": round(float(np.sqrt((x**2).mean())), 5),
        "peak": round(float(np.abs(x).max()), 4),
        "zero_frac": round(float((x == 0).mean()), 4),
        "loud_frac": round(loud, 4),
    }


def level_warning(levels: dict, audio_s: float, device: str | None) -> str:
    """Why this recording probably did not carry the speech, or ''."""
    if audio_s < 1.0 or levels["peak"] < DEAD_PEAK or levels["loud_frac"] >= 0.02:
        return ""
    where = f" from {device}" if device else ""
    return (
        f"Near-silent audio{where}: speech-level sound in "
        f"{levels['loud_frac']:.0%} of {audio_s:.0f}s (peak {levels['peak']:.2f}). "
        "Check System Settings → Sound → Input."
    )


_core_audio = None


def _core_audio_get():
    """CoreAudio's AudioObjectGetPropertyData, loaded once; None off macOS."""
    global _core_audio
    if _core_audio is None:
        try:
            library = ctypes.CDLL("/System/Library/Frameworks/CoreAudio.framework/CoreAudio")
            get = library.AudioObjectGetPropertyData
        except (OSError, AttributeError):  # not macOS
            return None
        get.argtypes = [
            ctypes.c_uint32,
            ctypes.POINTER(_PropertyAddress),
            ctypes.c_uint32,
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_uint32),
            ctypes.c_void_p,
        ]
        get.restype = ctypes.c_int32
        _core_audio = get
    return _core_audio


def _default_input_id() -> int | None:
    """CoreAudio's default input device right now, read live (PortAudio's own view
    is the snapshot taken at its last init); None when it cannot be read.
    A few milliseconds, against a PortAudio re-init and a cold open."""
    get = _core_audio_get()
    if get is None:
        return None
    try:
        # kAudioHardwarePropertyDefaultInputDevice on kAudioObjectSystemObject (1)
        address = _PropertyAddress(
            int.from_bytes(b"dIn ", "big"), int.from_bytes(b"glob", "big"), 0
        )
        device, size = ctypes.c_uint32(0), ctypes.c_uint32(4)
        status = get(1, ctypes.byref(address), 0, None, ctypes.byref(size), ctypes.byref(device))
    except (OSError, ctypes.ArgumentError):
        return None
    return device.value if status == 0 and device.value else None


def _audio_property(device: int, selector: bytes, value: ctypes._SimpleCData) -> bool:
    """Read one CoreAudio property of `device` (global scope) into `value`; False when it
    cannot be read (not macOS, the device gone)."""
    get = _core_audio_get()
    if get is None:
        return False
    address = _PropertyAddress(int.from_bytes(selector, "big"), int.from_bytes(b"glob", "big"), 0)
    size = ctypes.c_uint32(ctypes.sizeof(value))
    try:
        status = get(device, ctypes.byref(address), 0, None, ctypes.byref(size), ctypes.byref(value))
    except (OSError, ctypes.ArgumentError):
        return False
    return status == 0


def _input_nominal_rate(device: int | None) -> float | None:
    """The rate `device` runs at now (kAudioDevicePropertyNominalSampleRate), read live:
    another app (a call) can change it under a stream v2t keeps open."""
    rate = ctypes.c_double(0)
    if device is None or not _audio_property(device, b"nsrt", rate) or rate.value <= 0:
        return None
    return rate.value


def _cfstring_value(pointer: ctypes.c_void_p) -> str | None:
    """Decode and release a CFStringRef owned by the caller."""
    if not pointer.value:
        return None
    try:
        foundation = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        foundation.CFStringGetCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
        foundation.CFStringGetCString.restype = ctypes.c_bool
        foundation.CFRelease.argtypes = [ctypes.c_void_p]
        text = ctypes.create_string_buffer(512)
        try:
            ok = foundation.CFStringGetCString(pointer, text, len(text), 0x08000100)  # UTF-8
        finally:
            foundation.CFRelease(pointer)
    except (OSError, AttributeError):
        return None
    if not ok:
        return None
    return text.value.decode("utf-8", "replace") or None


def _device_name(device: int | None) -> str | None:
    """CoreAudio's name for `device`, read live (PortAudio's list is a snapshot, which
    still names a microphone that has gone away)."""
    name = ctypes.c_void_p(0)  # a CFStringRef the caller owns
    if device is None or not _audio_property(device, b"lnam", name):
        return None
    return _cfstring_value(name)


def _device_uid(device: int | None) -> str | None:
    """CoreAudio's stable UID for `device`, read live."""
    uid = ctypes.c_void_p(0)  # a CFStringRef the caller owns
    if device is None or not _audio_property(device, b"uid ", uid):
        return None
    return _cfstring_value(uid)


def _audio_data(object_id: int, selector: bytes, scope: bytes) -> bytes | None:
    """One CoreAudio property of any size; None when it cannot be read."""
    get = _core_audio_get()
    if get is None:
        return None
    address = _PropertyAddress(int.from_bytes(selector, "big"), int.from_bytes(scope, "big"), 0)
    size = ctypes.c_uint32(0)
    try:
        measure = ctypes.CDLL("/System/Library/Frameworks/CoreAudio.framework/CoreAudio").AudioObjectGetPropertyDataSize
        measure.argtypes = [
            ctypes.c_uint32,
            ctypes.POINTER(_PropertyAddress),
            ctypes.c_uint32,
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_uint32),
        ]
        measure.restype = ctypes.c_int32
        if measure(object_id, ctypes.byref(address), 0, None, ctypes.byref(size)) != 0:
            return None
        data = ctypes.create_string_buffer(size.value)
        if get(object_id, ctypes.byref(address), 0, None, ctypes.byref(size), data) != 0:
            return None
    except (OSError, AttributeError, ctypes.ArgumentError):
        return None
    return data.raw[: size.value]


def _hears(buffers: bytes | None) -> bool:
    """Whether an AudioBufferList has a channel: a UInt32 count, 4 bytes of padding, then 16 bytes for each buffer,
    its channels first."""
    return any(int.from_bytes(buffers[at : at + 4], "little") for at in range(8, len(buffers or b""), 16))


def _device_ids() -> list[int] | None:
    """CoreAudio's IDs of all the devices connected now; None when they cannot be read."""
    ids = _audio_data(1, b"dev#", b"glob")  # kAudioHardwarePropertyDevices of kAudioObjectSystemObject
    return None if ids is None else [int.from_bytes(ids[at : at + 4], "little") for at in range(0, len(ids), 4)]


def _coreaudio_input_devices() -> list[tuple[int, str, str]]:
    """The microphones connected now, as `(device_id, uid, name)` in the system's order. About 1 ms."""
    devices = []
    for device in _device_ids() or []:
        if _hears(_audio_data(device, b"slay", b"inpt")):  # kAudioDevicePropertyStreamConfiguration, input side
            uid, name = _device_uid(device) or "", _device_name(device) or ""
            if uid or name:
                devices.append((device, uid, name))
    return devices


def _match_coreaudio_device(
    configured: str, devices: list[tuple[int, str, str]]
) -> tuple[int, str, str] | None:
    """Find `configured` (exact UID, else case-insensitive name) among CoreAudio input devices."""
    wanted = configured.strip()
    if not wanted:
        return None
    for entry in devices:
        if entry[1] and entry[1] == wanted:
            return entry
    folded = wanted.casefold()
    for entry in devices:
        if entry[2] and entry[2].casefold() == folded:
            return entry
    return None


def _portaudio_input_index(
    chosen: tuple[int, str, str], devices: list[tuple[int, str, str]], pa_devices: list[dict]
) -> int | None:
    """Where PortAudio lists `chosen`, one of the CoreAudio `devices` there were when it made its list. PortAudio knows
    names only, so of several microphones with one name it is the one at the same place among them."""
    same_name = [device for device in devices if device[2] == chosen[2]]
    indexes = [i for i, d in enumerate(pa_devices) if d["max_input_channels"] > 0 and d["name"] == chosen[2]]
    if chosen not in same_name or len(indexes) != len(same_name):
        return None  # its list is out of date
    return indexes[same_name.index(chosen)]


class RateMeter:
    """When each block of a recording arrived and how many frames it held, so the rate
    the stream really delivered at can be measured (#241). `prefilled` frames came
    before any timed block (an Undo's, from a recording not measured)."""

    def __init__(self, prefilled: int = 0):
        self.times = array.array("d")
        self.counts = array.array("q")
        self.prefilled = prefilled

    def add(self, at: float, frames: int) -> None:
        self.times.append(at)
        self.counts.append(frames)

    def copy(self) -> RateMeter:
        meter = RateMeter(self.prefilled)
        meter.times.extend(self.times)
        meter.counts.extend(self.counts)
        return meter

    @property
    def frames(self) -> int:
        return self.prefilled + sum(self.counts)

    def segments(self, expected: int) -> list[tuple[int, int, int]]:
        """(start, end, rate) runs covering every frame: the rate each stretch really
        came at. Frames that cannot be judged (too few blocks, untimed) take the rate of
        the stretch before them, or of the first that can be judged, or `expected`."""
        n = len(self.counts)
        offsets = [self.prefilled]
        for frames in self.counts:
            offsets.append(offsets[-1] + frames)
        total = offsets[-1]
        if n < 2:
            return [(0, total, expected)] if total else []

        gaps = [0.0] + [self.times[i] - self.times[i - 1] for i in range(1, n)]
        # A block arriving faster than 4x the highest real rate is a buffered burst
        # draining after a callback stall, not real-time capture.
        burst_rate = 4.0 * max(expected, max(STANDARD_RATES))

        # Split into continuous stretches separated by pauses (> RATE_GAP_S) or clock steps.
        stretches: list[tuple[int, int, bool]] = []
        start, after_pause = 0, False
        for i in range(1, n):
            if not 0.0 <= gaps[i] <= RATE_GAP_S:
                stretches.append((start, i, after_pause))
                start = i
                after_pause = gaps[i] > RATE_GAP_S
        stretches.append((start, n, after_pause))

        stretch_runs: list[list[tuple[int, int, int | None]]] = []
        for s_lo, s_hi, s_after_pause in stretches:
            # Group timed blocks (s_lo + 1 .. s_hi - 1) into >= RATE_BUCKET_S wall-clock buckets:
            # [blk_lo, blk_hi, frames, dt, burst_frames, max_gap]
            buckets: list[list] = []
            b_lo = s_lo + 1
            b_frames, b_dt, b_burst, b_max_gap = 0, 0.0, 0, 0.0
            for i in range(s_lo + 1, s_hi):
                frames = self.counts[i]
                gap = gaps[i]
                b_frames += frames
                b_dt += gap
                if gap > b_max_gap:
                    b_max_gap = gap
                if gap <= 0.0 or frames / gap > burst_rate:
                    b_burst += frames
                if b_dt >= RATE_BUCKET_S:
                    buckets.append([b_lo, i + 1, b_frames, b_dt, b_burst, b_max_gap])
                    b_lo = i + 1
                    b_frames, b_dt, b_burst, b_max_gap = 0, 0.0, 0, 0.0
            if b_lo < s_hi:
                if buckets:
                    buckets[-1][1] = s_hi
                    buckets[-1][2] += b_frames
                    buckets[-1][3] += b_dt
                    buckets[-1][4] += b_burst
                    buckets[-1][5] = max(buckets[-1][5], b_max_gap)
                elif b_dt > 0.0:
                    buckets.append([b_lo, s_hi, b_frames, b_dt, b_burst, b_max_gap])

            def usual_gap(blk_lo: int, blk_hi: int, s_lo=s_lo, s_hi=s_hi) -> float:
                """The usual block gap around blocks blk_lo..blk_hi-1: the larger of the
                median gaps in the RATE_GAP_S before and after them. Judged locally, not
                over the whole stretch: after a switch with no pause from a headset's
                64 ms blocks to the built-in microphone's 0.94 ms ones, the small blocks
                outnumber the large and a stretch-wide median made every headset bucket
                look like a stall (#314). The larger side, so a catch-up burst's
                near-zero gaps on one side of a stall do not hide it."""
                start, end = self.times[blk_lo - 1], self.times[blk_hi - 1]
                before = bisect.bisect_left(self.times, start - RATE_GAP_S, s_lo + 1, blk_lo)
                after = bisect.bisect_right(self.times, end + RATE_GAP_S, blk_hi, s_hi)
                sides = (
                    [gaps[i] for i in range(before, blk_lo) if gaps[i] > 0.0],
                    [gaps[i] for i in range(blk_hi, after) if gaps[i] > 0.0],
                )
                medians = [statistics.median(side) for side in sides if side]
                if medians:
                    return max(medians)
                # nothing around it (a stretch of one bucket): the stretch's own median
                own = [gaps[i] for i in range(s_lo + 1, s_hi) if gaps[i] > 0.0]
                return statistics.median(own) if own else 0.0

            # A stall wait: a gap of at least one bucket and > 3x the usual block gap.
            # Only buckets with such a long gap need the (slower) local look.
            stall_wait = [
                b[5] >= RATE_BUCKET_S and b[5] > 3 * usual_gap(b[0], b[1]) for b in buckets
            ]

            # Exclude empty buckets, buckets containing a stall wait, and catch-up burst
            # buckets right after a pause or stall gap.
            steady_idx: list[int] = []
            for idx, b in enumerate(buckets):
                if b[2] <= 0:
                    continue
                after_stall = (idx == 0 and s_after_pause) or (idx > 0 and stall_wait[idx - 1])
                is_stall_burst = after_stall and b[4] * 2 >= b[2]
                if not stall_wait[idx] and not is_stall_burst:
                    steady_idx.append(idx)

            steady_blocks = sum(buckets[idx][1] - buckets[idx][0] for idx in steady_idx)
            steady_dt = sum(buckets[idx][3] for idx in steady_idx)
            if (
                len(steady_idx) < RATE_MIN_BUCKETS
                or steady_blocks < RATE_MIN_BLOCKS
                or steady_dt < RATE_MIN_RUN_S
            ):
                stretch_runs.append([(s_lo, s_hi, None)])
                continue

            s_rates = [buckets[idx][2] / buckets[idx][3] for idx in steady_idx]
            ns = len(steady_idx)
            width = min(5, ns)
            half = width // 2
            smooth = [
                statistics.median(s_rates[lo_w : lo_w + width])
                for pos in range(ns)
                for lo_w in (max(0, min(pos - half, ns - width)),)
            ]
            snapped = [_snap_rate(r, expected) for r in smooth]

            # Group consecutive steady buckets at the same (or close non-expected) rate:
            # neighbours such as 44.1 and 48 kHz do not alternate within a second.
            groups: list[list] = []
            for pos, rate in enumerate(snapped):
                if groups and (
                    groups[-1][2] == rate
                    or (
                        expected not in (groups[-1][2], rate)
                        and abs(math.log(groups[-1][2] / rate)) < math.log(1 + RATE_TOLERANCE)
                    )
                ):
                    groups[-1][1] = pos + 1
                else:
                    groups.append([pos, pos + 1, rate])

            judged: list[list] = []
            for p_lo, p_hi, _rate in groups:
                g_indices = steady_idx[p_lo:p_hi]
                g_dt = sum(buckets[j][3] for j in g_indices)
                g_blocks = sum(buckets[j][1] - buckets[j][0] for j in g_indices)
                g_rate: int | None = _snap_rate(statistics.median(s_rates[p_lo:p_hi]), expected)
                if g_rate != expected:
                    if (
                        (p_hi - p_lo) < RATE_MIN_BUCKETS
                        or g_dt < RATE_MIN_RUN_S
                        or g_blocks < RATE_MIN_BLOCKS
                    ):
                        g_rate = None
                elif (p_hi - p_lo) < 2 and g_dt < RATE_MIN_RUN_S / 2:
                    g_rate = None
                judged.append([p_lo, p_hi, g_rate])

            first_known = next((g[2] for g in judged if g[2] is not None), None)
            if first_known is None:
                stretch_runs.append([(s_lo, s_hi, None)])
                continue
            cur = first_known
            merged: list[list] = []
            for p_lo, p_hi, g_rate in judged:
                cur = g_rate if g_rate is not None else cur
                if merged and merged[-1][2] == cur:
                    merged[-1][1] = p_hi
                else:
                    merged.append([p_lo, p_hi, cur])

            # Place each transition between two rates at the block that best separates
            # cumulative frames from the geometric midpoint rate.
            blk_runs: list[tuple[int, int, int | None]] = []
            cut = s_lo
            for idx, (p_lo, p_hi, rate) in enumerate(merged):
                if idx + 1 < len(merged):
                    nxt_rate = merged[idx + 1][2]
                    b_left = steady_idx[max(p_lo, p_hi - 2)]
                    b_right = steady_idx[min(merged[idx + 1][1] - 1, p_hi + 1)]
                    lo_blk = buckets[b_left][0]
                    hi_blk = buckets[b_right][1]
                    mid = math.sqrt(rate * nxt_rate)
                    sign = 1.0 if nxt_rate > rate else -1.0
                    prefix, best_val, best_blk = 0.0, 0.0, lo_blk
                    for blk in range(lo_blk, hi_blk):
                        prefix += sign * (self.counts[blk] - mid * gaps[blk])
                        if prefix < best_val:
                            best_val = prefix
                            best_blk = blk + 1
                    next_cut = max(cut, best_blk)
                else:
                    next_cut = s_hi
                if next_cut > cut:
                    blk_runs.append((cut, next_cut, rate))
                    cut = next_cut
            stretch_runs.append(blk_runs)

        known = next(
            (rate for runs in stretch_runs for _a, _b, rate in runs if rate is not None),
            expected,
        )
        runs: list[tuple[int, int, int]] = []
        if self.prefilled:
            runs.append((0, self.prefilled, expected))
        for stretch in stretch_runs:
            for b_lo, b_hi, rate in stretch:
                known = rate if rate is not None else known
                lo, hi = offsets[b_lo], offsets[b_hi]
                if hi <= lo:
                    continue
                if runs and runs[-1][2] == known:
                    runs[-1] = (runs[-1][0], hi, known)
                else:
                    runs.append((lo, hi, known))
        return runs


def _snap_rate(measured: float, expected: int) -> int:
    """The rate a stream measured at `measured` frames a second runs at: `expected`
    within RATE_TOLERANCE, else the nearest of it and the standard rates."""
    if measured <= 0:
        return expected
    if abs(measured / expected - 1) <= RATE_TOLERANCE:
        return expected
    return min((expected, *STANDARD_RATES), key=lambda rate: abs(math.log(measured / rate)))


def resample_runs(audio: np.ndarray, runs: list[tuple[int, int, int]], rate: int) -> np.ndarray:
    """`audio` (frames along the first axis) brought to `rate`, each run from its own."""
    from scipy.signal import resample_poly

    x = np.asarray(audio, dtype=np.float32).reshape(-1)
    pieces = []
    for start, end, source in runs:
        piece = x[start:end]
        if source != rate and piece.size:
            common = math.gcd(rate, source)
            piece = resample_poly(piece, rate // common, source // common).astype(np.float32)
        pieces.append(piece)
    return np.concatenate(pieces).reshape(-1, 1) if pieces else x.reshape(-1, 1)


class Capture(list):
    """A recording's blocks as the audio callback appends them, with when each came
    (`meter`) and the input macOS moved it to mid-way, if it did (`switched_to`)."""

    def __init__(self, blocks=()):
        super().__init__(blocks)
        meter = getattr(blocks, "meter", None)
        self.meter = meter.copy() if meter is not None else RateMeter(sum(len(b) for b in self))
        self.switched_to: str | None = getattr(blocks, "switched_to", None)
        # whether the microphone gave any: kept through Undo's copy, and looked for in audio from elsewhere
        self.has_sound = getattr(blocks, "has_sound", None)
        if self.has_sound is None:
            self.has_sound = any(np.abs(block).max(initial=0) >= DEAD_PEAK for block in self)
        # the wake phrase this recording opens with (v2t/wake.py), taken off its text; kept through Undo's copy
        self.wake_phrase: str | None = getattr(blocks, "wake_phrase", None)
        # how it started (hold | latched | wake), set as it stops: its history row says so whatever starts next
        self.trigger: str | None = getattr(blocks, "trigger", None)
        self.saving: unfinished.Saving | None = None  # once it shows; Undo's copy is saved anew
        self.untimed = len(self) - len(self.meter.counts)  # blocks from before the meter's first

    def since(self, start: int, expected: int, is_over: bool) -> tuple[np.ndarray, int]:
        """The audio from block `start` on, at unfinished.RATE, and how many blocks there are with it. Each stretch is
        taken at the rate it came at (`expected`, unless the microphone changed). Until it is over, the last blocks
        wait for the next time: what follows them says at which rate they came."""
        there = end = min(len(self), self.untimed + len(self.meter.counts))  # a block is added before its time
        if not is_over and there > self.untimed:
            end = self.untimed + bisect.bisect_right(self.meter.times, self.meter.times[-1] - RATE_HOLD_S)
        if end <= start:
            return np.empty((0, 1), dtype=np.float32), start
        audio = np.concatenate(self[start:end], axis=0)
        first = max(start - self.untimed, 0)  # of the timed ones
        near = bisect.bisect_left(self.meter.times, self.meter.times[first] - RATE_NEAR_S) if end > self.untimed else first
        meter = RateMeter(sum(len(block) for block in self[start : self.untimed]))
        meter.times, meter.counts = (kept[near : there - self.untimed] for kept in (self.meter.times, self.meter.counts))
        known = sum(self.meter.counts[near:first])
        runs = [
            (max(lo - known, 0), min(hi - known, len(audio)), came)
            for lo, hi, came in meter.segments(expected)
            if lo - known < len(audio) and hi > known
        ]
        if all(came == unfinished.RATE for _lo, _hi, came in runs):
            return audio, end
        return resample_runs(audio, runs, unfinished.RATE), end


def _default_input_name() -> str | None:
    """The input device a recording started now would use."""
    try:
        return str(sd.query_devices(kind="input")["name"])
    except Exception:
        return None


def _notify(title: str, text: str) -> None:
    """A macOS notification, best effort (Notification Center may be muted)."""

    def quote(value: str) -> str:
        return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'

    try:
        subprocess.run(
            [
                "osascript",
                "-e",
                f"display notification {quote(text)} with title {quote(title)}",
            ],
            capture_output=True,
            check=False,
        )
    except OSError:  # no osascript: not macOS
        pass


# What clipboard managers go by (nspasteboard.org): text that is only passing through, which they
# do not keep, and a password, which its app kept off the user's other devices.
PASSING_THROUGH = "org.nspasteboard.TransientType"
CONCEALED = "org.nspasteboard.ConcealedType"
THIS_MAC_ONLY = 1  # NSPasteboardContentsCurrentHostOnly: no Universal Clipboard


def _pasteboard_items(saved: list) -> list:
    """NSPasteboardItems holding each saved item's types and data."""
    from AppKit import NSPasteboardItem

    items = []
    for values in saved:
        item = NSPasteboardItem.alloc().init()
        for kind, data in values:
            item.setData_forType_(data, kind)
        items.append(item)
    return items


def _tail(text: str, limit: int = 80) -> str:
    """The last `limit` characters of a partial transcript, cut on a word."""
    flat = " ".join(text.split())
    if len(flat) <= limit:
        return flat
    return flat[-limit:].split(" ", 1)[-1]


def check_and_request_permissions() -> bool:
    """Fail early with the exact macOS permission panes that still need a grant.

    Returns True when Microphone access was granted just now. CoreAudio was
    already initialised in this process before the grant landed, so the caller
    must re-exec before the microphone can actually be opened (issue #7).
    """
    logger.info("Checking permissions...")
    states = permissions.statuses()
    newly_granted = False
    if states["microphone"] == "not-requested":
        logger.info("Requesting Microphone permission...")
        newly_granted = permissions.request_microphone()
        states["microphone"] = "granted" if newly_granted else "denied"
    checks = [
        ("Microphone", states["microphone"] == "granted", "Privacy_Microphone"),
        (
            "Accessibility",
            states["accessibility"] == "granted",
            "Privacy_Accessibility",
        ),
    ]
    missing = [(name, pane) for name, granted, pane in checks if not granted]
    if missing:
        names = " + ".join(name for name, _pane in missing)
        message = f"Grant {names} to the launching app, restart that app, then start v2t again."
        config.write_last_error(message)
        logger.error(message)
        security = "x-apple.systempreferences:com.apple.preference.security"
        for _name, pane in missing:
            subprocess.run(["open", f"{security}?{pane}"], check=False)
        raise SystemExit(1)
    logger.success("Permissions OK")
    return newly_granted


def _frontmost_app() -> tuple[str | None, str | None]:
    """`(localizedName, bundleIdentifier)` of the frontmost macOS app, or `(None, None)`.

    Read at dictation start so per-app processing mode (#233) knows whether the user
    is dictating into a terminal, editor, agent, browser or chat window.
    """
    if sys.platform != "darwin":
        return None, None
    try:
        import AppKit

        front = AppKit.NSWorkspace.sharedWorkspace().frontmostApplication()
        if front is None:
            return None, None
        name = front.localizedName()
        bundle = front.bundleIdentifier()
        return (str(name) if name else None, str(bundle) if bundle else None)
    except Exception:
        return None, None


class LiveTranscription:
    """A recording being transcribed while it is still going (issue #12).

    Made on the hotkey thread when recording starts and queued like a finished
    recording; the processing thread, which owns the model, feeds `frames` (the
    very list the audio callback appends to) into the streaming recogniser
    until the hotkey thread calls `finish` or `cancel`.
    """

    def __init__(
        self,
        frames: list[np.ndarray],
        target_app: tuple[str | None, str | None] | None = None,
    ):
        self.frames = frames
        self.target_app = target_app
        self.fed = 0  # frames already handed to the feeder
        self.done = threading.Event()
        self.cancelled = False
        self.duration = 0.0
        self.stopped_at = 0.0

    def finish(self, duration: float) -> None:
        self.duration = duration
        self.stopped_at = time.perf_counter()
        self.done.set()

    def cancel(self) -> None:
        self.cancelled = True
        self.done.set()


class EarlyCleanup:
    """The settled sentences of a recording cleaned while it is still going, so after
    Stop only the rest is cleaned (the iPhone's #165). Runs on the processing thread,
    which owns the cleanup model, between pieces."""

    def __init__(self):
        self.stream = backends.CleanupStream()
        self.parts: list[str] = []  # each segment's cleaned text, in order
        self.stats: dict = {}  # the cleaner's last_stats, summed over the segments
        self.seconds = 0.0  # cleanup time spent while recording

    def clean(self, cleaner, pieces: list[str], mode: str) -> None:
        """Clean the next settled segment, if one is ready."""
        segment = self.stream.next(pieces)
        if segment is None:
            return
        cleaned, _ttft, seconds = cleaner.cleanup(segment, mode)
        self.seconds += seconds
        self.parts.append(cleaned or segment)
        stats = getattr(cleaner, "last_stats", None)
        for key, n in (stats if isinstance(stats, dict) else {}).items():
            self.stats[key] = self.stats.get(key, 0) + n


class VoiceToText:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.stt_model = cfg.stt_model or backends.STT[cfg.backend].default_model
        self.stt = None  # loaded in run()
        self.preview = None  # nemotron.NemotronStream with preview = "nemotron", loaded in run()
        self.cleaner = None  # loaded in run() if cleanup is enabled
        self.recording = False
        self.processing = False
        self.reload_requested = threading.Event()  # SIGHUP: a setting changed
        self.restart_requested = threading.Event()  # SIGUSR2: Restart v2t, a fresh process
        self.reloading = False  # claimed by _begin_reload: applying settings or restarting
        # False when launched with flags that override config.toml: a reload
        # would reapply them, so the menu must not promise a change applies.
        self.reloadable = True
        self.cancel_requested = False
        self.escape_consumed = False
        self.delivered = False
        self.current_audio = None
        self.cancelled_audio = None  # one recoverable clip, held in memory only
        self.cancelled_job = None
        self.undo_requested = threading.Event()
        self.warm_stt_requested = threading.Event()
        self.undo_timer = None  # running while a cancelled dictation is recoverable
        self.undo_key_down = False  # a Cmd+Z press taken for undo, until its key-up
        self.frames: list[np.ndarray] = []
        self.live: LiveTranscription | None = None  # streaming recording in flight
        self.stream = None
        self.frames_lock = threading.Lock()  # the audio callback's append vs. a stop
        self.mic_closer: threading.Thread | None = None  # the last stop, on its thread
        self.mic_closed_at = 0.0
        self.record_start = 0.0
        self.was_playing = False
        self._warned_mic = False
        self.jobs = queue.Queue()
        self.lifecycle_lock = threading.RLock()
        self.status_lock = threading.Lock()
        # Every status change and the live input level also go to the menu
        # app's pill as datagrams; nobody listening (a terminal run) is normal.
        self.live_socket = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.live_socket.setblocking(False)
        self.level_peak = 0.0  # loudest block since the last level sent
        self.level_sent_at = 0.0
        self.shutdown_watcher = None
        self.shutdown_read_fd = None
        self.shutdown_write_fd = None
        self.instance_lock = None
        self._engine_activity = None
        self.stopping = False
        self.finalizing_recording = False
        self.startup_complete = False
        # The cleanup model is still loading after the hotkey went live (#212): set by
        # warmup, cleared by _load_deferred_cleanup once it is ready.
        self.cleanup_pending = False
        # The speech model is still loading after the hotkey went live (#244): a helper
        # process prepares Core ML's encoder meanwhile (stt_primer); set by warmup, cleared
        # by _load_deferred_stt once the model is ready.
        self.stt_pending = False
        self.stt_primer: subprocess.Popen | None = None
        self.short_windows = None  # adds Core ML's shorter windows once the model is in use (coreml.ShortWindows)
        self.stop_exit = False  # _handle_signal raised SystemExit to stop (not a load error)
        self.cleanup_failed = ""  # why that load failed: dictations in hand are kept, not pasted
        self.state = self.error = ""  # the last ones published by _set_state
        self.status_unwritten = False  # the last write of it failed
        self.latched = False  # hands-free recording after a double-tap
        self.trigger = "hold"  # hold | latched | wake: how the current recording started
        self.cut_off: list[Path] = []  # recordings a crash left unfinished, still to be turned into text
        self.failed = False  # it stops for an error, not because it was asked to
        self.job_frames = None  # the recording being transcribed: its Capture says how it started, once it stopped
        # Listens for the wake phrase while idle (v2t/wake.py), when wake.enabled; its state for the menu:
        # "listening", or "unavailable" when this Mac has no microphone of its own
        self.wake: wake.Listener | None = None
        self.wake_state = ""
        self.wake_reopen = False  # its stream closed for a PortAudio re-init: open it again once idle
        self.wake_retired: list[wake.Listener] = []  # replaced listeners whose streams may still be stopping
        self.wake_generation = 0  # counts recordings: a piece heard before one is never acted on after it
        # The newest piece the listener heard, waiting for the model thread: one slot, apart from the job queue, so
        # a pile of room speech never builds up, never holds up a settings change, and only what was said last counts
        self.wake_candidate: wake.Heard | None = None
        self.wake_candidate_lock = threading.Lock()
        self.wake_meter: wake.SilenceMeter | None = None  # ends a dictation the phrase started
        self.from_listener = False  # the recording takes the wake listener's blocks, none from a stream of its own
        self.input_device: str | None = None  # device the current recording uses
        self.open_phases: tuple[float, float, float] | None = None  # last open: devices, open, start
        self.devices_input_id: int | None = None  # target CoreAudio input at PortAudio's last init
        self.listed_inputs: list[tuple[int, str, str]] = []  # CoreAudio's microphones then, as PortAudio lists them
        self.missing_input_notice = ""  # said when the next recording shows: the chosen microphone is not there
        self.missing_input_told = False  # once is enough until it has been back
        self.input_lost_at: float | None = None  # the recording's microphone went, and no sound has come since
        self.input_heard_at = 0.0  # when sound came after that
        self.stream_follows = False  # opened on the default input: macOS may move it to another when that goes
        # After a tap the stream stays open, taking no frames, until a second tap could
        # no longer come (DOUBLE_TAP_S), so a double tap opens the microphone once.
        self.parked = False
        self.park_seq = 0
        # #241: the last recording came at another rate than the stream was opened at, so
        # the next one opens afresh (re-reading the devices), never on a kept stream
        self.rate_mismatch_seen = False
        self.input_rate: float | None = None  # the input's nominal rate at the last open
        self.recording_input_id: int | None = None  # the input the recording is on now
        self.default_seen_id: int | None = None  # the default input _check_input last saw
        self.input_checked_at = 0.0
        self.notice = ""  # said on the pill until notice_until: the input changed
        self.notice_until = 0.0
        self.partial = ""  # the recording's live words, resent with a notice's status
        self.rate_info: dict = {}  # the rate check's history fields for the job in hand
        self.kept_audio: Path | None = None  # kept WAV in run/recordings/ for the job in hand
        self.kept_audio_ts: str | None = None  # UTC ISO timestamp shared with its history row
        self.park_timer: threading.Timer | None = None
        self.warning = ""  # about the last dictation, shown until the next one
        self.hotkey_off_checks = 0  # in a row that found the hotkey listener off
        self.shown = False  # the recording is past the hold threshold and visible
        self.chorded = False  # the hotkey was part of a shortcut, not a dictation
        self.hold_timer: threading.Timer | None = None
        self.press_at = 0.0
        self.last_tap_at = 0.0
        # (kind, key, when): key events from the event tap, handled in order on the
        # hotkey thread, so opening the microphone never blocks the tap (SLOW_KEY_S)
        self.key_events: queue.Queue = queue.Queue()
        self.press_seq = 0  # numbers hotkey presses, so a hold timer knows its own
        self.hotkey_pending = 0  # hotkey events queued or being handled (an Esc counts them)
        self.paused_presses: set = set()  # preset presses dropped while Settings recorded a shortcut
        self.starting = False  # start_recording is opening the microphone (Undo's too)
        self.models_loading = False  # the deferred speech model load holds lifecycle_lock
        self.presses_pending = 0  # of those, hotkey presses (each may open the microphone)
        self.last_press_queued_at = 0.0  # when the last hotkey press was queued
        # queued keys that will cancel the hotkey press before them as a shortcut (Cmd+F
        # with Command as the hotkey): an Esc after them is the app's, not the dictation's
        self.chords_pending = 0
        self.queued_presses = 0  # hotkey presses queued so far: numbers each one
        self.hotkey_held_queued = False  # the last hotkey event queued was a press
        self.releases = lambda: (0, 0)  # the listener's, once it runs
        self.unheard_at_press = 0  # how many of the first it was not given as the hotkey went down
        self.found_missed = 0  # how often in a row _release_if_missed has found the held hotkey's release missed
        self.chords_for: dict[int, int] = {}  # queued press number -> chords waiting to cancel it
        # what the queued hotkey events will leave, worked out as they are queued (on_release's
        # rules), so a key typed right after a queued double tap is not taken for a shortcut
        self.pred_latched = False
        self.pred_last_tap = 0.0
        self.chorded_presses: set[int] = set()  # presses whose release is not a tap (shortcut, Esc)
        self.chord_presses: collections.deque = collections.deque()  # each queued chord's press
        self.pending_lock = threading.Lock()
        # Esc's choice on the tap and the paste decision, each a few instructions long
        # under this lock, so one always sees the other (never held while waiting)
        self.paste_gate = threading.Lock()
        # Held while a paste reads and writes the clipboard and while a restore runs, so a
        # paste never saves a clipboard a restore is about to change.
        self.restore_lock = threading.RLock()
        self.pending_restore = None  # (timer, restore) for the clipboard a paste replaced
        self.esc_waiting = 0  # Esc cancels queued in key_events, not yet handled
        self.hotkey_thread: threading.Thread | None = None
        self.vocabulary: list[str] = []  # from dictionary.txt; refreshed per dictation
        self.replacements: list[tuple[str, str]] = []
        self.dictionary_mtime = -1.0
        self.target_app: tuple[str | None, str | None] | None = None
        self._job_target_apps: dict[int, tuple[str | None, str | None] | None] = {}
        self.status_details = self._details(cfg)

    def _processing_mode_for(
        self, target_app: tuple[str | None, str | None] | None
    ) -> tuple[str, str]:
        """Resolve `(processing_mode, source)` for `target_app` under current config."""
        if self.cleaner is None and not self.cleanup_failed:
            return "none", "off"
        app_name, bundle_id = target_app if target_app else (None, None)
        effective = (
            self.cfg
            if self.cfg.cleanup_enabled
            else Config(
                cleanup_enabled=True,
                cleanup_per_app=self.cfg.cleanup_per_app,
                app_modes=self.cfg.app_modes,
            )
        )
        return config.processing_mode_for_app(
            effective, app_name=app_name, bundle_id=bundle_id
        )

    @staticmethod
    def _details(cfg: Config) -> dict:
        """The models and mode the status file names, for the menu."""
        stt_model = cfg.stt_model or backends.STT[cfg.backend].default_model
        cleanup_model = (
            backends.cleanup_model_id(cfg.cleanup_engine, cfg.cleanup_model)
        )
        return {
            "stt": backends.short_model(stt_model),
            "cleanup": backends.short_model(cleanup_model)
            if cfg.cleanup_enabled
            else "off",
            "mode": cfg.mode,
        }

    # --- live status for CLI and menu-bar clients --------------------------
    # Written on every transition (and the icon repainted) so actions get
    # immediate feedback, including loading, active work, errors, and shutdown.
    def _set_state(self, state: str, error: str = "", partial: str = "") -> None:
        with self.status_lock:
            if self.stopping and state != "stopping":
                return
            if self.cancel_requested and state not in ("cancelled", "stopping"):
                return  # a late recogniser result must not revive the pill
            clean_error = " ".join(error.split())
            status = {
                "pid": os.getpid(),
                "state": state,
                **self.status_details,
                "streaming": self.can_stream(),
                "live_transcript": self.cfg.live_transcript and self.can_stream(),
                "reload": self.reloadable,  # the menu app may send SIGHUP after a setting changes
                # SIGHUP applies settings in this process; Restart v2t sends this one for a
                # fresh process (new code). Engines without the key restart on SIGHUP.
                "restart_signal": "USR2",
                # the hotkey works, but the cleanup model is still loading (#212): a dictation
                # released meanwhile waits for it ("loading-cleanup") before it pastes
                "cleanup_loading": self.cleanup_pending,
                # the same for the speech model (#244): a dictation waits for it ("loading-stt")
                "stt_loading": self.stt_pending,
                "config": str(config.config_path()),
                "error": clean_error,
                "warning": self.warning,
            }
            if state == "recording":
                status["hands_free"] = self.latched  # the window says the next tap stops it
            if self.cfg.wake_enabled and self.wake_state:
                # listening, or unavailable (no microphone of the Mac's own), which General says; nothing in the
                # menu bar shows it listening beyond macOS's orange microphone dot (Luis, 19 Dec 2026)
                status["wake"] = self.wake_state
            if state == "recording" and self.notice and time.perf_counter() < self.notice_until:
                status["notice"] = self.notice
            if state == "recording" and partial:
                self.partial = partial
            if partial:  # what the streaming recogniser has heard so far
                status["words"] = len(partial.split())
                status["partial"] = _tail(partial)
            self.state, self.error = state, clean_error
            try:
                config.write_status(status)
                self.status_unwritten = False
            except OSError as error:  # a full disk: the menu is behind, but the dictation goes on
                if not self.status_unwritten:
                    logger.error(f"Could not write the status: {error}")
                self.status_unwritten = True
            self._send_live(status)

    def _send_live(self, event: dict) -> None:
        try:
            self.live_socket.sendto(
                json.dumps(event).encode(), str(config.live_socket_path())
            )
        except OSError:  # no menu app, it is busy, or the status outgrew a
            pass  # datagram (2 KB on macOS): the one-second status poll still has it

    def _clear_status(self) -> None:
        with self.status_lock:
            config.clear_status()

    def _start_shutdown_watcher(self) -> None:
        self.shutdown_read_fd, self.shutdown_write_fd = os.pipe()

        def watch():
            os.read(self.shutdown_read_fd, 1)
            self._set_state("stopping")

        self.shutdown_watcher = threading.Thread(
            target=watch, name="v2t-shutdown-status", daemon=True
        )
        self.shutdown_watcher.start()

    def _close_stream(self) -> None:
        """Stop and close the microphone on its own thread and return at once.

        The callers run on the hotkey listener's event tap, which must never
        block: a stop takes ~0.1 s even when healthy, and can deadlock.
        """
        self._end_park()
        if self.stream is None:
            return
        stream, self.stream = self.stream, None

        def close() -> None:
            try:
                stream.stop()
            except Exception as error:
                logger.warning(f"Could not stop audio input cleanly: {error}")
            try:
                stream.close()
            except Exception as error:
                logger.warning(f"Could not close audio input cleanly: {error}")

        closer = threading.Thread(target=close, name="v2t-mic-close", daemon=True)
        self.mic_closed_at = time.perf_counter()
        closer.start()
        self.mic_closer = closer  # once it runs: another thread may wait for it, which a thread not begun refuses

    def _park_stream(self, at: float | None) -> None:
        """Keep the open stream after a tap, taking no frames, until DOUBLE_TAP_S after
        the release at `at`: a second tap then records at once instead of opening the
        microphone again. Its close goes through the key queue, behind a second press
        that is already waiting there."""
        self._end_park()
        self.parked = True
        self.park_seq += 1
        seq = self.park_seq
        if at is None:
            self.park_timer = threading.Timer(self.DOUBLE_TAP_S, lambda: self._expire_park(seq))
        else:
            wait = max(0.0, self.DOUBLE_TAP_S - (time.perf_counter() - at))
            self.park_timer = threading.Timer(wait, lambda: self.key_events.put(("unpark", seq, None)))
        self.park_timer.daemon = True
        self.park_timer.start()

    def _end_park(self) -> None:
        if self.park_timer is not None:
            self.park_timer.cancel()
            self.park_timer = None
        self.parked = False

    def _expire_park(self, seq: int) -> None:
        """No second tap came: close the stream the first tap left open."""
        with self.lifecycle_lock:
            if self.parked and seq == self.park_seq:
                self._close_stream()

    def _await_mic_closed(self, timeout: float) -> bool:
        """Wait up to `timeout` for the last stop; False while it is still running."""
        closer = self.mic_closer
        if closer is not None:
            closer.join(timeout)
            if closer.is_alive():
                return False
            if self.mic_closer is closer:
                self.mic_closer = None
        return True

    def mic_stuck(self) -> bool:
        """Whether the last stop has run past MIC_STUCK_S: the CoreAudio deadlock."""
        return (
            self.mic_closer is not None
            and self.mic_closer.is_alive()
            and time.perf_counter() - self.mic_closed_at >= MIC_STUCK_S
        )

    def _should_restart_for_microphone(self) -> bool:
        """A stop still stuck once the dictation is delivered and any Undo has lapsed."""
        with self.lifecycle_lock:
            return (
                not (self.stopping or self.recording or self.processing)
                and self.cancelled_audio is None
                and self.mic_stuck()
            )

    def _restart_for_microphone(self) -> None:
        """Replace this process with a fresh engine: the only way to free a
        CoreAudio deadlock. Same PID, so the menu app keeps tracking it; the
        instance lock, sockets and microphone are released by the exec."""
        logger.error(
            "The microphone stop never finished (a macOS audio deadlock, "
            "PortAudio#1174); restarting v2t to release it"
        )
        self._stop_short_windows()
        self.settle_clipboard()
        if self.stopping:  # a Stop or Quit during that wait: the run loop shuts down instead
            return
        self._clear_status()
        sys.stdout.flush()
        sys.stderr.flush()
        os.execv(sys.executable, sys.orig_argv)

    def request_reload(self, _signum=None, _frame=None) -> None:
        """SIGHUP, sent by the menu app after it changes a setting in config.toml."""
        self.reload_requested.set()

    def request_restart(self, _signum=None, _frame=None) -> None:
        """SIGUSR2, sent by the menu app's Restart v2t (and after an update): a fresh
        process, so new code and a new config.toml both load."""
        self.restart_requested.set()

    def _begin_reload(self) -> bool:
        """Claim a reload or restart once nothing is in hand: no recording (a held
        key records from the press, before anything shows), no queued or running
        transcription, no Undo window and no double-tap pending. New recordings
        are refused from here, so none can be cut off by a model swap or the exec."""
        with self.lifecycle_lock:
            if (
                not (self.reload_requested.is_set() or self.restart_requested.is_set())
                or self.stopping
                or self.recording
                or self.processing
                or self.cancelled_audio is not None
                or not self.jobs.empty()
                or not self.key_events.empty()
                or self.hotkey_pending  # one taken off the queue, not yet handled
                or self.parked  # its close is still to be queued
                or time.perf_counter() - self.last_tap_at < self.DOUBLE_TAP_S
            ):
                return False
            self.reloading = True
            return True

    def _apply_settings(self) -> None:
        """SIGHUP: read config.toml again and change only what changed, in this process.

        A new speech or cleanup model replaces just that model, the old one freed
        first so the two never sit in memory together; cleanup turned off drops its
        model; a new hotkey counts from the next press; settings read per dictation
        just apply. A new capture rate, a config.toml that no longer loads, or a model
        that fails to load restarts the engine with os.execv, as every change did
        before. Runs on the model-owning thread, claimed by _begin_reload."""
        self.reload_requested.clear()  # a change saved from here on is applied after this one
        if not self.reloadable:  # launch flags override config.toml: only a restart keeps them
            self._reload()
            return
        t0 = time.perf_counter()
        try:
            new = config.load()
        except SystemExit as error:  # _validate's message, or a Stop meanwhile
            if self.stopping:
                raise
            logger.error(f"config.toml does not load ({error}); restarting v2t")
            self._reload()
            return
        except Exception as error:  # unreadable TOML
            logger.error(f"config.toml does not load ({error}); restarting v2t")
            self._reload()
            return
        if new.pause_music and not shutil.which("nowplaying-cli"):
            logger.warning("nowplaying-cli not found (brew install nowplaying-cli) — music pause disabled.")
            new.pause_music = False
        old = self.cfg
        changed = [
            f.name for f in dataclasses.fields(Config) if getattr(new, f.name) != getattr(old, f.name)
        ]
        if any(name in RESTART_SETTINGS for name in changed):
            logger.info(f"Settings changed ({', '.join(changed)}); restarting v2t to apply them")
            self._reload()
            return
        speech = any(name in SPEECH_SETTINGS for name in changed)
        cleanup = any(name in CLEANUP_SETTINGS for name in changed) and (
            old.cleanup_enabled or new.cleanup_enabled
        )
        # Nemotron's preview is its own model: it goes when its settings change, and when
        # the new speech model cannot stream (it previews only streamed recordings)
        preview = any(name in PREVIEW_SETTINGS for name in changed)
        try:
            self.cfg = new
            self.stt_model = new.stt_model or backends.STT[new.backend].default_model
            self.status_details = self._details(new)
            if "hotkey" in changed:
                self.hotkey = _resolve_hotkey(new.hotkey)
                if new.hotkey == "fn" and (warning := globe_key_warning()):
                    logger.warning(warning)
            # every model that goes is freed before any new one loads (16 GB Macs)
            if speech:
                self._stop_short_windows()
                stt, self.stt = self.stt, None
                getattr(stt, "close", lambda: None)()  # a model its library holds (Whisper)
                del stt
            if preview or (speech and not getattr(backends.STT[new.backend], "streaming", False)):
                self.preview = None  # its settings changed, or the new speech model cannot stream
            if cleanup:
                getattr(self.cleaner, "close", lambda: None)()  # a helper process (Apple Intelligence)
                self.cleaner = None
            if speech or preview or cleanup:
                self._free_models()  # before any load: the old and new never share memory
            if speech:
                self._load_stt()
            if not self.can_stream() or new.preview != "nemotron":
                self.preview = None  # a preview kept from before a speech model that cannot stream
            elif self.preview is None and (preview or speech):
                self._set_state("loading-stt")  # its download, compile and warmup take a while
                self.preview = self._load_preview()
            if "favour_dictionary" in changed:
                self._favour_dictionary()
            if cleanup and new.cleanup_enabled:
                self._load_cleanup()
        except (Exception, SystemExit) as error:  # SystemExit: a missing extra, or a Stop
            if self.stopping and isinstance(error, SystemExit):
                raise
            logger.error(f"Could not apply the new settings in place ({error}); restarting v2t")
            self._reload()
            return
        if "input_device" in changed:
            self.missing_input_told = False  # the next recording opens the new choice: _devices_current sees to it
        if any(name.startswith("wake_") for name in changed):
            self._start_wake()  # on, off, or listening for a new phrase
        self._drop_kept_audio()
        with self.lifecycle_lock:
            self.reloading = False
        self._set_state("idle")
        logger.success(
            f"Settings applied in {time.perf_counter() - t0:.1f}s ({', '.join(changed) or 'no change'})"
        )

    @staticmethod
    def _free_models() -> None:
        """Hand the memory of the models just dropped back before loading others."""
        gc.collect()
        if "mlx.core" in sys.modules:  # a Core ML-only engine never imports MLX
            backends.release_cache()
        if "v2t.coreml" in sys.modules:  # inputs a dropped Core ML model handed over (#66)
            sys.modules["v2t.coreml"].release_orphaned()

    def _reload(self) -> None:
        """Replace this process with a fresh one: Restart v2t, or a setting that cannot
        change in place. Same PID, as for the microphone restart."""
        logger.info("Restarting v2t")
        self._stop_short_windows()
        self._await_mic_closed(MIC_STUCK_S)  # the last dictation's stop, if still running
        if self.stopping:  # a Stop that arrived meanwhile wins: shut down, don't restart
            return
        self.settle_clipboard()
        self._clear_status()
        sys.stdout.flush()
        sys.stderr.flush()
        os.execv(sys.executable, sys.orig_argv)

    def _restore_media(self) -> None:
        if self.cfg.pause_music and self.was_playing:
            subprocess.run(["nowplaying-cli", "play"], check=False)
        self.was_playing = False

    # --- recording ----------------------------------------------------------
    def audio_callback(self, indata, frame_count, time_info, status):
        if status:
            logger.warning(f"Audio input: {status}")
        if self.from_listener:
            return  # a late block from a stream before it (parked, or still closing): not this recording's audio
        self._take_block(indata)

    def _take_block(self, indata) -> None:
        """One block of the recording: from its own stream (audio_callback) or the wake listener's (_record_from)."""
        with self.frames_lock:  # a stop waits for a block already being appended
            if not self.recording:
                return
            self.frames.append(indata.copy())
            silent = not getattr(self.frames, "has_sound", True)
            # a stream whose microphone went can go on in pure silence too
            if (silent or self.input_lost_at is not None) and np.abs(indata).max(initial=0) >= DEAD_PEAK:
                self.input_heard_at = time.perf_counter()
                if silent:
                    self.frames.has_sound = True
            meter = getattr(self.frames, "meter", None)
            if meter is not None:
                meter.add(time.perf_counter(), len(indata))
            silence = self.wake_meter
        if silence is not None:  # a dictation the wake phrase started: its own audio says when it ends
            silence.add(indata[:, 0])
        if self.shown:  # a tap or a chord stays invisible
            self._send_level(indata)

    def _end_capture(self) -> None:
        """Stop taking frames. The stream itself stops later, on its own thread, so
        this is what guarantees the last block is in `frames` before they are read:
        sound the microphone already gave waits in the stream's buffer (mic.py)."""
        if self.recording:
            self._drain_microphone()
        with self.frames_lock:
            self.recording = False
            self.wake_meter = None
            if self.wake is not None:
                self.wake.forward = None  # its blocks fed only the dictation the phrase started

    def _drain_microphone(self) -> bool:
        """Take what the recording's microphone has given and nothing has read yet. False when a read of it hangs."""
        try:
            if self.from_listener and self.wake is not None:
                self.wake.flush()
            elif self.stream is not None:
                return self.stream.drain()
        except Exception as error:
            logger.warning(f"Could not read the microphone: {error}")
        return True

    def _send_level(self, block: np.ndarray) -> None:
        """Send the input level (RMS, full scale 1) to the pill's waveform.

        Callback blocks can be a few milliseconds long, so the loudest block
        in each LEVEL_INTERVAL_S goes out and the rest are folded into it.
        """
        self.level_peak = max(self.level_peak, float(np.sqrt(np.mean(block**2))))
        now = time.perf_counter()
        if now - self.level_sent_at >= LEVEL_INTERVAL_S:
            self._send_live({"level": round(self.level_peak, 5)})
            self.level_peak, self.level_sent_at = 0.0, now

    def _chosen_input(self) -> tuple[int, str, str] | None:
        """The microphone `audio.device` names, if it is connected."""
        chosen = self.cfg.input_device.strip()
        return _match_coreaudio_device(chosen, _coreaudio_input_devices()) if chosen else None

    def _target_input_id(self) -> int | None:
        """CoreAudio's ID of the microphone a recording started now would use: the chosen one, else the default."""
        chosen = self._chosen_input()
        return chosen[0] if chosen else _default_input_id()

    def _refresh_audio_devices(self) -> None:
        """Re-read the device list so the stream follows the current default mic.

        PortAudio snapshots devices once at init. Plugging or unplugging a
        headset, a Bluetooth profile switch during a call, or changing the
        input in System Settings leaves that snapshot pointing at a stale or
        missing device, and every open then fails with a PaMacCore
        ``Invalid Property Value`` until the process restarts (#14). No stream
        is open here. Only `_open_stream` calls it, when `_devices_current` says
        the snapshot is stale and after an open that failed.
        """
        self.devices_input_id = None  # a failed re-init is retried next time
        current = self._target_input_id()
        if (self.wake is not None or self.wake_retired) and not self._wake_streams_closed(MIC_REOPEN_WAIT_S):
            # a listener stream would not survive PortAudio's re-init, and re-initialising while one still stops
            # hangs (PortAudio#1174): this open fails as any open on a stuck microphone does
            self.wake_reopen = self.wake is not None
            raise RuntimeError("the wake listener's microphone is still stopping")
        try:
            sd._terminate()
        except Exception as error:
            # Already torn down by an earlier failed refresh; still re-init.
            logger.warning(f"Could not release audio devices: {error}")
        self.listed_inputs = _coreaudio_input_devices()
        sd._initialize()
        self.devices_input_id = current
        if self.wake is not None:  # opened again from the model thread, off this key press's path
            self.wake_reopen = True
        self.wake_retired = []  # all closed: _wake_streams_closed said so

    def _devices_current(self) -> bool:
        """Whether PortAudio's snapshot was taken with the target input CoreAudio
        reports now. Re-initialising PortAudio before every open (#14) made each
        open a cold one, and a double tap opened the microphone three times; a few
        milliseconds on a fresh process, seconds in an engine whose memory macOS
        had paged out (7 Nov: 0.68 s, 2.19 s and 1.77 s for one double tap)."""
        current = self._target_input_id()
        return current is not None and current == self.devices_input_id

    def _input_changed(self) -> bool:
        """Whether the target CoreAudio input is known to differ from the one PortAudio
        last read (an unreadable one is not known to differ)."""
        current = self._target_input_id()
        return current is not None and current != self.devices_input_id

    def _reopen_needed(self) -> bool:
        """Whether a kept stream must not be reused: the default input changed, another
        app changed its nominal rate, or the last recording came at the wrong rate. A
        stream opened at one rate can go on delivering another, unlabelled (#241)."""
        return self._input_changed() or self.rate_mismatch_seen or self._nominal_rate_changed()

    def _nominal_rate_changed(self) -> bool:
        """Whether another app changed the input's nominal rate since v2t last opened it
        (an unreadable rate is not known to have changed)."""
        rate = _input_nominal_rate(self.devices_input_id)
        return rate is not None and self.input_rate is not None and rate != self.input_rate

    def start_recording(self, show: bool = True, resume=None, source=None):
        """Open the microphone; with `show` the recording is also made visible.

        A held hotkey opens the microphone at once so no speech is lost, but
        stays invisible until `_show_recording` (nothing in the status file or
        log, no music paused, no streaming), so a tap or a chord leaves no trace.
        """
        with self.lifecycle_lock:
            if self.stopping or self.reloading or self.recording or self.processing:
                return
            self.wake_generation += 1  # a wake phrase heard before this start is stale from here on
            self.wake_meter = None  # only _start_from_wake attaches one, to its own recording
            if self.wake is not None and source is None:
                self.wake.forward = None
            self.from_listener = source is not None  # where this recording's blocks come from
            self.starting = True  # an Esc meanwhile is kept and queued (key_down)
            try:
                self._open_microphone(show, resume, source)
            finally:
                self.starting = False

    def _pick_input(self, default: bool) -> dict:
        """What sd.InputStream needs to open the chosen microphone; nothing opens the default input, which stands in
        for one that is not there, or that did not open (`default`)."""
        self.missing_input_notice = ""
        if not self.cfg.input_device.strip():
            self.input_device = _default_input_name()
            return {}
        if not default and (chosen := self._chosen_input()):
            index = _portaudio_input_index(chosen, self.listed_inputs, list(sd.query_devices()))
            if index is None:
                raise RuntimeError(f"PortAudio's list does not have {chosen[2]} where it should be")
            self.input_device = chosen[2]
            return {"device": index}
        self.input_device = _default_input_name()
        self.devices_input_id = _default_input_id()
        if not self.missing_input_told:  # by its setting it may be known by an ID that says nothing to anyone
            instead = self.input_device or "the default microphone"
            logger.warning(f"The chosen microphone is not available; recording with {instead}")
            self.missing_input_notice = f"Microphone missing, using {instead}"
        return {}

    def _open_some_stream(self, refresh: bool) -> tuple[float, float, float]:
        """`_open_stream`, and again when that fails: the microphone may be the same device while its format or the
        snapshot went stale (a Bluetooth profile switch), so re-read first. A chosen one that still does not open leaves
        the default one, before any speech is lost."""
        ways = [(refresh, False)] + [(True, False)] * (not refresh)
        ways += [(True, True)] * bool(self.cfg.input_device.strip())
        was_recording = self.recording
        while True:
            again, default = ways.pop(0)
            try:
                return self._open_stream(again, default)
            except Exception as error:
                self.recording = was_recording
                if not ways:
                    raise
                logger.warning(f"Could not open the microphone ({error}); re-reading audio devices")
                self._close_stream()
                if not self._await_mic_closed(MIC_REOPEN_WAIT_S):
                    raise

    def _open_stream(self, refresh: bool, default: bool = False) -> tuple[float, float, float]:
        """Open and start a new input stream; (devices, open, start) seconds."""
        began = time.perf_counter()
        if refresh:
            self._refresh_audio_devices()
        # named afresh for each stream this opens: a dictation the phrase started set the Mac's own mic's name
        device = self._pick_input(default)
        refreshed_at = time.perf_counter()
        self.stream = mic.InputStream(
            samplerate=self.cfg.sample_rate,
            channels=1,
            dtype="float32",
            callback=self.audio_callback,
            **device,
        )
        created_at = time.perf_counter()
        self.recording = True
        self.stream.start()
        self.stream_follows = not device
        if device:
            self.missing_input_told = False  # the chosen one works, so its next absence is news again
        return (refreshed_at - began, created_at - refreshed_at, time.perf_counter() - created_at)

    def _open_microphone(self, show: bool, resume, source=None) -> None:
        if source is not None:
            self._record_from(source, show, resume)
            return
        with self.lifecycle_lock:
            # the first tap left the stream open; reuse it unless the default input
            # changed meanwhile (a headset connected), which needs a fresh open
            reuse = self.parked and not self._reopen_needed()
            if self.parked and not reuse:
                self._close_stream()
            # Re-initialising PortAudio while the last stop still runs would hang too.
            if not reuse and not self._await_mic_closed(MIC_REOPEN_WAIT_S):
                logger.warning("Microphone still stopping; not recording")
                return
            self.frames = Capture(resume[0]) if resume else Capture()
            self.shown = False
            self.record_start = time.perf_counter() - (resume[1] if resume else 0)
            try:
                if reuse:  # the first tap of a double tap left it open: take frames again
                    self._end_park()
                    self._drain_microphone()  # heard since that tap: not part of this recording
                    self.open_phases = None
                    with self.frames_lock:
                        self.recording = True
                else:
                    opened_at = time.perf_counter()
                    # PortAudio's device list is a snapshot: a new default input, a
                    # mismatch seen, or a nominal rate another app changed (#313) all
                    # leave it describing the device as it was, so re-read it first
                    refresh = (
                        not self._devices_current()
                        or self.rate_mismatch_seen
                        or self._nominal_rate_changed()
                    )
                    self.open_phases = self._open_some_stream(refresh)
                    self.rate_mismatch_seen = False
                    self.input_rate = _input_nominal_rate(self.devices_input_id)
                    took = time.perf_counter() - opened_at
                    if took > SLOW_KEY_S:
                        devices, opening, starting = self.open_phases
                        logger.info(
                            f"Opening the microphone ({self.input_device}) took {took:.2f}s "
                            f"(devices {devices:.2f}s, open {opening:.2f}s, start {starting:.2f}s)"
                        )
            except Exception as error:
                self.recording = False
                self._close_stream()
                logger.error(f"Could not open the microphone: {error}")
                self._set_state(
                    "error",
                    f"Microphone unavailable: {error}. "
                    "If you just granted Microphone permission, restart v2t.",
                )
                if not self._warned_mic:
                    self._warned_mic = True
                    subprocess.run(["open", MIC_PANE], check=False)
                return
            if self.stopping:
                self.recording = False
                self._close_stream()
                return
            self.cancel_requested = False
            self.current_audio = None
            self.delivered = False
            self.target_app = _frontmost_app()
            self.recording_input_id = self.default_seen_id = self.devices_input_id
            self.input_lost_at = None
            if show:
                self._show_recording()

    def _show_recording(self) -> None:
        with self.lifecycle_lock:
            if not self.recording or self.shown:
                return
            self.shown = True
            self.cancelled_audio = None
            self._withdraw_undo()
            self.level_peak = self.level_sent_at = 0.0  # none of the last recording's
            self.warning = ""  # the last dictation's; a tap or chord keeps it
            self.input_checked_at = time.perf_counter()
            self.notice, self.notice_until = self.missing_input_notice, self.input_checked_at + NOTICE_S
            self.missing_input_told = self.missing_input_told or bool(self.notice)
            self.missing_input_notice = ""
            self.partial = ""
            if self.cfg.pause_music:
                result = subprocess.run(
                    ["nowplaying-cli", "get", "playbackRate"],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.was_playing = result.stdout.strip() == "1"
                if self.was_playing:
                    subprocess.run(["nowplaying-cli", "pause"], check=False)
            self._set_state("recording")
            logger.info("Recording...")
            if isinstance(self.frames, Capture) and (self.cfg.keeps_audio or self.cfg.save_history):
                self.frames.saving = unfinished.Saving(self.frames, self.cfg.sample_rate)
            # the models' memory comes back while the user speaks, not after (#168)
            getattr(self.stt, "prefetch", lambda: None)()
            processing_mode, _ = self._processing_mode_for(self.target_app)
            if processing_mode == "cleanup":
                getattr(self.cleaner, "prefetch", lambda: None)()
            if self.can_stream():
                self.live = LiveTranscription(self.frames, target_app=self.target_app)
                self.jobs.put(self.live)
            else:
                self.warm_stt_requested.set()

    def can_stream(self) -> bool:
        """Whether recordings are transcribed while they happen.

        Needs a backend that decodes in pieces (all but Whisper, which keeps the
        whole-file path) and a capture rate the model accepts as-is, since held
        audio is not resampled.
        """
        stt = self.stt
        return bool(
            getattr(stt, "streaming", False)
            and getattr(stt, "sample_rate", None) == self.cfg.sample_rate
        )

    def _check_input(self) -> None:
        """While a shown recording runs, notice its microphone giving nothing at all, or going away (another is
        now the one to use and the old one is gone) and say so on the pill. A Bluetooth
        microphone switched off mid-dictation moved macOS to the built-in one; the open
        stream followed it, so the recording goes on, at that input's rate, which the
        rate check then corrects (#241). One opened on a chosen microphone does not:
        `_go_on_recording` opens another. Called every turn of the main loop and of
        a streamed recording's; the microphones are looked at every INPUT_CHECK_S."""
        if not (self.recording and self.shown):
            return
        now, frames = time.perf_counter(), self.frames
        ended = self._stream_ended()  # once for each: it is closed then
        if now - self.input_checked_at < INPUT_CHECK_S and not ended:  # every moment without a stream loses speech
            return
        self.input_checked_at = now
        if not self._await_mic_closed(0):  # a stop that hangs would hold up this look at the devices for good
            return
        current = self._target_input_id()
        gone = self.recording_input_id is not None and current != self.recording_input_id
        devices = _device_ids() if gone else None
        if gone and (devices is None or self.recording_input_id in devices):  # unread is not gone: it may well be heard
            # the microphone recording is still there, so the stream stays on it (another
            # beside it: AirPods connecting); it is still the one to watch, and
            # the next recording opens on the new one
            if current is not None and current != self.default_seen_id:
                self.default_seen_id = current
                logger.info(
                    f"The next recording will use {_device_name(current) or 'another microphone'}; "
                    "this recording stays on its microphone"
                )
            gone = False
        ended = ended or (gone and not self.stream_follows)
        dead = not getattr(self.frames, "has_sound", True) and now - self.record_start >= DEAD_INPUT_S
        expired = bool(self.notice) and (now >= self.notice_until or (self.notice_until == math.inf and not dead))
        if not (gone or expired or ended or self.input_lost_at is not None or (dead and not self.notice)):
            return
        with self.lifecycle_lock:
            if not (self.recording and self.shown and self.frames is frames):  # what was seen is another recording's
                return
            shown, was_silent, before = self.notice, self.notice == NO_INPUT_NOTICE, self.recording_input_id
            if (gone or ended) and self.input_lost_at is None:  # it can also end with its microphone still there
                # What it heard before it went, so none of that says that the stream followed. While a read hangs
                # there is no telling, so the stream is replaced; its sound is still kept if the read ever ends.
                ended = not self._drain_microphone() or ended
                self.input_lost_at = time.perf_counter()
            if expired:
                self.notice = ""
            if self._go_on_recording(now, ended):
                name = _device_name(self.recording_input_id) or "another microphone"
                heard = getattr(self.frames, "switched_to", None) or self.input_device
                if self.recording_input_id != before or (was_silent and name != heard):
                    logger.warning(f"The input went away during the recording; it goes on with {name}")
                    if isinstance(self.frames, Capture):
                        self.frames.switched_to = name
                    self.notice, self.notice_until = f"Switched to {name}", now + NOTICE_S
                elif was_silent:
                    self.notice = ""
            else:
                self.notice, self.notice_until = NO_INPUT_NOTICE, math.inf
            if dead and not self.notice:
                name = getattr(self.frames, "switched_to", None) or self.input_device or "the microphone"
                logger.warning(f"No sound from {name} in {now - self.record_start:.0f}s of recording")
                self.notice, self.notice_until = f"No sound from {name}", math.inf  # until there is some
            if self.notice != shown:
                self._set_state("recording", partial=self.partial)

    def _stream_ended(self) -> bool:
        """Whether the open stream has stopped by itself. Asked under the lock, which keeps it from being closed."""
        with self.lifecycle_lock:
            try:
                return self.stream is not None and not self.stream.active
            except Exception:  # PortAudio no longer knows it
                return True

    def _go_on_recording(self, now: float, ended: bool) -> bool:
        """After its microphone went, a recording whose stream did not follow macOS to another gets a new stream, and
        goes on in the same recording. Tried again at every check until one opens; False while none does.
        One that did follow is on the default input, whichever is chosen: known once it is heard, and not before."""
        lost_at = self.input_lost_at
        if lost_at is None:
            return True
        if self.stream is not None:
            self._drain_microphone()  # nothing of it is read once it is closed
            if not ended and self.input_heard_at > lost_at:
                self.input_lost_at = None  # it followed
                followed_to = _default_input_id()
                if followed_to is not None:
                    self.recording_input_id = self.default_seen_id = followed_to
                return True
            if not ended and now - lost_at < INPUT_FOLLOW_S:
                return True  # it may still follow
        device, phases = self.input_device, self.open_phases  # the history names the microphone it began on
        self._close_stream()
        if not self._await_mic_closed(MIC_REOPEN_WAIT_S):
            return False
        try:
            self._open_some_stream(True)
        except Exception as error:
            logger.warning(f"Could not open another microphone yet ({error})")
            self._close_stream()
            return False
        finally:
            self.input_device, self.open_phases, self.missing_input_notice = device, phases, ""
        self.input_rate = _input_nominal_rate(self.devices_input_id)
        self.recording_input_id = self.default_seen_id = self.devices_input_id
        self.input_lost_at = None
        return True

    def stop_recording(self):
        with self.lifecycle_lock:
            self._cancel_hold_timer()
            if not self.recording:
                return
            self._end_capture()
            if isinstance(self.frames, Capture):
                self.frames.trigger = self.trigger  # a key pressed while it is transcribed changes self.trigger
                if self.frames.saving is not None:
                    self.frames.saving.finish()
            self.finalizing_recording = True
            try:
                duration = time.perf_counter() - self.record_start
                self._close_stream()
                self.current_audio = (Capture(self.frames), duration)
                logger.info(f"Stopped ({duration:.1f}s)")
                if self.live is not None:
                    live, self.live = self.live, None
                    self.frames = []
                    self.processing = True
                    live.finish(duration)
                    self._await_cleanup_shown()
                elif self.frames:
                    frames, self.frames = self.frames, []
                    self.processing = True
                    self._job_target_apps[id(frames)] = self.target_app
                    self.jobs.put((frames, duration))
                    self._await_cleanup_shown()
                else:
                    self._restore_media()
                    self._set_state("idle")
            finally:
                self.finalizing_recording = False

    def _await_cleanup_shown(self) -> None:
        """A dictation released before the speech or cleanup model is ready waits in the
        queue for it (the model thread is loading it, #212, #244): say so until its
        transcription starts."""
        if self.stt_pending:
            self._set_state("loading-stt")
        elif self.cleanup_pending:
            self._set_state("loading-cleanup")

    def process_audio(
        self,
        frames: list[np.ndarray],
        audio_s: float,
        target_app: tuple[str | None, str | None] | None = None,
    ):
        next_state, error_message, levels = "idle", "", None
        wake_phrase = getattr(frames, "wake_phrase", None)
        self.job_frames = frames
        if target_app is None:
            target_app = self._job_target_apps.pop(id(frames), None)
        else:
            self._job_target_apps.pop(id(frames), None)
        self.rate_info = {}
        self.kept_audio = None
        self.kept_audio_ts = None
        priority.set_thread_qos(priority.QOS_USER_INTERACTIVE)
        with priority.activity("Voice2Text active dictation", latency_critical=True):
            try:
                if self.cancel_requested:
                    return
                self.current_audio = (frames, audio_s)
                self._set_state("transcribing")
                audio = self._measured_audio(frames)
                self._keep_audio(audio)
                levels = audio_levels(audio, self.cfg.sample_rate)
                if levels["peak"] < DEAD_PEAK:  # dead silence == no mic access, not a quiet room
                    error_message = self._no_audio(audio_s, levels)
                    next_state = "error"
                    return
                logger.info("Transcribing...")
                self.refresh_dictionary()
                t0 = time.perf_counter()
                raw_text = self._transcribe_whole(audio)
                stt_s = time.perf_counter() - t0
                logger.info(f"Transcribed {len(raw_text)} characters ({stt_s:.2f}s)")
                if not raw_text:
                    self._no_speech(audio_s, levels, stt_s)
                    return

                self._deliver(
                    raw_text,
                    audio_s,
                    stt_s,
                    streamed=False,
                    levels=levels,
                    target_app=target_app,
                    wake_phrase=wake_phrase,
                )
            except Exception as error:
                next_state, error_message = "error", f"{type(error).__name__}: {error}"
                logger.exception(f"Transcription failed: {error}")
                if levels is not None:  # the audio was there: keep the failure on record
                    self._record(audio_s, levels, outcome=f"error: {error_message}")
            finally:
                self._restore_media()
                if not self.stopping:
                    self._set_state(next_state, error_message)
                self.processing = False
                self.current_audio = None
                self._drop_unfinished(frames)

    def _drop_unfinished(self, frames) -> None:
        """What was saved of a recording while it went on: its text is made, or it was dropped."""
        if (saving := getattr(frames, "saving", None)) is not None:
            saving.remove()

    def _recover_unfinished(self) -> None:
        """Put what a crash cut off into the history, one recording at a time between dictations. It is not pasted:
        the cursor is somewhere else by now."""
        if not self.cut_off:
            return
        with self.lifecycle_lock:
            if self.recording or self.starting or self.processing or not self.jobs.empty():
                return
        path = self.cut_off.pop(0)
        self.job_frames, self.rate_info, self.kept_audio, self.kept_audio_ts = None, {}, None, None
        kept = False
        try:
            if (path := unfinished.next_try(path)) is None:
                return
            if (audio := unfinished.read(path)) is None:
                return unfinished.remove(path)
            if self.cfg.sample_rate != unfinished.RATE:
                audio = resample_runs(audio, [(0, len(audio), unfinished.RATE)], self.cfg.sample_rate)
            ts = unfinished.began(path)
            self._keep_audio(audio, ts)
            kept = self.kept_audio is not None
            written = self._write_recovered(audio, ts) if self.cfg.save_history else False
            if written is False and not kept and (self.cfg.save_history or self.cfg.keeps_audio):
                return unfinished.put_back(path)  # a full disk may have room at the next start
        except Exception as error:
            logger.error(f"Could not recover a dictation cut off by a crash: {type(error).__name__}: {error}")
            if not kept:
                return  # the next start tries again
            written = False
        unfinished.remove(path)
        if written:
            logger.success("Recovered a dictation cut off by a crash")
            _notify("v2t stopped while you were dictating", "What you had said is in Recent Dictations.")
        elif kept and written is not None:
            _notify("v2t stopped while you were dictating", "Its recording is kept: v2t transcribe writes it.")

    def _write_recovered(self, audio: np.ndarray, ts: str | None) -> bool | None:
        """Put the text of a recording a crash cut off into the history. None where nothing was said, False where the
        history could not be written."""
        levels = audio_levels(audio, self.cfg.sample_rate)
        if levels["peak"] < DEAD_PEAK:
            return None
        self.refresh_dictionary()
        began = time.perf_counter()
        raw = self._transcribe_whole(audio)
        stt_s = time.perf_counter() - began
        if not raw.strip():
            return None
        text, mode = raw, self._processing_mode_for(None)[0]
        if mode == "cleanup" and self.cleaner is not None:
            try:
                text = self.cleaner.cleanup(raw, self.cfg.mode)[0] or raw
            except Exception as error:
                logger.warning(f"LLM cleanup failed: {error}; keeping the raw text")
        text = config.apply_replacements(config.join_spelled_acronyms(text), self.replacements)
        return self._record(len(audio) / self.cfg.sample_rate, levels, ts=ts, trigger=None, device=None,
                            processing_mode=mode, stt_s=round(stt_s, 3), raw=raw, clean=text, outcome="recovered")

    def _no_audio(self, audio_s: float, levels: dict) -> str:
        """The dead-input error: log it, open the Microphone pane once, record it."""
        message = "No audio captured. Check Microphone permission, then restart the launching app."
        logger.error(message)
        if not self._warned_mic:
            self._warned_mic = True
            subprocess.run(["open", MIC_PANE], check=False)
        self._record(audio_s, levels, outcome="error: no audio captured")
        return message

    def _no_speech(self, audio_s: float, levels: dict, stt_s: float) -> None:
        logger.warning("No speech detected")
        warning = self._warn_about_level(levels, audio_s)
        self._record(
            audio_s,
            levels,
            level_warning=warning or None,
            outcome="error: no speech detected",
            stt_s=round(stt_s, 3),
        )

    def _warn_about_level(self, levels: dict, audio_s: float) -> str:
        """Publish the near-silent warning (log, notification, status) and return it.

        The warning names the device so a dead headset link is caught before
        the next dictation; whatever text there was is still pasted.
        """
        warning = level_warning(levels, audio_s, self.input_device) if levels else ""
        if warning:
            logger.warning(warning)
            self.warning = warning  # status.json, until the next recording
            _notify("v2t: check your microphone", warning)
        return warning

    def _record(self, audio_s: float, levels: dict, **fields) -> bool:
        """One history row for the current recording, if history is on. Whether it is there."""
        if not self.cfg.save_history:
            return False
        ts = fields.pop("ts", None) or self.kept_audio_ts
        record = {
            **({"ts": ts} if ts else {}),
            # the recording's own, stamped as it stopped (read now: a streamed one is processed before it stops)
            "trigger": getattr(self.job_frames, "trigger", None) or self.trigger,
            "device": self.input_device,
            "sample_rate": self.cfg.sample_rate,
            "audio_s": round(audio_s, 2),
            **levels,
            "backend": self.cfg.backend,
            "model": self.stt_model,
            **self.rate_info,
            **fields,
        }
        try:
            row_id = config.append_history(record)
        except OSError as error:
            logger.warning(f"Could not save transcription history: {error}")
            return False
        if (
            self.kept_audio is not None
            and isinstance(row_id, int)
            and not isinstance(row_id, bool)
            and row_id > 0
        ):
            stamp = config.recording_stamp(ts)
            named = self.kept_audio.with_name(f"{stamp}-{row_id}.wav")
            if named != self.kept_audio:
                try:
                    os.replace(self.kept_audio, named)
                except OSError as error:
                    logger.warning(f"Could not tag kept recording with history id {row_id}: {error}")
            self.kept_audio = None
        return True

    def _measured_audio(self, frames: list[np.ndarray]) -> np.ndarray:
        """The recording as one array at the configured rate. A stretch whose blocks came
        at another rate than the stream was opened at (RateMeter) is resampled from it,
        and `rate_info` holds what history keeps about it (#241)."""
        audio = np.concatenate(frames, axis=0)
        self.rate_info = {}
        meter = getattr(frames, "meter", None)
        switched = getattr(frames, "switched_to", None)
        if switched:
            self.rate_info["input_switched_to"] = switched
        expected = self.cfg.sample_rate
        if meter is None or meter.frames != len(audio):
            return audio
        runs = meter.segments(expected)
        if all(rate == expected for _start, _end, rate in runs):
            return audio
        # the run with the most audio in it names the rate history keeps
        measured = max(runs, key=lambda run: (run[1] - run[0]) / run[2])[2]
        if measured == expected:
            measured = next(rate for _start, _end, rate in runs if rate != expected)
        self.rate_info.update(measured_rate=measured, rate_mismatch=True)
        if len(runs) > 1:
            starts, seconds = [], 0.0
            for start, end, rate in runs:
                starts.append([round(seconds, 2), rate])
                seconds += (end - start) / rate
            self.rate_info["rate_segments"] = starts
        self.rate_mismatch_seen = True
        elapsed = meter.times[-1] - meter.times[0] if len(meter.times) >= 2 else 0.0
        logger.warning(
            f"The microphone delivered {measured} Hz audio to a stream opened at {expected} Hz "
            f"({len(audio)} frames in {elapsed:.1f}s; the input changed under it?); resampled before transcribing"
        )
        return resample_runs(audio, runs, expected)

    def _drop_kept_audio(self) -> bool:
        """With the settings keeping no recordings, delete those there are; whether they keep none. Called at each
        dictation, at the start and as the settings change: who turns them off expects them gone, not at the next one."""
        if self.cfg.keeps_audio:
            return False
        try:
            config.delete_recordings()
        except OSError as error:
            logger.warning(f"Could not delete the kept recordings: {error}")
        self.kept_audio = None
        self.kept_audio_ts = None
        return True

    def _keep_audio(self, audio: np.ndarray, ts: str | None = None) -> None:
        """Keep the last `keep_audio_count` recordings in run/recordings/ (owner-only,
        tagged with the history row id once recorded) and hardlink the latest as
        run/last-recording.wav, so any recent dictation that came out cut or wrong can
        be transcribed again with `v2t transcribe`. Never fatal."""
        if self._drop_kept_audio():
            return
        last_path = config.last_audio_path()
        rec_dir = config.recordings_dir()
        keep_count = self.cfg.keep_audio_count
        temp_path = None
        last_temp = last_path.with_suffix(".wav.tmp")
        try:
            config.ensure_dirs()
            rec_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
            rec_dir.chmod(0o700)
            now_iso = ts or datetime.now(timezone.utc).isoformat(timespec="seconds")
            stamp = config.recording_stamp(now_iso)
            target = config.next_recording_path(stamp)
            temp_path = target.with_suffix(".wav.tmp")
            wavfile.write(temp_path, self.cfg.sample_rate, pcm16(audio))
            temp_path.chmod(0o600)
            os.replace(temp_path, target)
            temp_path = None
            last_temp.unlink(missing_ok=True)
            try:
                os.link(target, last_temp)
            except OSError:
                shutil.copy2(target, last_temp)
                last_temp.chmod(0o600)
            os.replace(last_temp, last_path)
            others = [entry for entry in config.kept_recordings() if entry != target]
            for stale in others[: max(0, len(others) - (keep_count - 1))]:
                stale.unlink(missing_ok=True)
            self.kept_audio = target
            self.kept_audio_ts = now_iso
        except Exception as error:
            logger.warning(f"Could not keep the recording's audio: {error}")
            if temp_path is not None:
                temp_path.unlink(missing_ok=True)
            last_temp.unlink(missing_ok=True)

    def _transcribe_whole(self, audio: np.ndarray) -> str:
        """Whole-file decoding of one recording.

        A backend that decodes arrays (all but Whisper) gets the audio in memory, at its
        own rate: the temporary WAV, read back through ffmpeg, cost 0.166 s against
        0.121 s median per short clip with the same text (450 clips, 2026-10-14), and
        a full disk cannot hold it. Whisper goes through a temporary WAV.
        """
        rate = getattr(self.stt, "sample_rate", None)
        if isinstance(rate, int):
            if rate != self.cfg.sample_rate:
                audio = resample_runs(audio, [(0, len(audio), self.cfg.sample_rate)], rate)
            return self.stt.decode(audio)
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
            wavfile.write(f.name, self.cfg.sample_rate, pcm16(audio))
            temp_path = f.name
        try:
            return self.stt.transcribe(temp_path)
        finally:
            Path(temp_path).unlink(missing_ok=True)

    def process_live(self, live: LiveTranscription) -> None:
        """Transcribe a recording while it is still going, then deliver it.

        Runs on the processing thread. New frames go to the backend's PieceDecoder
        (`stt.pieces()`), which decodes each piece once its cut is known, so once the
        hotkey thread calls `finish` only the last piece is left (a short recording on
        a whole-file backend is one decode then). The partial text is the pieces so
        far plus a preview of the audio after the last one, display only: every
        PREVIEW_STEP_S with the live transcript on (to the pill), else every
        PARTIAL_STEP_S (to the log and the menu bar). With `preview = "nemotron"` the
        partial text is Nemotron's stream of the whole recording instead, a step every
        0.56 s of audio; it never reaches the pieces or the pasted text.
        """
        next_state, error_message, pieces = "idle", "", None
        wake_phrase = getattr(live.frames, "wake_phrase", None)  # a dictation the wake phrase started
        self.job_frames = live.frames  # stamped with its trigger as it stops, before its row is written
        handed_back = False  # decoding broke while held: release decodes whole-file
        raw_text = None  # set once some decoder produced the text
        levels = None  # set once the recording's audio is in hand
        self.rate_info = {}
        self.kept_audio = None
        self.kept_audio_ts = None
        priority.set_thread_qos(priority.QOS_USER_INTERACTIVE)
        dictation_activity = priority.begin_activity(
            "Voice2Text active dictation", latency_critical=True
        )
        try:
            if live.cancelled:
                return
            self.refresh_dictionary()
            pieces = self.stt.pieces()
            step = backends.PREVIEW_STEP_S if self.cfg.live_transcript else backends.PARTIAL_STEP_S
            tail_step = int(self.cfg.sample_rate * step)
            # off for the recording once one fails, and from the start for a backend
            # whose decode is too slow to preview with (`previews = False`, Qwen3-ASR)
            tail_previews = getattr(self.stt, "previews", True) is not False
            previewed = 0  # undecoded samples at the last preview
            stream = self.preview  # Nemotron: off for the recording once a step fails
            if stream is not None:
                stream.start()
                tail_previews = False
            logged = 0  # samples heard when the log last said so (Nemotron)
            # off for the recording once a segment fails, or when this app uses mode `none`
            live_mode, _ = self._processing_mode_for(live.target_app)
            early = (
                EarlyCleanup()
                if self.cleaner is not None and live_mode == "cleanup"
                else None
            )
            if not live.done.is_set():
                self._warm_stt_if_idle()
            while True:
                if self.stopping and not live.done.is_set():
                    live.cancel()  # shutdown mid-recording drops it, as before
                    return
                for frame in live.frames[live.fed :]:
                    live.fed += 1
                    pieces.add(frame)
                    if stream is not None:
                        stream.add(frame)
                if pieces.step():
                    previewed = 0
                    if not live.done.is_set() and stream is None:
                        self._show_partial(pieces.text, pieces.decoded_samples)
                    if early is not None and not live.done.is_set():
                        try:
                            texts = pieces.texts
                            if wake_phrase and texts:  # as _deliver will see it, so its segments still prefix it
                                texts = [wake.strip_phrase(texts[0], wake_phrase), *texts[1:]]
                            early.clean(self.cleaner, texts, self.cfg.mode)
                        except Exception as error:
                            logger.warning(
                                f"Cleanup while recording off for this recording: {error}"
                            )
                            early = None
                elif (
                    tail_previews
                    and not live.done.is_set()
                    and pieces.pending_samples - previewed >= tail_step
                ):
                    previewed = pieces.pending_samples
                    try:
                        # as its piece will be decoded: Core ML's one window, with
                        # the lead silence (Bark) already in the first piece's audio
                        tail = pieces.decode(pieces.peek())
                    except Exception as error:  # display only: never the recording
                        logger.warning(f"Live preview off for this recording: {error}")
                        tail_previews = False
                    else:
                        partial = f"{pieces.text} {tail}".strip()
                        if self.cfg.live_transcript:
                            self._set_state("recording", partial=partial)
                        else:
                            self._show_partial(
                                partial, pieces.decoded_samples + pieces.pending_samples
                            )
                if stream is not None and not live.done.is_set():
                    try:
                        grew = stream.step(stop=live.done.is_set)
                    except Exception as error:  # display only: never the recording
                        logger.warning(f"Live preview off for this recording: {error}")
                        stream = None
                    else:
                        heard = stream.windower.consumed
                        if grew and self.cfg.live_transcript:
                            self._set_state("recording", partial=stream.text)
                        elif grew and heard - logged >= tail_step:
                            logged = heard
                            self._show_partial(stream.text, heard)
                if live.done.is_set() and live.fed == len(live.frames):
                    break
                self._check_input()
                live.done.wait(0.1)
            if stream is not None and stream.step_s:
                steps = sorted(stream.step_s)
                logger.info(
                    f"Nemotron preview: {len(steps)} steps, median "
                    f"{steps[len(steps) // 2] * 1000:.0f} ms, max {steps[-1] * 1000:.0f} ms"
                    + (f", {stream.retries} encoder reloads so far" if stream.retries else "")
                )
            if live.cancelled:
                return
            if not live.frames:  # the microphone delivered nothing: back to idle
                return
            self._set_state("transcribing")
            audio = self._measured_audio(live.frames)
            self._keep_audio(audio)
            levels = audio_levels(audio, self.cfg.sample_rate)
            # `streamed` (history's column): some pieces were decoded while held
            held = pieces.pieces
            streamed = held > 0
            if self.rate_info.get("rate_mismatch"):
                # the pieces heard the audio at the wrong speed: decode it again, resampled
                pieces, held, streamed, early = self.stt.pieces(), 0, False, None
                pieces.add(audio)
            raw_text = pieces.finish()  # the same text as one whole-file decode
            stt_s = time.perf_counter() - live.stopped_at
            if levels["peak"] < DEAD_PEAK:  # dead silence == no mic access, not a quiet room
                error_message = self._no_audio(live.duration, levels)
                next_state = "error"
                return
            logger.info(
                f"Transcribed {len(raw_text)} characters ({stt_s:.2f}s after release, "
                + (
                    f"{pieces.pieces} pieces, {held} decoded while recording)"
                    if streamed
                    else "whole-file: one piece)"
                )
            )
            if not raw_text:
                self._no_speech(live.duration, levels, stt_s)
                return
            self._deliver(
                raw_text,
                live.duration,
                stt_s,
                streamed=streamed,
                levels=levels,
                wake_phrase=wake_phrase,
                early=early,
                target_app=live.target_app,
            )
        except Exception as error:
            with self.lifecycle_lock:
                if not live.done.is_set() and self.live is live:
                    # Still recording: detach so stop_recording queues the frames
                    # for whole-file decoding instead of finishing a dead job.
                    self.live = None
                    handed_back = True
            if handed_back:
                logger.warning(
                    f"Streaming failed ({error}); this recording is decoded after release"
                )
            elif raw_text is None and live.done.is_set() and not live.cancelled:
                # A piece failed at release: the audio is all still here, so
                # decode it whole-file instead.
                logger.warning(
                    f"Streaming failed at release ({error}); decoding whole-file"
                )
                try:
                    audio = self._measured_audio(live.frames)
                    if self.kept_audio is None:
                        self._keep_audio(audio)  # a push may have failed before the keep
                    levels = audio_levels(audio, self.cfg.sample_rate)
                    raw_text = self._transcribe_whole(audio)
                    stt_s = time.perf_counter() - live.stopped_at
                    logger.info(
                        f"Transcribed {len(raw_text)} characters ({stt_s:.2f}s after release, whole-file fallback)"
                    )
                    if raw_text:
                        self._deliver(
                            raw_text,
                            live.duration,
                            stt_s,
                            streamed=False,
                            levels=levels,
                            target_app=live.target_app,
                            wake_phrase=wake_phrase,
                        )
                    else:
                        self._no_speech(live.duration, levels, stt_s)
                except Exception as fallback_error:
                    next_state = "error"
                    error_message = f"{type(fallback_error).__name__}: {fallback_error}"
                    logger.exception(f"Transcription failed: {fallback_error}")
            else:
                next_state, error_message = "error", f"{type(error).__name__}: {error}"
                logger.exception(f"Transcription failed: {error}")
            if next_state == "error" and levels is not None:
                self._record(live.duration, levels, outcome=f"error: {error_message}")
        finally:
            priority.end_activity(dictation_activity)
            # Only a job that reached release here owns the idle/error transition:
            # a cancelled one was cleaned up by cancel_recording (a new recording
            # may already be running), a handed-back one is still recording.
            if live.done.is_set() and not live.cancelled and not handed_back:
                self._restore_media()
                if not self.stopping:
                    self._set_state(next_state, error_message)
                self.processing = False
                self.current_audio = None
            if self.cancelled_job is live:
                self.cancelled_job = None
                self.processing = False
            if not handed_back:
                self._drop_unfinished(live.frames)

    def _show_partial(self, text: str, samples: int) -> None:
        # The log never carries dictated text (0.3.0 guarantee); the tail goes
        # only to the owner-only status file, for the menu-bar tooltip.
        words = len(text.split())
        logger.info(
            f"Heard so far: {words} words in {samples / self.cfg.sample_rate:.0f}s"
        )
        self._set_state("recording", partial=text)

    def _apply_processing_mode(
        self,
        processing_mode: str,
        raw_text: str,
        early: EarlyCleanup | None,
        target_app: tuple[str | None, str | None] | None,
    ) -> tuple[str, float, dict, dict, bool]:
        """Run the resolved per-app processing mode (`none` | `cleanup`; extensible for
        future modes such as a terminal command mode).

        Returns `(processed_text, elapsed_s, stats, extra, used_cleanup)`.
        """
        if processing_mode == "none" or self.cleaner is None:
            if processing_mode == "none" and self.cleaner is not None and target_app:
                app_label = target_app[0] or target_app[1]
                if app_label:
                    logger.info(f"Skipping cleanup for {app_label} (mode: none)")
            return raw_text, 0.0, {}, {}, False
        if processing_mode == "cleanup":
            return self._run_cleanup_mode(raw_text, early)
        logger.warning(f"Unknown processing mode {processing_mode!r}; keeping raw text")
        return raw_text, 0.0, {}, {}, False

    def _run_cleanup_mode(
        self, raw_text: str, early: EarlyCleanup | None
    ) -> tuple[str, float, dict, dict, bool]:
        """The `cleanup` processing mode: LLM punctuation/filler pass with early segments."""
        self._set_state("cleaning")
        cleaned_text, cleanup_s, stats, extra = raw_text, 0.0, {}, {}
        rest = early.stream.rest(raw_text) if early and early.parts else None
        if early and early.parts and rest is None:
            logger.warning(
                "The transcript changed under the sentences cleaned while recording; "
                "cleaning all of it"
            )
        to_clean = raw_text if rest is None else rest
        logger.info("Cleaning up...")
        stall_s = cleanup_stall_s(to_clean)
        # Once past the stall mark, Python writes every thread's stack to stderr,
        # which the menu app keeps in v2t.log; the watchdog is cancelled on time.
        faulthandler.dump_traceback_later(stall_s)
        try:
            try:
                if to_clean:
                    cleaned_text, _ttft, cleanup_s = self.cleaner.cleanup(
                        to_clean, self.cfg.mode
                    )
                    stats = getattr(self.cleaner, "last_stats", None)
                else:  # Stop fell right after a cleaned sentence
                    cleaned_text, cleanup_s, stats = "", 0.0, {}
            finally:
                faulthandler.cancel_dump_traceback_later()
            if not isinstance(stats, dict):  # engines without chunk stats
                stats = {}
            if to_clean and not cleaned_text:
                raise RuntimeError("empty response")
            if rest is not None and early is not None:
                cleaned_text = " ".join([*early.parts, cleaned_text]).strip()
                stats = {
                    key: stats.get(key, 0) + early.stats.get(key, 0)
                    for key in {*stats, *early.stats}
                }
                extra = {
                    "cleaned_while_recording": len(early.stream.taken),
                    "early_cleanup_s": round(early.seconds, 3),
                }
            if cleanup_s > stall_s:
                logger.warning(
                    f"Cleanup took {cleanup_s:.1f}s, past its {stall_s:.1f}s stall mark: "
                    "the thread stacks above show where each thread was"
                )
            logger.info(
                f"Cleaned {len(cleaned_text)} characters ({cleanup_s:.2f}s"
                + (
                    f" after release; {len(early.stream.taken)} words cleaned while "
                    f"recording in {early.seconds:.2f}s)"
                    if extra and early is not None
                    else ")"
                )
            )
            if stats.get("guarded") or stats.get("limited"):
                logger.warning(
                    f"Cleanup kept raw text for {stats.get('guarded', 0)} chunk(s) "
                    f"that changed length too much and {stats.get('limited', 0)} "
                    f"that hit the token limit (of {stats.get('chunks', 0)})"
                )
        except Exception as e:
            logger.error(f"LLM cleanup failed: {e}")
            logger.warning("Falling back to raw transcription")
            cleaned_text = raw_text
        return cleaned_text, cleanup_s, stats, extra, True

    def _deliver(
        self,
        raw_text: str,
        audio_s: float,
        stt_s: float,
        streamed: bool,
        levels: dict | None = None,
        early: EarlyCleanup | None = None,
        target_app: tuple[str | None, str | None] | None = None,
        wake_phrase: str | None = None,
    ) -> None:
        """Process, paste and record one transcription. Raises on failure.

        With `early`, the segments it cleaned while recording are kept and only the
        rest of `raw_text` is cleaned now, unless the text no longer begins with them.
        With `wake_phrase`, the dictation that phrase started: the phrase is taken off the text first.
        """
        if self.cancel_requested:
            return
        if wake_phrase:
            raw_text = wake.strip_phrase(raw_text, wake_phrase)
            if not raw_text.strip():
                logger.info("Only the wake phrase was said: nothing to paste")
                return
        levels = levels or {}
        processing_mode, _mode_source = self._processing_mode_for(target_app)
        app_label = (target_app[0] or target_app[1]) if target_app else None
        if self.cleanup_failed and processing_mode == "cleanup":  # kept for `v2t history`, never pasted uncleaned (#212)
            logger.warning("Not pasted: the cleanup model did not load; the raw text is in history")
            self._record(
                audio_s,
                levels,
                streamed=streamed,
                stt_s=round(stt_s, 3),
                raw=raw_text,
                app=app_label,
                processing_mode=processing_mode,
                outcome=f"error: {self.cleanup_failed}",
            )
            return
        cleaned_text, cleanup_s, stats, extra, used_cleanup = self._apply_processing_mode(
            processing_mode, raw_text, early, target_app
        )
        cleaned_text = config.join_spelled_acronyms(cleaned_text)
        fired = config.replacements_fired(cleaned_text, self.replacements)
        cleaned_text = config.apply_replacements(cleaned_text, self.replacements)

        t0 = time.perf_counter()
        with self.lifecycle_lock:
            if self.cancel_requested:
                return
        # Acquire the shared clipboard lease before publishing "delivering" so a
        # recent-dictation paste finishes its delivery window and restores the user's
        # clipboard first, and so a focus switch during the wait never pastes into
        # the wrong app (#225).
        intended_pid = self._frontmost_pid()
        clipboard_lock = None
        paste_error = None
        try:
            clipboard_lock, waited = self._acquire_clipboard_lock()
            if waited and intended_pid is not None and self._frontmost_pid() != intended_pid:
                paste_error = "destination app changed while waiting for clipboard"
        except RuntimeError as error:
            paste_error = str(error)

        if paste_error is not None:
            if clipboard_lock is not None:
                try:
                    os.close(clipboard_lock)
                except OSError:
                    pass
            with self.lifecycle_lock:
                if self.cancel_requested:
                    return
            logger.warning(f"Skipped paste ({paste_error}); transcript saved to history")
            warning = self._warn_about_level(levels, audio_s)
            self._record(
                audio_s,
                levels,
                level_warning=warning or None,
                streamed=streamed,
                stt_s=round(stt_s, 3),
                cleanup_engine=self.cfg.cleanup_engine if self.cleaner else None,
                cleanup_model=self.cleaner.model_id if self.cleaner else None,
                mode=self.cfg.mode,
                cleanup_chunks=stats.get("chunks"),
                cleanup_guarded=stats.get("guarded"),
                cleanup_limited=stats.get("limited"),
                cleanup_s=round(cleanup_s, 3),
                replacements=len(fired),
                raw=raw_text,
                clean=cleaned_text,
                outcome=f"error: {paste_error}",
                **extra,
            )
            return

        # An Esc queued behind a hotkey event (the release that queued this dictation)
        # gets its turn before the paste decision; it is handled within milliseconds
        # unless a microphone is opening, so the wait is bounded.
        deadline = time.perf_counter() + 2.0
        self._pending_clipboard_lock = clipboard_lock
        try:
            while True:
                with self.lifecycle_lock:
                    if self.cancel_requested:
                        return
                    # Serialize the final paste decision with Esc. Once pasted, Esc
                    # belongs to the target app; never claim that a paste was cancelled.
                    with self.paste_gate:
                        go = not self.esc_waiting or time.perf_counter() >= deadline
                        if go:
                            self.delivered = True
                    if go:
                        # The pill fades out as the paste lands, before the caret moves.
                        self._set_state("delivering")
                        self.paste_to_cursor(cleaned_text)
                        break
                time.sleep(0.01)  # outside the lock: the queued cancel needs it
        finally:
            leftover = getattr(self, "_pending_clipboard_lock", None)
            self._pending_clipboard_lock = None
            if leftover is not None:
                try:
                    os.close(leftover)
                except OSError:
                    pass
        paste_s = time.perf_counter() - t0
        logger.success(f"Pasted ({paste_s:.2f}s)")

        warning = self._warn_about_level(levels, audio_s)
        self._record(
            audio_s,
            levels,
            level_warning=warning or None,
            streamed=streamed,
            stt_s=round(stt_s, 3),
            cleanup_engine=self.cfg.cleanup_engine if used_cleanup else None,
            cleanup_model=self.cleaner.model_id if used_cleanup and self.cleaner else None,
            mode=self.cfg.mode,
            app=app_label,
            processing_mode=processing_mode,
            cleanup_chunks=stats.get("chunks"),
            cleanup_guarded=stats.get("guarded"),
            cleanup_limited=stats.get("limited"),
            cleanup_s=round(cleanup_s, 3),
            replacements=len(fired),
            paste_s=round(paste_s, 3),
            raw=raw_text,
            clean=cleaned_text,
            outcome="pasted",
            **extra,
        )

    def _warm_stt_if_idle(self) -> None:
        """Run the speech model's idle warmup on the model-owning thread."""
        try:
            getattr(self.stt, "warm_if_idle", lambda: None)()
        except Exception as error:
            logger.warning(f"Speech model idle warmup failed: {error}")

    def _warm_stt_while_recording(self) -> None:
        """Warm a non-streaming speech model on the model-owning thread while recording."""
        if not self.warm_stt_requested.is_set() or self.processing or not self.jobs.empty():
            return
        self.warm_stt_requested.clear()
        if not (self.recording and self.shown) or self.stopping or self.stt is None:
            return
        priority.set_thread_qos(priority.QOS_USER_INTERACTIVE)
        with priority.activity("Voice2Text active dictation", latency_critical=True):
            self._warm_stt_if_idle()

    # --- the wake phrase (v2t/wake.py) -------------------------------------------------------------------------
    def _start_wake(self) -> None:
        """Listen for the wake phrase when wake.enabled, through the Mac's own microphone; stop when it is off.
        A listener already running is replaced, so a new phrase, silence or device takes effect. Under the
        lifecycle lock, as every microphone open and PortAudio re-init is, so a re-init always sees its stream."""
        with self.lifecycle_lock:
            self._start_wake_locked()

    def _wake_streams_closed(self, wait: float) -> bool:
        """Whether every listener stream is closed or closes within `wait` seconds: the one running (closed for
        the caller) and any a replaced listener is still stopping. Retired listeners are forgotten once closed."""
        deadline = time.monotonic() + wait
        if self.wake is not None and not self.wake.close_stream(wait=wait):
            return False
        still = []
        for listener in self.wake_retired:
            closer = listener.closer
            if closer is not None and closer.is_alive():
                closer.join(max(0.0, deadline - time.monotonic()))
                if closer.is_alive():
                    still.append(listener)
        self.wake_retired = still
        return not still

    def _start_wake_locked(self) -> None:
        if self.wake is not None:
            old, self.wake = self.wake, None
            old.stop()
            self.wake_retired.append(old)  # its stream may still be stopping: re-inits and shutdown wait for it
        self.wake_state = ""
        if not self.cfg.wake_enabled or self.stopping:
            return
        devices = list(sd.query_devices())
        device = wake.built_in_input(devices)
        if device is None:
            self.wake_state = "unavailable"
            logger.warning("Wake phrase: this Mac has no microphone of its own, so v2t is not listening for it")
            return
        listener = wake.Listener(
            heard=self._offer_wake,
            busy=lambda: self.recording or self.starting or self.processing or self.reloading,
            generation=lambda: self.wake_generation,
            in_call=lambda: wake.others_recording({os.getpid(), os.getppid()}),
            device=device,
            name=str(devices[device].get("name", "")) if device is not None else "",
        )
        try:
            listener.start()
        except Exception as error:
            self.wake_state = "unavailable"
            logger.error(f"Wake phrase: could not open the Mac's microphone ({error})")
            return
        self.wake, self.wake_state = listener, "listening"
        logger.info(f'Listening for "{self.cfg.wake_phrase}" through the Mac\'s own microphone')
        if self.state == "idle":
            self._set_state("idle")  # the menu's icon becomes an ear

    def _reopen_wake(self) -> None:
        """After a PortAudio re-init closed the listener's stream, start it again once nothing records (its
        device's number may have moved)."""
        if not self.wake_reopen:
            return
        with self.lifecycle_lock:
            if self.recording or self.starting or self.stopping:
                return
            self.wake_reopen = False
        self._start_wake()

    def _offer_wake(self, heard: wake.Heard) -> None:
        """From the listener's thread: the newest piece replaces any still waiting, whose audio is let go."""
        with self.wake_candidate_lock:
            older, self.wake_candidate = self.wake_candidate, heard
        if older is not None and isinstance(older.listener, wake.Listener):
            older.listener.decided(older.ended)

    def _take_wake_candidate(self) -> None:
        """On the model thread, between jobs: consider the waiting piece, unless dictation work or a settings change
        is in hand (a waiting change goes first; the piece is dropped)."""
        with self.wake_candidate_lock:
            heard, self.wake_candidate = self.wake_candidate, None
        if heard is None:
            return
        if self.reload_requested.is_set() or self.restart_requested.is_set() or not self.jobs.empty():
            if isinstance(heard.listener, wake.Listener):
                heard.listener.decided(heard.ended)
            return
        self._check_wake(heard)

    def _check_wake(self, heard: wake.Heard) -> None:
        """On the model thread: transcribe a piece the listener heard and start a hands-free dictation when it
        opens with the phrase. Nothing it hears is logged or kept unless it is the phrase."""
        listener = heard.listener if isinstance(heard.listener, wake.Listener) else self.wake
        try:
            self._consider_wake(heard)
        finally:
            if listener is not None:
                listener.decided(heard.ended)  # the audio after it need not be kept for it any more

    def _consider_wake(self, heard: wake.Heard) -> None:
        with self.lifecycle_lock:
            busy = (self.stopping or self.reloading or self.recording or self.starting or self.processing
                    or self.stt is None or self.stt_pending or self.wake is None
                    or heard.generation != self.wake_generation)  # heard before a dictation since
        if busy or wake.others_recording({os.getpid(), os.getppid()}):
            return  # a dictation in hand, or a call: its speech is not for v2t
        listener = self.wake
        if heard.listener is not None and heard.listener is not listener:
            return  # heard by a listener a settings change has since replaced: its sample counts mean nothing here
        if listener is None or listener.age_s(heard.ended) > listener.STALE_S:
            return  # behind a slow model: dropped untranscribed, so the queue drains to what was said just now
        try:
            text = self._transcribe_whole(wake.resample(heard.piece, wake.RATE, self.cfg.sample_rate))
        except Exception as error:  # one piece the model could not take: the engine, and the hotkey, go on
            logger.warning(f"Wake phrase: could not transcribe what the microphone heard ({type(error).__name__}: {error})")
            return
        if not wake.matches(text, self.cfg.wake_phrase):
            return
        logger.info(f'Heard "{self.cfg.wake_phrase}": dictating hands-free until a {self.cfg.wake_silence_s} s pause')
        if self.wake is listener:
            # it starts with the piece that held the phrase ("start dictating, buy milk" in one breath) and what came
            # after it; the phrase itself is taken off its text (_deliver)
            self._start_from_wake(heard, listener)
            if not self.recording:
                logger.warning("Heard the wake phrase but could not start the dictation (busy, or too far behind)")

    def _start_from_wake(self, heard: wake.Heard, listener: wake.Listener) -> None:
        """A hands-free dictation from the wake phrase. It records from the listener's own stream, handed over
        under the listener's lock: the piece that held the phrase, what followed it, then every block after, with no
        gap for a microphone to open and from the microphone the room's silence was measured on. It ends after
        `wake.silence_s` without speech, or on the hotkey."""
        rate = self.cfg.sample_rate

        resampler = wake.Resampler(wake.RATE, rate)  # one stream: the buffered audio, then every block, in phase

        def begin(after: np.ndarray) -> bool:  # under the listener's lock: no block slips between
            spoken = resampler(np.concatenate([heard.piece, after]))
            capture = Capture([spoken.reshape(-1, 1)])
            capture.wake_phrase = self.cfg.wake_phrase
            self.start_recording(show=True, resume=(capture, len(spoken) / rate), source=(listener, resampler))
            return self.recording

        with self.lifecycle_lock:  # the claim and the start together: a hotkey cannot start one in between
            if (self.recording or self.starting or self.processing or self.stopping
                    or heard.generation != self.wake_generation):  # a recording began while it was transcribed
                return
            if wake.others_recording({os.getpid(), os.getppid()}):
                return  # a call began while it was transcribed
            self.trigger = "wake"
            if not listener.take(heard.ended, begin, floor_db=heard.floor_db):
                return
            self.latched = True  # the hotkey stops it, as it stops a double-tap's dictation
            # against the room before the phrase: speech said since has filled the listener's level history
            self._attach_wake_meter(heard.floor_db)
            self._set_state("recording", partial=self.partial)

    def _attach_wake_meter(self, floor_db: float) -> None:
        """Silence ends this recording after wake.silence_s (`floor_db`: the room's level before it)."""
        meter = None

        def silent():  # bound to this meter: a late call never ends another recording (one restored by Undo)
            threading.Thread(target=self._wake_silence, args=(meter,), name="v2t-wake-silence", daemon=True).start()

        meter = self.wake_meter = wake.SilenceMeter(
            floor_db, self.cfg.wake_silence_s, silent, rate=self.cfg.sample_rate
        )

    def _record_from(self, source: tuple[wake.Listener, wake.Resampler], show: bool, resume) -> None:
        """Start a recording fed by the wake listener's stream instead of opening one (see _start_from_wake)."""
        listener, resampler = source
        with self.lifecycle_lock:
            if self.parked:
                self._close_stream()  # a double tap's kept stream: this recording does not use it
            self.frames = Capture(resume[0]) if resume else Capture()
            self.shown = False
            self.record_start = time.perf_counter() - (resume[1] if resume else 0)
            self.open_phases = None
            listener.forward = lambda block: self._take_block(resampler(block).reshape(-1, 1))
            with self.frames_lock:
                self.recording = True
            self.input_device, self.missing_input_notice = listener.name, ""  # the choice is not for this one
            self.cancel_requested = False
            self.current_audio = None
            self.delivered = False
            self.target_app = _frontmost_app()
            self.recording_input_id = self.default_seen_id = None  # the Mac's own: no default input to follow
            self.input_lost_at = None
            if show:
                self._show_recording()

    def _wake_silence(self, meter: wake.SilenceMeter | None = None) -> None:
        """The listener heard nothing for wake.silence_s in a dictation the phrase started: end it, if it is still
        the recording `meter` measured (checked and stopped under one hold of the lock)."""
        with self.lifecycle_lock:
            if not (self.recording and self.trigger == "wake" and self.latched):
                return
            if meter is not None and meter is not self.wake_meter:
                return  # that recording ended; this one is another (restored by Undo, or started since)
            self.latched = False
            self.wake_meter = None
            logger.info(f"{self.cfg.wake_silence_s} s of silence: stopping the dictation the wake phrase started")
            self.stop_recording()

    def process_next(self, timeout: float | None = None) -> bool:
        """Process one queued recording on the model-owning thread."""
        if self.undo_requested.is_set() and not self.processing:
            self.undo_requested.clear()
            self.undo_cancelled()
        self._warm_stt_while_recording()
        try:
            job = self.jobs.get(timeout=timeout)
        except queue.Empty:
            self._warm_stt_while_recording()
            return True
        if job is None:
            return False
        if isinstance(job, LiveTranscription):
            self.process_live(job)
        else:
            self.process_audio(*job)
        return True

    def _keep_running(self) -> bool:
        with self.lifecycle_lock:
            return not self.stopping or self.finalizing_recording or self.processing

    def paste_to_cursor(self, text: str) -> None:
        """Paste at the cursor, preserving every native pasteboard representation."""
        from AppKit import NSPasteboard
        from Quartz import CGEventPost, kCGHIDEventTap

        def command_v():
            for event in _command_v_events():
                CGEventPost(kCGHIDEventTap, event)

        self._paste(NSPasteboard.generalPasteboard(), text, command_v)

    def _paste(self, pasteboard, text: str, press) -> None:  # internal for tests
        """Puts `text` on the clipboard, `press`es Cmd+V, and brings the clipboard it replaced back
        CLIPBOARD_RESTORE_S later, unless something else has written the clipboard by then."""
        from AppKit import NSPasteboardTypeString

        with self.restore_lock:
            self.restore_clipboard()  # an earlier paste's clipboard first, so it is the one saved
            self._paste_locked(pasteboard, text, press, NSPasteboardTypeString)

    def _frontmost_pid(self) -> int | None:
        """Process ID of the currently frontmost macOS application, or None if unavailable."""
        try:
            from AppKit import NSWorkspace

            app = NSWorkspace.sharedWorkspace().frontmostApplication()
            return int(app.processIdentifier()) if app is not None else None
        except Exception:
            return None

    def _acquire_clipboard_lock(self) -> tuple[int | None, bool]:
        """Exclusive flock(2) on run/clipboard.lock shared with the Mac menu app's Recent
        dictations menu (#225), held across a paste until its clipboard restore finishes.
        Returns (fd_or_none_if_open_failed, waited). Raises RuntimeError on contention
        timeout so the clipboard is never overwritten while another owner holds it."""
        import fcntl

        # Flush our own prior paste first so we never contend with our own lock fd.
        self.restore_clipboard()

        lock_path = config.run_dir() / "clipboard.lock"
        try:
            lock_path.parent.mkdir(parents=True, exist_ok=True)
            fd = os.open(str(lock_path), os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o600)
        except OSError:
            return None, False
        deadline = time.monotonic() + CLIPBOARD_RESTORE_S + 1.0
        waited = False
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return fd, waited
            except BlockingIOError:
                waited = True
                if time.monotonic() >= deadline:
                    os.close(fd)
                    raise RuntimeError("clipboard lease timed out") from None
                time.sleep(0.025)
            except OSError:
                os.close(fd)
                return None, waited

    def _paste_locked(self, pasteboard, text: str, press, text_type) -> None:
        handed = getattr(self, "_pending_clipboard_lock", None)
        if handed is not None:
            self._pending_clipboard_lock = None
            lock_fd, waited = handed, False
            intended_pid = None
        else:
            intended_pid = self._frontmost_pid()
            lock_fd, waited = self._acquire_clipboard_lock()

        def release_lock() -> None:
            nonlocal lock_fd
            if lock_fd is not None:
                fd, lock_fd = lock_fd, None
                try:
                    os.close(fd)
                except OSError:
                    pass

        if waited and intended_pid is not None and self._frontmost_pid() != intended_pid:
            release_lock()
            raise RuntimeError("destination app changed while waiting for clipboard")

        saved = None
        for _ in range(2):
            snapshot_change = pasteboard.changeCount()
            snapshot = []
            for item in pasteboard.pasteboardItems() or []:
                values = []
                for kind in item.types():
                    data = item.dataForType_(kind)
                    if data is not None:
                        values.append((kind, data))
                snapshot.append(values)
            if pasteboard.changeCount() == snapshot_change:
                saved = snapshot
                break
        if saved is None:
            release_lock()
            raise RuntimeError("clipboard changed while preparing paste")
        dictated_change = None

        def restore():
            try:
                if dictated_change is not None and pasteboard.changeCount() != dictated_change:
                    return  # the user (or an app) wrote the clipboard since: keep theirs
                if any(kind == CONCEALED for values in saved for kind, _ in values):
                    pasteboard.prepareForNewContentsWithOptions_(THIS_MAC_ONLY)
                else:
                    pasteboard.clearContents()
                if saved:
                    pasteboard.writeObjects_(_pasteboard_items(saved))
            finally:
                release_lock()

        try:
            pasteboard.prepareForNewContentsWithOptions_(THIS_MAC_ONLY)
            pasteboard.setString_forType_("", PASSING_THROUGH)  # first: a manager may look at any moment
            if not pasteboard.setString_forType_(text, text_type):
                raise RuntimeError("could not write to the clipboard")
            dictated_change = pasteboard.changeCount()
            press()
        except BaseException:
            restore()
            raise
        timer = threading.Timer(CLIPBOARD_RESTORE_S, lambda: self.restore_clipboard(only=restore))
        self.pending_restore = (timer, restore)
        timer.start()  # not a daemon: quitting v2t right after a paste still restores the clipboard

    def restore_clipboard(self, only=None) -> None:
        """Brings back the clipboard the last paste replaced, if that is still waiting; with
        `only`, just when the one waiting is that paste's (a timer never restores a later one)."""
        with self.restore_lock:
            pending = self.pending_restore
            if pending is None or (only is not None and pending[1] is not only):
                return
            self.pending_restore = None
            timer, restore = pending
            timer.cancel()
            try:
                restore()
            except Exception as e:  # the timer's thread: a failure is logged, never raised into nothing
                logger.error(f"Could not restore the clipboard: {e}")

    def settle_clipboard(self) -> None:
        """Before this process is replaced or ends: lets the last paste's target take it, then
        brings the user's clipboard back, which an exec or a hard exit would otherwise lose."""
        with self.restore_lock:
            pending = self.pending_restore
        if pending is not None:
            pending[0].join(CLIPBOARD_RESTORE_S + 1)
            self.restore_clipboard()

    # --- run loop -----------------------------------------------------------
    # --- hotkey: hold to talk, or double-tap for hands-free -----------------
    # The microphone opens on press, but the recording only shows once the key
    # has been down for HOLD_S. A shorter press is a tap and is dropped without
    # a trace (nothing said in 0.5 s is a dictation); a press joined by another
    # key before then (Fn+arrow, Cmd+Enter) is a chord and is dropped at once,
    # and does not count as a tap. Two taps within DOUBLE_TAP_S latch the
    # recorder on; the next tap stops it and transcribes.
    HOLD_S = 0.5
    DOUBLE_TAP_S = 0.5

    def key_down(self, key):
        """The event tap's press. Everything goes to the hotkey thread in order, with
        the time it happened; the tap only decides, without waiting, whether to keep
        an Esc from the app (consume_escape needs that answer now)."""
        now = time.perf_counter()
        if getattr(key, "name", None) == "esc":
            # Nothing queued ahead: cancel now, as before the queue, so a result about to
            # be pasted sees it; the lock is held at most for a paste (0.31 s) then. A
            # held lock or a queued hotkey event means a microphone may be opening.
            doomed = self.chords_for.get(self.queued_presses, 0) > 0  # the press is a shortcut
            if (
                not self.hotkey_pending
                and not doomed
                and not self.models_loading  # the load holds the lock throughout (_finish_stt_load)
                and self.lifecycle_lock.acquire(timeout=ESC_LOCK_WAIT_S)
            ):
                try:
                    self.escape_consumed = self.escape_consumed or self._escape(now)
                finally:
                    self.lifecycle_lock.release()
                return
            if (
                not self.escape_consumed
                and self.hotkey_pending
                and not doomed
                and self._will_chord(now)
                and not (self.processing and not self.delivered)
            ):
                # Esc joins a queued press before it shows, as a shortcut would: it
                # goes to the app, and on_press drops the press as a chord (_escape)
                self._queue_chord(key, now)
                return
            if not self.escape_consumed:  # a repeat of a consumed press stays consumed
                with self.paste_gate:
                    # a queued press, or a start under way, opens a new recording whatever
                    # the last dictation left; a queued release (which may latch hands-free)
                    # counts only until a paste is decided
                    starting = (self.presses_pending > 0 or self.starting) and not doomed
                    if starting or (
                        (self.processing or ((self.recording or self.hotkey_pending > 0) and not doomed))
                        and not self.delivered
                    ):
                        self.esc_waiting += 1
                        self.escape_consumed = True
                        with self.pending_lock:  # cancel_dictation's effect, for the prediction
                            self.pred_latched, self.pred_last_tap = False, 0.0
                            self.chorded_presses.add(self.queued_presses)
                        self.key_events.put(("esc", key, now))
            return
        if key == self.hotkey and not isinstance(key, Shortcut) and hotkey_paused():
            self.paused_presses.add(key)  # Settings is recording a shortcut; drop its release too
            return
        if key != self.hotkey:
            if isinstance(self.hotkey, Shortcut):
                return  # a selected chord is already a complete shortcut
            if self._will_chord(now):
                self._queue_chord(key, now)
                return
        self._queue_key("down", key, now)

    def _queue_chord(self, key, now: float) -> None:
        """Queue a key that will cancel the queued hotkey press before it as a shortcut."""
        with self.pending_lock:
            self.chords_pending += 1
            press = self.queued_presses
            self.chorded_presses.add(press)
            self.chords_for[press] = self.chords_for.get(press, 0) + 1
            self.chord_presses.append(press)
        self.key_events.put(("chord", key, now))

    def _will_chord(self, now: float) -> bool:
        """A key that will cancel the hotkey press before it as a shortcut (on_press):
        pressed while the hotkey is still held, less than HOLD_S after its press. Once the
        key is released (a tap, or the second tap that latches hands-free), keys are typing."""
        latched = self.pred_latched if self.hotkey_pending else self.latched
        if latched or not self.hotkey_held_queued or isinstance(self.hotkey, Shortcut):
            return False
        return now - self.last_press_queued_at < self.HOLD_S

    def key_up(self, key):
        if key in self.paused_presses:
            self.paused_presses.discard(key)
            return
        if key == self.hotkey or not isinstance(self.hotkey, Shortcut):
            self._queue_key("up", key, time.perf_counter())

    def _predict_release(self, at: float) -> None:
        """on_release's outcome for a release queued now (under pending_lock)."""
        chorded = self.queued_presses in self.chorded_presses
        self.chorded_presses.discard(self.queued_presses)
        if self.pred_latched:  # the tap that stops hands-free
            self.pred_latched = False
        elif chorded:  # a shortcut, or cancelled by Esc: not a tap
            pass
        elif at - self.last_press_queued_at < self.HOLD_S:  # a tap
            if at - self.pred_last_tap < self.DOUBLE_TAP_S:
                self.pred_latched, self.pred_last_tap = True, 0.0
            else:
                self.pred_last_tap = at

    def _queue_key(self, kind: str, key, at: float) -> None:
        # whether this event counts in hotkey_pending, kept with it: a settings change may
        # swap the hotkey before the hotkey thread handles it (_apply_settings)
        counted = key == self.hotkey
        if counted:
            with self.pending_lock:
                if not self.hotkey_pending and not self.esc_waiting:  # nothing queued: start from the real state
                    self.pred_latched, self.pred_last_tap = self.latched, self.last_tap_at
                    if self.chorded:
                        self.chorded_presses.add(self.queued_presses)
                if kind == "up":
                    self._predict_release(at)
                self.hotkey_pending += 1  # until the hotkey thread has handled it
                self.presses_pending += kind == "down"
                if kind == "down":
                    counted, heard = self.releases()
                    # a press with no release before it: that one was lost, or this is it, read as a press
                    self.unheard_at_press = counted - heard - self.hotkey_held_queued
                    self.found_missed = 0
                self.hotkey_held_queued = kind == "down"
                if kind == "down":
                    self.last_press_queued_at = at
                    self.queued_presses += 1
        self.key_events.put((kind, key, at, counted))

    def _handle_key_event(self, kind: str, key, at, counted: bool | None = None) -> None:
        try:
            if kind == "esc":
                try:
                    self._escape(at, kept=True)
                    # a swallowed Esc forgets the tap history even when nothing was left to
                    # cancel, as the prediction did when it was queued (key_down)
                    with self.lifecycle_lock:
                        self.last_tap_at = 0.0
                finally:
                    with self.paste_gate:
                        self.esc_waiting -= 1
            elif kind == "undo":
                self.request_undo()
            elif kind == "unpark":
                self._expire_park(key)
            elif kind == "hold":
                if key == self.press_seq:  # still the press that started this timer
                    self._show_recording()
            elif kind in ("down", "chord"):
                self.on_press(key, at=at)
            else:
                self.on_release(key, at=at)
        except Exception:
            logger.exception("Hotkey handling failed")
        finally:
            if kind == "chord":
                with self.pending_lock:
                    self.chords_pending -= 1
                    press = self.chord_presses.popleft()
                    self.chords_for[press] -= 1
                    if not self.chords_for[press]:
                        del self.chords_for[press]
            if kind in ("down", "up") and (key == self.hotkey if counted is None else counted):
                with self.pending_lock:
                    self.hotkey_pending -= 1
                    self.presses_pending -= kind == "down"

    def _hotkey_loop(self) -> None:
        priority.set_thread_qos(priority.QOS_USER_INTERACTIVE)
        looked = 0.0
        while True:
            try:
                event = self.key_events.get(timeout=HELD_CHECK_S if self.hotkey_held_queued else None)
            except queue.Empty:
                pass
            else:
                self._handle_key_event(*event)
            if self.hotkey_held_queued and time.perf_counter() - looked >= HELD_CHECK_S:  # typing does not put it off
                looked = time.perf_counter()
                self._release_if_missed()

    def _release_if_missed(self) -> None:
        """Let go of a hotkey that is up though macOS never said so: twice in a row, macOS has it up and has counted a
        release that the listener was not given. Up alone is not enough: a key another app posts beside the hotkey
        does that too (_hotkey_is_up), and would cut the dictation short."""
        missed = False
        if _hotkey_is_up(self.hotkey):
            counted, _ = self.releases()
            time.sleep(HELD_SETTLE_S)
            _, heard = self.releases()
            missed = counted - heard > self.unheard_at_press
        self.found_missed = self.found_missed + 1 if missed else 0
        if self.found_missed == 2:
            logger.warning("macOS did not tell that the hotkey was let go; letting go of it")
            self.key_up(self.hotkey)

    def _start_hotkey_thread(self) -> None:
        self.hotkey_thread = threading.Thread(target=self._hotkey_loop, name="v2t-hotkey", daemon=True)
        self.hotkey_thread.start()

    def _unshown_press(self, at: float) -> bool:
        """A hotkey press still within HOLD_S of going down, its recording not shown yet:
        another key now makes it a shortcut, not a dictation."""
        return (not isinstance(self.hotkey, Shortcut) and self.recording and not self.shown
                and not self.latched and at - self.press_at < self.HOLD_S)

    def _escape(self, at: float, kept: bool = False) -> bool:
        """Esc; True when it was the dictation's, so the app does not get it.

        During a press not shown yet, Esc is a key like any other: Fn+Esc or Option+Esc is
        a shortcut, and Fn brushed on the way to Esc is not a dictation, so the press is
        dropped as a chord and Esc goes to the app. It used to cancel the press as a
        dictation: Esc was swallowed, "Cancelled" flashed, the last dictation's Undo was
        replaced by a split second of silence, and Cmd+Z was taken for 5 s.

        `kept`: the event tap already kept this Esc from the app (key_down), so it cancels
        whatever is there, as the app will not see it.
        """
        with self.lifecycle_lock:
            if not kept and self._unshown_press(at):
                self.chorded = True  # its release is not a tap
                self.cancel_recording()
                return False
            if self.recording and not self.shown and not self.latched:
                # held past HOLD_S, its timer not run yet (a slow microphone): a dictation,
                # shown first as on_release does, which also withdraws an old Undo
                self._show_recording()
            return self.cancel_dictation()

    def on_press(self, key, at: float | None = None):
        if getattr(key, "name", None) == "esc":
            now = time.perf_counter() if at is None else at
            self.escape_consumed = self.escape_consumed or self._escape(now)
            return
        if key != self.hotkey:
            if self.recording and not self.shown and not self.latched:
                if at is not None and at - self.press_at >= self.HOLD_S:
                    # pressed after the hold showed, by its time, though the hold timer
                    # has not run yet (the microphone opened slowly): typing while holding
                    self._show_recording()
                else:
                    self.chorded = True
                    self.cancel_recording()
            return
        with self.lifecycle_lock:  # a dictation the phrase is starting finishes first, and is latched by then
            if self.latched:
                return
            self.press_at = time.perf_counter() if at is None else at
            self.press_seq += 1
            self.chorded = False
            previous, generation = self.trigger, self.wake_generation
            self.trigger = "hold"
            self.start_recording(show=False)
            if not (self.recording and self.wake_generation != generation):
                self.trigger = previous  # refused (a dictation still being transcribed keeps its own trigger)
        if self.recording:
            # from the press, not from when the microphone finished opening
            if at is None:
                self.hold_timer = threading.Timer(self.HOLD_S, self._show_recording)
            else:
                # from the press, not from when the microphone finished opening; and
                # through the queue, so a release or chord already waiting there wins
                hold = max(0.0, self.HOLD_S - (time.perf_counter() - at))
                seq = self.press_seq
                self.hold_timer = threading.Timer(hold, lambda: self.key_events.put(("hold", seq, None)))
            self.hold_timer.daemon = True
            self.hold_timer.start()

    def on_release(self, key, at: float | None = None):
        if key != self.hotkey:
            return
        now = time.perf_counter() if at is None else at
        if self.latched:
            self.latched = False
            self.stop_recording()
            return
        if self.chorded:
            self.chorded = False
            return
        if now - self.press_at >= self.HOLD_S:
            # a hold whose timer had not run yet (the microphone opened slowly) is a
            # dictation all the same: shown first, which also withdraws an old Undo
            self._show_recording()
            self.stop_recording()
            return
        if now - self.last_tap_at < self.DOUBLE_TAP_S:
            self.last_tap_at = 0.0
            self.trigger = "latched"
            if self.recording:
                # the second press is already recording: keep its stream and audio
                self._cancel_hold_timer()
                self._show_recording()
            else:  # its microphone did not open: try once more
                self.start_recording()
            self.latched = self.recording
            if self.latched:
                logger.info("Recording hands-free — tap the hotkey again to stop")
                self._set_state("recording", partial=self.partial)  # the window learns it is hands-free
        else:
            self.cancel_recording(park=True, at=at)
            self.last_tap_at = now

    def consume_escape(self, released: bool) -> bool:
        """Keep repeats and release suppressed for the same physical press."""
        consumed = self.escape_consumed
        if released:
            self.escape_consumed = False
        return consumed

    def _cancel_hold_timer(self) -> None:
        if self.hold_timer is not None:
            self.hold_timer.cancel()
            self.hold_timer = None

    def cancel_recording(self, park: bool = False, at: float | None = None):
        """Drop an in-progress recording without transcribing it. With `park` (a tap,
        released at `at`) the stream stays open for a second tap (_park_stream)."""
        with self.lifecycle_lock:
            self._cancel_hold_timer()
            if not self.recording:
                return
            self._end_capture()
            self._drop_unfinished(self.frames)
            self.frames = []
            if self.live is not None:
                live, self.live = self.live, None
                live.cancel()
            if park:
                self._park_stream(at)
            else:
                self._close_stream()
            self._restore_media()
            self._set_state("cancelled" if self.cancelled_audio else "idle")
            if self.cancelled_audio:
                self._offer_undo()

    def cancel_dictation(self) -> bool:
        """Esc stops capture immediately and makes any in-flight result inert."""
        with self.lifecycle_lock:
            if self.delivered or not (self.recording or self.processing):
                return False
            if self.cancel_requested:
                return True
            self._cancel_hold_timer()
            self.cancel_requested = True
            self.latched = False
            self.chorded = True  # the outstanding Fn release cannot latch/start
            self.last_tap_at = 0.0
            if self.recording:
                duration = time.perf_counter() - self.record_start
                self._end_capture()
                self._close_stream()
                self.cancelled_audio = (Capture(self.frames), duration)
                self._drop_unfinished(self.frames)
                self.frames = []
                if self.live is not None:
                    live, self.live = self.live, None
                    self.cancelled_job = live
                    self.processing = True  # drain it before using the same model again
                    live.cancel()
            else:
                self.cancelled_audio = self.current_audio
            self._restore_media()
            self._set_state("cancelled")
            self._offer_undo()
            return True

    def _offer_undo(self, seconds: float = UNDO_WINDOW_S) -> None:
        """(Re)start the window in which the cancelled dictation can come back."""
        self._withdraw_undo()
        self.undo_timer = threading.Timer(seconds, self._expire_undo)
        self.undo_timer.daemon = True
        self.undo_timer.start()

    def _withdraw_undo(self) -> None:
        if self.undo_timer is not None:
            self.undo_timer.cancel()
            self.undo_timer = None

    def _expire_undo(self) -> None:
        """The window closed: drop the held audio and put the pill away."""
        with self.lifecycle_lock:
            self.undo_timer = None
            if self.recording or self.cancelled_audio is None or self.stopping:
                return
            if self.processing:  # the cancelled job is still draining: look again
                self._offer_undo(0.5)
                return
            self.cancelled_audio = None
            self.cancel_requested = False
            self._set_state("idle")

    def take_undo_shortcut(self, released: bool) -> bool:
        """Cmd+Z while a cancelled dictation is recoverable: undo it, and keep
        the key (repeats and key-up included) from reaching the app."""
        if released:
            taken, self.undo_key_down = self.undo_key_down, False
            return taken
        if self.undo_key_down:
            return True
        # On the event tap, so no lock (it can be held while a microphone opens). A
        # recording not shown yet is a hotkey press that the Z chord cancels (Command as
        # the hotkey), so it does not count, and the undo is queued behind that cancel.
        # An Esc still queued (a slow microphone start) offers its Undo once handled, so
        # it counts already, and the undo waits behind it in the queue.
        offered = self.esc_waiting > 0 or (self.undo_timer is not None and not (self.recording and self.shown))
        if offered:
            self.undo_key_down = True
            self.key_events.put(("undo", None, None))
        return offered

    def request_undo(self, _signum=None, _frame=None) -> None:
        # A signal only requests work; opening the microphone belongs to the
        # model-owning loop, after any cancelled inference has returned.
        self.undo_requested.set()

    def undo_cancelled(self) -> None:
        with self.lifecycle_lock:
            if self.stopping or self.processing or not self.cancelled_audio:
                return
            # a wake dictation brought back stays one (history's trigger), and keeps its phrase off the text
            self.trigger = "wake" if getattr(self.cancelled_audio[0], "wake_phrase", None) else "latched"
            self.start_recording(resume=self.cancelled_audio)
            self.latched = self.recording
            # silence still ends it when it records from the microphone the room was measured on; from another
            # (a headset), whose room level is unknown, it ends on the hotkey, as a double tap's dictation does
            if (self.latched and self.trigger == "wake" and self.wake is not None
                    and self.input_device == self.wake.name):
                self._attach_wake_meter(self.wake.floor_db())
            if self.latched:  # the status start_recording wrote said hands_free false
                self._set_state("recording", partial=self.partial)

    def refresh_dictionary(self) -> None:
        """Re-read dictionary.txt when it changed, so edits apply without a restart."""
        mtime = config.dictionary_mtime()
        if mtime == self.dictionary_mtime:
            return
        self.dictionary_mtime = mtime
        self.vocabulary, self.replacements = config.read_dictionary()
        if self.cleaner is not None:
            self.cleaner.vocabulary = tuple(self.vocabulary)
        self._favour_dictionary()
        logger.info(
            f"Dictionary: {len(self.vocabulary)} terms, {len(self.replacements)} replacements"
        )

    def _favour_dictionary(self) -> None:
        backends.favour_dictionary(
            self.stt, self.cfg.favour_dictionary, self.vocabulary, self.replacements
        )

    def _load_preview(self):
        """Nemotron's streaming models for the live preview, warmed up; None (the
        backend previews instead) when they cannot load, since it is display only."""
        from . import nemotron

        t0 = time.perf_counter()
        try:
            stream = nemotron.NemotronStream(language=self.cfg.preview_language)
            stream.transcribe(np.zeros(2 * self.cfg.sample_rate, dtype=np.float32))
        except Exception as error:
            logger.warning(f"Nemotron preview off, the backend previews instead: {error}")
            return None
        logger.success(
            f"Nemotron preview ready ({time.perf_counter() - t0:.1f}s, "
            f"language {self.cfg.preview_language})"
        )
        return stream

    def warmup(self):
        """Load what a dictation needs before the hotkey goes live: the dictionary, the
        speech model and Nemotron's preview. The cleanup model loads once the hotkey is
        live, in _load_deferred_cleanup, while the first dictation can already record (#212).
        So does Core ML's speech model, in _load_deferred_stt, once a helper process has
        prepared it (#244)."""
        self.refresh_dictionary()
        self.stt_pending = self._prime_stt()
        if not self.stt_pending:
            self._load_stt()
            self._load_preview_if_on()
        self.cleanup_pending = self.cfg.cleanup_enabled

    def _load_preview_if_on(self) -> None:
        if self.cfg.preview == "nemotron" and self.can_stream():
            self.preview = self._load_preview()

    def _prime_stt(self) -> bool:
        """Start a helper process that loads Core ML's speech model once, so the engine's
        own load reads Core ML's cache; True when it started.

        When macOS has emptied that cache, Core ML prepares the encoder for the Neural
        Engine again, 12 to 28 s in v2t.log (10 of 21 starts, 6 Nov to 26 Nov), in one call
        that holds Python's GIL throughout: in this process no other thread (the hotkey,
        the audio callback) could run (#244). In a helper it holds only the helper, and the
        hotkey works meanwhile. From the cache the load takes about 0.3 s."""
        if self.cfg.backend != "parakeet-coreml":
            return False
        try:
            self.stt_primer = subprocess.Popen(
                [sys.executable, "-c", STT_PRIMER, self.cfg.stt_model,
                 self.cfg.preview_language if self.cfg.preview == "nemotron" else ""],
                stdin=subprocess.DEVNULL,  # stdout and stderr: v2t.log, as this process's
            )
        except OSError as error:
            logger.warning(f"Could not start the helper that prepares the speech model ({error})")
            return False
        logger.info(
            f"Preparing the speech model in a helper process (pid {self.stt_primer.pid}); "
            "the hotkey works meanwhile"
        )
        return True

    def _load_deferred_stt(self) -> None:
        """Load the speech model warmup left for later, once the helper has prepared it, on
        the model-owning thread with the hotkey already live (#244). A dictation released
        meanwhile waits in the job queue; the load itself waits for no recording to be
        open, since Core ML's load holds the GIL and would stall the audio callback. A
        failed load stops the engine, as it did when the load came before the hotkey, and
        keeps the dictations in hand first."""
        if not self.stt_pending:
            return
        try:
            self._finish_stt_load()
        except (Exception, SystemExit) as error:
            if self.stop_exit:
                raise  # a Stop during the load (_handle_signal): exit now, not a failed load
            self._keep_dictations_without_stt(error)
            raise

    def _keep_dictations_without_stt(self, error: BaseException) -> None:
        """The deferred speech model load failed with the hotkey already live: refuse new
        recordings, end one in progress as if released, and keep each dictation in hand in
        history (an error outcome) and its audio in last-recording.wav, for
        `v2t transcribe` once the model loads (#244). Nothing can be transcribed."""
        logger.error(f"The speech model did not load ({error}); keeping the dictations in hand")
        with self.lifecycle_lock:
            self.stopping = True  # start_recording refuses from here
        self.stop_recording()
        while True:
            try:
                job = self.jobs.get_nowait()
            except queue.Empty:
                break
            if not isinstance(job, tuple):  # the shutdown sentinel; no streamed jobs without a model
                continue
            frames, duration = job
            self.job_frames = frames
            self._job_target_apps.pop(id(frames), None)
            self.kept_audio = None
            self.kept_audio_ts = None
            audio = self._measured_audio(frames)
            self._keep_audio(audio)
            self._record(duration, audio_levels(audio, self.cfg.sample_rate),
                         outcome=f"error: speech model failed to load: {error}")
            self._drop_unfinished(frames)
        self.processing = False
        self.current_audio = None

    def _finish_stt_load(self) -> None:
        began = time.perf_counter()
        code = self.stt_primer.wait()
        self.stt_primer = None
        if code:
            logger.warning(f"The helper that prepares the speech model exited with {code}; loading it here")
        else:
            logger.info(f"The helper prepared the speech model in {time.perf_counter() - began:.1f}s")
        while True:
            with self.lifecycle_lock:  # start_recording takes it: no recording opens during the load
                if not (self.recording or self.starting):
                    # Esc skips the lock meanwhile and goes the queued way (key_down): no
                    # recording is open, and waiting ESC_LOCK_WAIT_S for a lock held for
                    # the whole load held up the event tap, and every key, on each Esc
                    self.models_loading = True
                    try:
                        self._load_stt(announce=False)
                        self._load_preview_if_on()  # Nemotron is Core ML too: same guard
                    finally:
                        self.models_loading = False
                    break
            time.sleep(0.05)
        from . import LOADING_STARTED

        logger.info(f"Speech model ready {time.perf_counter() - LOADING_STARTED:.1f}s after v2t began loading")
        with self.lifecycle_lock:
            self.stt_pending = False
            if not self.jobs.empty() and self.cleanup_pending:
                self._set_state("loading-cleanup")  # the dictation in hand now waits for that
            elif self.state == "idle":  # nothing in hand: the menu's Ready loses "loading"
                self._set_state("idle")

    def _load_deferred_cleanup(self) -> None:
        """Load the cleanup model warmup left for later, on the model-owning thread with
        the hotkey already live (#212). A dictation released meanwhile waits in the job
        queue behind this load, so it is never pasted uncleaned; one still recording is
        decoded when the load is done. A failed load stops the engine, as it did when the
        load came before the hotkey."""
        if not self.cleanup_pending:
            return
        try:
            self._load_cleanup(announce=False)
        except (Exception, SystemExit) as error:
            if self.stop_exit:
                raise  # a Stop during the load (_handle_signal): exit now, not a failed load
            self._keep_dictations_without_cleanup(error)
            raise
        with self.lifecycle_lock:
            self.cleanup_pending = False
            if self.state == "idle":  # nothing in hand: the menu's Ready loses "loading"
                self._set_state("idle")

    def _load_stt(self, announce: bool = True) -> None:
        """Load the speech model and run a second of silence through it; with `announce`,
        the status says "loading-stt" meanwhile (not once the hotkey is live, #244)."""
        logger.info("Loading transcription model...")
        if announce:
            self._set_state("loading-stt")
        t0 = time.perf_counter()
        self.stt = backends.make_stt(self.cfg.backend, self.cfg.stt_model)
        self.short_windows = backends.add_short_windows(self.stt)
        self._favour_dictionary()
        # one second of silence through the path dictations take
        self._transcribe_whole(np.zeros(self.cfg.sample_rate, dtype=np.float32))
        logger.success(f"{self.cfg.backend} ready ({time.perf_counter() - t0:.1f}s)")
        if self.can_stream():
            logger.info("Transcribing while the hotkey is held, in pieces")
        else:
            logger.info(
                f"Transcribing after release: {self.cfg.backend} has no piece decoder"
                if not getattr(self.stt, "streaming", False)
                else f"Transcribing after release: audio.sample_rate must be {self.stt.sample_rate}"
            )

    def _add_short_window(self) -> None:
        """Give the speech model its next shorter window once a helper process has prepared it,
        between dictations: the 15 s window takes them all meanwhile, with the same words. The
        load reads Core ML's cache in a fraction of a second, but holds the GIL (#244)."""
        if self.short_windows is None or not self.short_windows.ready():
            return
        with self.lifecycle_lock:
            if self.recording or self.starting or self.processing or self.hotkey_pending or not self.jobs.empty():
                return
            self.models_loading = True
            try:
                self.short_windows.add()
            finally:
                self.models_loading = False

    def _stop_short_windows(self) -> None:
        if self.short_windows is not None:
            self.short_windows.close()
            self.short_windows = None

    def _keep_dictations_without_cleanup(self, error: BaseException) -> None:
        """The deferred cleanup load failed with the hotkey already live: refuse new
        recordings, end one in progress as if released, and run every dictation in hand
        through transcription, so each lands in history (raw text, an error outcome) and
        keeps its audio instead of being dropped with the engine. Nothing is pasted:
        uncleaned text never is (#212)."""
        logger.error(f"The cleanup model did not load ({error}); keeping the dictations in hand")
        self.cleanup_failed = f"cleanup model failed to load: {error}"
        with self.lifecycle_lock:
            self.stopping = True  # start_recording refuses from here
        self.stop_recording()
        self._load_deferred_stt()  # still with its helper (#244): the dictations need it
        while self.process_next(timeout=0) and not self.jobs.empty():
            pass

    def _load_cleanup(self, announce: bool = True) -> None:
        """Load the cleanup model and clean one word with it; with `announce`, the
        status says "loading-cleanup" meanwhile (a settings change, not a start)."""
        if announce:
            self._set_state("loading-cleanup")
        t0 = time.perf_counter()
        self.cleaner = backends.make_cleanup(
            self.cfg.cleanup_engine, self.cfg.cleanup_model, self.cfg.ollama_url
        )
        self.cleaner.vocabulary = tuple(self.vocabulary)
        try:
            self.cleaner.cleanup("hi", self.cfg.mode)
            logger.success(
                f"cleanup ({self.cfg.cleanup_engine}) ready ({time.perf_counter() - t0:.1f}s)"
            )
        except Exception as e:
            logger.warning(
                f"cleanup warmup failed ({e}); will retry per transcription"
            )

    def run(self):
        # Before the lock: the menu signals whichever process holds it, and an
        # unhandled SIGHUP would kill a replacement that has not set this yet.
        signal.signal(signal.SIGHUP, self.request_reload)
        signal.signal(signal.SIGUSR2, self.request_restart)
        try:
            self.instance_lock = config.acquire_instance_lock()
        except BlockingIOError:
            logger.error("v2t already running. Stop it first: v2t stop")
            sys.exit(1)
        config.clear_last_error()
        config.ensure_dirs()
        priority.set_important_io()
        priority.set_thread_qos(priority.QOS_USER_INITIATED)
        started = time.perf_counter()
        self.hotkey = _resolve_hotkey(self.cfg.hotkey)
        # the hotkey library loads the Quartz bindings: 0.15 s warm, 4.5 s on a start that
        # compiled their bytecode, the one part of a start the log did not name yet (#244)
        logger.info(f"import pynput {time.perf_counter() - started:.1f}s")
        self._start_shutdown_watcher()
        signal.signal(signal.SIGTERM, self._handle_signal)
        signal.signal(signal.SIGINT, self._handle_signal)
        signal.signal(signal.SIGUSR1, self.request_undo)
        try:
            self._engine_activity = priority.begin_activity("Voice2Text push-to-talk engine")
            self._drop_kept_audio()
            self.cut_off = unfinished.left()
            self.warmup()
            self.startup_complete = True
            self._set_state("idle")
            from . import LOADING_STARTED

            logger.info(f"Ready {time.perf_counter() - LOADING_STARTED:.1f}s after v2t began loading")
            logger.info(f"Voice-to-Text — {self.cfg.backend} · {self.cfg.mode}")
            if self.cfg.pause_music:
                logger.info("Pause Music — on")
            logger.info(
                f"Hold {self.cfg.hotkey} to record, release to transcribe and paste; "
                f"double-tap it for hands-free, tap again to stop. Ctrl+C to quit."
            )
            if self.cfg.hotkey == "fn" and (warning := globe_key_warning()):
                logger.warning(warning)
            self._start_hotkey_thread()
            with _listener(
                self.key_down, self.key_up, self.consume_escape, self.take_undo_shortcut,
                current_hotkey=lambda: self.hotkey, paused=hotkey_paused,
            ) as listener:
                self.releases = getattr(listener, "releases", self.releases)
                # with the hotkey live: the first dictation records while these load (#212,
                # #244); the cleanup model loads while the helper prepares the speech model
                self._load_deferred_cleanup()
                self._load_deferred_stt()
                self._start_wake()  # it transcribes with the speech model, now loaded
                priority.set_thread_qos(priority.QOS_USER_INTERACTIVE)
                while listener.is_alive() and self._keep_running():
                    if not self.process_next(timeout=0.25):
                        break
                    self._add_short_window()
                    self._recover_unfinished()
                    self._check_input()
                    self._reopen_wake()
                    self._take_wake_candidate()
                    self._keep_hotkey_on(listener)
                    if self._should_restart_for_microphone():
                        self._restart_for_microphone()
                    if self._begin_reload():
                        if self.restart_requested.is_set():
                            self._reload()
                        else:
                            self._apply_settings()
                if not self.stopping and not listener.is_alive():
                    raise RuntimeError("global hotkey listener stopped unexpectedly")
        except KeyboardInterrupt:
            logger.info("Shutting down...")
        except SystemExit as error:
            if error.code not in (None, 0):
                self.failed = True
                config.write_last_error(f"v2t stopped with an error: {error}")
            raise
        except Exception as error:
            self.failed = True
            config.write_last_error(f"v2t stopped with an error: {error}")
            raise
        finally:
            self.shutdown()

    def _keep_hotkey_on(self, listener) -> None:
        """Turn the hotkey listener back on if macOS turned it off, and say so once if it does not stay on: without
        that, v2t looked ready for a day while no key reached it."""
        if getattr(listener, "ensure_enabled", lambda: True)():
            if self.hotkey_off_checks >= HOTKEY_OFF_CHECKS:
                logger.info("The hotkey listener is on again")
                if self.state == "error" and self.error == HOTKEY_OFF:  # another error stays
                    self._set_state("idle")
            self.hotkey_off_checks = 0
            return
        self.hotkey_off_checks += 1
        if self.hotkey_off_checks == 1:
            logger.warning("The hotkey listener was off; turned it back on")
        elif self.hotkey_off_checks == HOTKEY_OFF_CHECKS:
            logger.error(f"The hotkey listener does not stay on. {HOTKEY_OFF}")
            _notify("v2t: the hotkey does not work", HOTKEY_OFF)
        if self.hotkey_off_checks >= HOTKEY_OFF_CHECKS and self.state == "idle":
            self._set_state("error", HOTKEY_OFF)

    def _handle_signal(self, signum=None, _frame=None):
        if self.stopping:
            if signum == signal.SIGINT:
                self.stop_exit = True
                raise SystemExit(0)
            return
        self.stopping = True
        if self.shutdown_write_fd is not None:
            try:
                os.write(self.shutdown_write_fd, b"\0")
            except OSError:
                pass
        if (
            # still loading, at start (the cleanup model included, #212) or in a settings
            # change: stop now, not after the load. A recording in progress is dropped, as
            # any Stop mid-recording drops it; a released one (processing) is pasted first.
            (not self.startup_complete or self.reloading or self.cleanup_pending or self.stt_pending)
            and not self.finalizing_recording
            and not self.processing
        ):
            self.stop_exit = True
            raise SystemExit(0)

    def shutdown(self) -> None:
        self.stopping = True
        if self.shutdown_write_fd is not None:
            try:
                os.write(self.shutdown_write_fd, b"\0")
            except OSError:
                pass
        if self.shutdown_watcher is not None:
            self.shutdown_watcher.join()
        if self.stt_primer is not None and self.stt_primer.poll() is None:
            self.stt_primer.kill()  # a Stop while it prepares: nothing will use its work
            self.stt_primer.wait()
        self._stop_short_windows()
        self._set_state("stopping")
        self.jobs.put(None)
        with self.lifecycle_lock:
            self._cancel_hold_timer()
            self._end_capture()
            if not self.failed:  # asked to stop: a recording in progress is dropped, as before
                self._drop_unfinished(self.frames)
            elif (saving := getattr(self.frames, "saving", None)) is not None:
                saving.finish()
                saving.thread.join(2)  # all of it, for the next start
            if self.live is not None:
                live, self.live = self.live, None
                live.cancel()
        self._close_stream()
        with self.lifecycle_lock:
            if self.wake is not None:
                self.wake.stop()
            wake_free = self._wake_streams_closed(MIC_STUCK_S)
        # either microphone stuck stopping (PortAudio#1174): exit without the teardown that would wait on it
        mic_free = self._await_mic_closed(MIC_STUCK_S) and wake_free
        self._restore_media()
        self._clear_status()
        getattr(self.stt, "close", lambda: None)()
        priority.end_activity(self._engine_activity)
        self._engine_activity = None
        for fd in (self.shutdown_read_fd, self.shutdown_write_fd):
            if fd is not None:
                os.close(fd)
        self.shutdown_read_fd = self.shutdown_write_fd = None
        if self.instance_lock is not None:
            self.instance_lock.close()
            self.instance_lock = None
        if not mic_free:
            # sounddevice's exit hook terminates PortAudio, which would wait on the
            # deadlocked CoreAudio lock forever and keep the microphone held.
            logger.warning("Microphone stop still stuck; exiting without PortAudio teardown")
            self.settle_clipboard()
            sys.stdout.flush()
            sys.stderr.flush()
            os._exit(0)


if __name__ == "__main__":
    # Logic here needs audio + MLX; pure helpers/tests live in backends.py & config.py.
    print("app.py: import OK")
