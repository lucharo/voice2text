import pathlib, subprocess, re
L = pathlib.Path("engine/Sources/V2TMac/KeyListener.swift"); K = pathlib.Path("engine/Sources/V2TDictation/DictationKeys.swift")
def run(only="KeyListenerTests|DictationKeysTests"):
    r = subprocess.run(["swift", "test", "--package-path", "engine", "--filter", only], capture_output=True, text=True, timeout=900)
    out = r.stdout + r.stderr
    return r.returncode, sorted(set(re.findall(r"✘ Test (?:case passing )?.*", out)))[:6] + re.findall(r".*error: .*", out)[:4] + out.splitlines()[-1:]
for n in range(5):
    code, out = run(); print("SAY as it is", code, out, flush=True)
    if code: raise SystemExit(1)
for name, path, a, b in [
    ("a second press", L, " - (wasHeld ? 1 : 0)", ""),
    ("own keys not heard", L, "    lock.withLock { heard[type, default: 0] += 1 }", "    if event.getIntegerValueField(.eventSourceUserData) != Self.ownKeys { lock.withLock { heard[type, default: 0] += 1 } }"),
    ("one look", L, "guard let countedBefore = countedWhenUp, countedBefore -", "guard counted -"),
    ("looks not in a row", L, "isDown: keyboard.isDown) else {\n        countedWhenUp = nil\n", "isDown: keyboard.isDown) else {\n"),
    ("unheard before", L, "countedBefore - heard > unheardAtPress", "countedBefore - heard > 0"),
    ("up alone", L, ", countedBefore - heard > unheardAtPress", ", countedBefore >= 0"),
    ("any key for Fn", L, "{ [.flagsChanged] } else", "{ [.flagsChanged, .keyUp] } else"),
    ("no key for a shortcut", L, "else { [.flagsChanged, .keyUp] }", "else { [.flagsChanged] }"),
    ("no modifier for a shortcut", L, "else { [.flagsChanged, .keyUp] }", "else { [.keyUp] }"),
    ("looks too late", L, "look = 0.2\n", "look = 0.25\n"),
    ("never looks", L, "if keys.isHeld != isLooking {", "if keys.isHeld != isLooking, false {"),
    ("the key of a chord", K, " || !isDown(code)", ""),
    ("the modifiers of a chord", K, "flags & modifiers != modifiers || ", ""),
    ("a spent press is held", K, "if case .down = key { true } else { false }", "if case .up = key { false } else { true }"),
    ("a second press not counted", K, "    presses += 1\n    switch dictation {\n    case .opening, .held: return", "    switch dictation {\n    case .opening, .held: return"),
]:
    was = path.read_text(); assert was.count(a) == 1, name
    path.write_text(was.replace(a, b))
    try: print("SAY", name, *run(), flush=True)
    finally: path.write_text(was)
