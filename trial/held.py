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
try: listener = app._listener(voice.key_down, voice.key_up, voice.consume_escape, voice.take_undo_shortcut, paused=getattr(app, "hotkey_paused", None), current_hotkey=lambda: voice.hotkey)
except TypeError: listener = app._listener(voice.key_down, voice.key_up, voice.consume_escape, voice.take_undo_shortcut)
if hasattr(listener, "releases"): voice.releases = listener.releases
swallow, keep_off, enable, handle = False, False, Q.CGEventTapEnable, listener._handle_message
def turn(tap, on): enable(tap, on and not keep_off)  # keep_off: macOS keeps the listener off, as over a real loss
Q.CGEventTapEnable = turn
def handled(proxy, kind, event, *rest):  # swallow: the listener is on, and the hotkey's release never reaches it
    if swallow and kind in (11, 12) and Q.CGEventGetIntegerValueField(event, 9) in (code, 59): return
    return handle(proxy, kind, event, *rest)
listener._handle_message = handled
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
def clear():
    if voice.recording: hotkey(True); time.sleep(.1); hotkey(False); time.sleep(.2)
    if voice.recording: end()
    voice.latched = voice.chorded = False; voice.last_tap_at = 0.0; time.sleep(.55)
def trial(hold, typing=None, lose=None, after=False):
    global swallow, keep_off
    starts.clear(); ends.clear(); hotkey(True); t0 = time.time(); time.sleep(.6)
    while time.time() < t0 + hold: typing and beside(); time.sleep(typing or .1)
    if lose == "off": keep_off = True; enable(listener._v2t_tap, False)
    swallow = lose == "swallowed"; time.sleep(.06)
    up = time.time(); hotkey(False); time.sleep(.06); swallow = keep_off = False
    if lose == "off": enable(listener._v2t_tap, True)
    while voice.recording and time.time() < up + 1.5: after and beside(); time.sleep(.08 if after else .01)
    r = "no start" if not starts else "stuck" if not ends else "early" if ends[0] < up else "ended"
    delay = ends[0] - up if ends else None; clear(); return r, delay
def run(what, n, **k):
    got = [trial(**k) for _ in range(n)]; c = {}
    for r, _ in got: c[r] = c.get(r, 0) + 1
    d = [d for _, d in got if d is not None]
    print(f"SAY {name} {key} | {what}: {c}, ended {min(d):.2f} to {max(d):.2f} s after the release" if d else f"SAY {name} {key} | {what}: {c}", flush=True)
more = name == "guard"
run("plain holds", 30 if more else 5, hold=.7)
run("typing and pasting beside it, 2.5 s", 8 if more else 2, hold=2.5, typing=.1)
run("the same, as fast as it goes", 8 if more else 2, hold=2.5, typing=.004)
run("release lost, listener off", 20 if more else 5, hold=.7, lose="off")
run("release lost, listener on", 20 if more else 5, hold=.7, lose="swallowed")
run("release lost, typing goes on", 10 if more else 3, hold=.7, lose="off", after=True)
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
