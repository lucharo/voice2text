"""held.py <engine name> <key>: the engine's own key listener and hotkey thread with a stand-in recording. Counts holds
that end with the key, end early, or never end, with nothing beside, with typing beside, and with the release lost."""
import sys, threading, time, types, os, subprocess, signal
from unittest import mock
import Quartz as Q
from v2t import app, config
name, key = sys.argv[1:]
KEYS = {"fn": (63, 0x800000), "cmd_r": (54, 0x100010), "alt_r": (61, 0x80040), "ctrl+m": (46, 0x40001)}
code, flags = KEYS[key]; HID = Q.kCGEventSourceStateHIDSystemState; source = Q.CGEventSourceCreate(HID)
config.ensure_dirs(); app.logger.remove(); log = []; app.logger.add(lambda m: log.append(m.record["message"]))
voice = app.VoiceToText(config.Config(cleanup_enabled=False, hotkey=key)); voice.hotkey = app._resolve_hotkey(key)
ends, starts = [], []
def start(show=True, **_): voice.recording, voice.shown = True, show; starts.append(time.time())
def end(*_a, **_k):
    if voice.recording: ends.append(time.time())
    voice.recording = voice.shown = False
voice.start_recording, voice.stop_recording, voice.cancel_recording = start, end, end
voice._show_recording = lambda: setattr(voice, "shown", True)
voice._start_hotkey_thread()
options = dict(current_hotkey=lambda: voice.hotkey)
try: listener = app._listener(voice.key_down, voice.key_up, voice.consume_escape, voice.take_undo_shortcut, paused=app.hotkey_paused, **options)
except TypeError: listener = app._listener(voice.key_down, voice.key_up, voice.consume_escape, voice.take_undo_shortcut, **options)
if hasattr(listener, "unheard"): voice.unheard = listener.unheard
listener.start(); listener.wait(); time.sleep(0.5)
def post(k, down, f, modifier=False, src=None):
    e = Q.CGEventCreateKeyboardEvent(src, k, down)
    if modifier: Q.CGEventSetType(e, Q.kCGEventFlagsChanged)
    Q.CGEventSetFlags(e, f); Q.CGEventPost(Q.kCGHIDEventTap, e)
def hotkey(down):
    if key == "ctrl+m":
        if down: post(59, True, flags, True, source); time.sleep(.02); post(code, True, flags, False, source)
        else: post(code, False, flags, False, source); time.sleep(.02); post(59, False, 0, True, source)
    else: post(code, down, flags if down else 0, True, source)
def beside():
    for k, f in ((0, 0), (9, Q.kCGEventFlagMaskCommand)): post(k, True, f); post(k, False, f)
def tap(on): Q.CGEventTapEnable(listener._v2t_tap, on)
def clear():
    if voice.recording: hotkey(True); time.sleep(.1); hotkey(False); time.sleep(.2)
    if voice.recording: end()
    voice.latched = voice.chorded = False; voice.last_tap_at = 0.0; time.sleep(.55)
def trial(hold, typing=False, lose=None, wait=1.2):
    starts.clear(); ends.clear(); hotkey(True); t0 = time.time(); time.sleep(.6)
    while time.time() < t0 + hold - .1: typing and beside(); time.sleep(.1)
    if lose: tap(False)
    time.sleep(.05); hotkey(False); up = time.time()
    if lose == "typed after": time.sleep(.05); tap(True); [(beside(), time.sleep(.08)) for _ in range(8)]
    elif lose == "back": time.sleep(.05); tap(True)
    while voice.recording and time.time() < up + wait: time.sleep(.01)
    if lose == "off": tap(True)
    r = "no start" if not starts else "stuck" if voice.recording or not ends else "early" if ends[0] < up - .06 else "late" if ends[0] > up + .15 else "with the key"
    delay = ends[0] - up if ends else None; clear(); return r, delay
def run(what, n, **k):
    got = [trial(**k) for _ in range(n)]; c = {}
    for r, _ in got: c[r] = c.get(r, 0) + 1
    d = [d for _, d in got if d is not None]
    print(f"SAY {name} {key} | {what}: {c}, ended {min(d):.2f} to {max(d):.2f} s after the release" if d else f"SAY {name} {key} | {what}: {c}", flush=True)
run("plain holds", 12, hold=.8)
run("typing and pasting beside it, 3 s", 4, hold=3, typing=True)
run("release while the listener was off, on again at once", 6, hold=.9, lose="back")
run("the same, typing goes on", 4, hold=.9, lose="typed after")
run("the same, listener stays off", 4, hold=.9, lose="off")
starts.clear(); ends.clear()
for _ in range(2): hotkey(True); time.sleep(.08); hotkey(False); time.sleep(.08)
ends.clear(); time.sleep(1); beside(); time.sleep(1.5); on = voice.recording and voice.latched
hotkey(True); time.sleep(.08); hotkey(False); time.sleep(.3)
print(f"SAY {name} {key} | hands-free: still on after 2.5 s {bool(on)}, a tap ended it {not voice.recording}", flush=True); clear()
n = len(log); starts.clear(); ends.clear()  # the whole engine stands still over the release, so macOS itself turns the listener off
me = os.getpid(); child = subprocess.Popen([sys.executable, __file__.replace("held.py", "still.py"), str(me), key]); child.wait()
time.sleep(1.5); print(f"SAY {name} {key} | stood still 3 s over the release: {'stuck' if voice.recording else 'ended'}, starts {len(starts)}", flush=True); clear()
seen = {}
for m in log:
    if "listener" in m or "did not tell" in m: seen[m[:80]] = seen.get(m[:80], 0) + 1
print(f"SAY {name} {key} | log {seen}", flush=True); os._exit(0)
