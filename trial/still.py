import os, signal, sys, time
import Quartz as Q
pid, key = int(sys.argv[1]), sys.argv[2]
code, flags = {"fn": (63, 0x800000), "cmd_r": (54, 0x100010), "alt_r": (61, 0x80040), "ctrl+m": (46, 0x40001)}[key]
s = Q.CGEventSourceCreate(Q.kCGEventSourceStateHIDSystemState)
def post(k, down, f, mod):
    e = Q.CGEventCreateKeyboardEvent(s, k, down)
    if mod: Q.CGEventSetType(e, Q.kCGEventFlagsChanged)
    Q.CGEventSetFlags(e, f); Q.CGEventPost(Q.kCGHIDEventTap, e)
chord = key == "ctrl+m"
if chord: post(59, True, flags, True)
post(code, True, flags, not chord); time.sleep(.8)
os.kill(pid, signal.SIGSTOP); time.sleep(.2); post(code, False, flags if chord else 0, not chord)
if chord: post(59, False, 0, True)
time.sleep(3); os.kill(pid, signal.SIGCONT)
