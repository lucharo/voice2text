"""soak.py <first engine> <dictations>: the whole app on a throwaway Mac, on its Swift and its Python engine in turn: three
starts each, then one long stretch of dictations through a made-up microphone, with time, memory and processor use."""
import json, os, re, sqlite3, statistics as st, subprocess as sp, sys, time
T = os.environ["RUNNER_TEMP"]; assert os.environ["GITHUB_ACTIONS"]
OUT, ID = f"{T}/out", "com.lucharo.voice2text"
def app(engine): return f"{T}/{'new' if engine == 'swift' else 'old'}/Voice2Text.app"  # swift: with the change; before: 0.9.1
SAID = ["My kite is flying over the blue lake.", "Please move the meeting to Thursday afternoon.",
  "The train leaves at half past nine, so we should have breakfast before eight.", "Can you send me the notes from yesterday?",
  "We tested the new engine on a slow computer, and it wrote every word that was said without missing a single one.",
  "I think the second option is better, because it costs less and it is easier to explain.", "Thank you, see you tomorrow.",
  "Remember to buy bread, milk, eggs and some fruit on the way home this evening.",
  "The garden was quiet in the morning. A small bird sat on the wall and looked at the water. After a while the wind came up, the "
  "leaves began to move, and the bird flew away over the houses. Nobody saw it leave, but the old man at the window smiled, closed "
  "his book, and went to make a cup of tea.", "Open the window before you start cooking."]
def run(*a): return sp.run(a, capture_output=True, text=True, errors="replace", timeout=60)
def say(*a): print("SAY", *a, flush=True)
def ids(engine):  # the engine by its own word, and what it started
    try: pid = json.load(open(f"{T}/home-{engine}/run/status.json"))["pid"]
    except (OSError, ValueError, KeyError): return []
    if not run("ps", "-o", "comm=", "-p", str(pid)).stdout.strip(): return []
    return [str(pid), *run("pgrep", "-P", str(pid)).stdout.split()]
def cpu(pids):
    s = 0.0
    for l in run("ps", "-o", "time=", "-p", ",".join(pids)).stdout.split():
        p = [float(x) for x in l.split(":")]; s += sum(x * 60**i for i, x in enumerate(reversed(p)))
    return s
def mem(pids):  # MB: what macOS counts against the engine, and what is resident
    f = 0.0
    for p in pids:
        m = re.search(r"Footprint: ([\d.]+) (KB|MB|GB)", run("footprint", "-p", p).stdout)
        if m: f += float(m[1]) * {"KB": 1 / 1024, "MB": 1, "GB": 1024}[m[2]]
    r = sum(int(x) for x in run("ps", "-o", "rss=", "-p", ",".join(pids)).stdout.split()) / 1024
    return round(f), round(r)
def log(home): 
    try: return open(f"{home}/run/v2t.log", errors="replace").read()
    except OSError: return ""
READY = re.compile(r"Speech model ready|loaded \(")
def start(engine, home):
    n = len(READY.findall(log(home))); t = time.time()
    p = sp.Popen([f"{app(engine)}/Contents/MacOS/Voice2Text"], stdout=sp.DEVNULL, stderr=sp.DEVNULL, env={**os.environ, "V2T_HOME": home})
    while len(READY.findall(log(home))) <= n:
        if time.time() - t > 240: say(engine, "never ready"); sys.exit(1)
        time.sleep(0.05)
    return p, time.time() - t
def stop(p, engine):
    run("osascript", "-e", f'tell application "{app(engine)}" to quit')
    try: p.wait(25)
    except sp.TimeoutExpired: say(engine, "did not quit"); p.kill()
    for _ in range(50):
        if not ids(engine): return
        time.sleep(0.2)
    say(engine, "left a process behind")
def rows(home):
    try: return sqlite3.connect(f"file:{home}/history/history.sqlite?mode=ro", uri=True).execute(
        "select raw, clean, audio_s, stt_s, paste_s, outcome from transcriptions order by id").fetchall()
    except sqlite3.Error: return []
def words(t): return re.sub(r"[^a-z0-9 ]", "", (t or "").lower()).split()
def wrong(a, b):
    d = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        e, d[0] = d[0], i
        for j, y in enumerate(b, 1): e, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, e + (x != y))
    return d[-1]
clips = []
for i, text in enumerate(SAID):
    f = f"{T}/clip{i}.wav"; run("say", "-o", f, "--data-format=LEI16@48000", text)
    clips.append((f, float(re.search(r"duration: ([\d.]+)", run("afinfo", f).stdout)[1])))
PICK = [1, 4, 5, 7, 8]; clips, SAID = [clips[i] for i in PICK], [SAID[i] for i in PICK]
order = sys.argv[1].split(","); total = int(sys.argv[2]); result = {}
run("defaults", "write", ID, "onboardingDone", "-bool", "true")
for engine in order:
    home = f"{T}/home-{engine}"; os.makedirs(home, exist_ok=True)
    open(f"{home}/config.toml", "w").write('[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n')
    run("defaults", "write", ID, "usesSwiftEngine", "-bool", str(engine != "python").lower())
    p, first = start(engine, home); time.sleep(20); stop(p, engine); starts = []
    for i in range(3):
        p, s = start(engine, home); starts.append(round(s, 2)); time.sleep(4)
        if i < 2: stop(p, engine)
    say(engine, f"first start {first:.1f} s, later ones {starts}")
    run("open", "-a", "TextEdit"); time.sleep(4); me = ids(engine); memory = [(0, *mem(me))]; before = cpu(me); done = 0
    for n in range(total):
        f, length = clips[n % len(clips)]
        h = sp.Popen([f"{T}/hold", f"{length + 2.6:.2f}"]); time.sleep(1.2); sp.Popen(["afplay", f]); h.wait(); t = time.time()
        while len(rows(home)) <= done and time.time() - t < 40: time.sleep(0.05)
        now = len(rows(home))
        if now == done: say(engine, f"dictation {n + 1} left no row")
        done = now; time.sleep(0.8)
        if n + 1 in (1, 5) or (n + 1) % 10 == 0: memory.append((n + 1, *mem(ids(engine))))
    used = cpu(ids(engine)) - before; got = rows(home)
    time.sleep(15); a = cpu(ids(engine)); time.sleep(40); idle = (cpu(ids(engine)) - a) / 40 * 100
    same = ids(engine)[:1] == me[:1]; stop(p, engine)
    errors = [wrong(words(SAID[i % len(SAID)]), words(r[0])) for i, r in enumerate(got)]
    ok = [r for r in got if r[5] == "pasted"]; wait = sorted((r[3] or 0) + (r[4] or 0) for r in ok); short = sorted((r[3] or 0) + (r[4] or 0) for r in ok if r[2] < 12)
    result[engine] = {"first_start_s": first, "starts_s": starts, "asked": total, "rows": len(got), "pasted": len(ok), "wrong_words": sum(errors),
      "with_errors": sum(e > 0 for e in errors), "texts": [r[0] for r in got], "waits": [round((r[3] or 0) + (r[4] or 0), 3) for r in got], "audio": [r[2] for r in got],
      "memory": memory, "cpu_per_dictation_s": used / total, "idle_cpu_percent": idle, "same_processes": same}
    say(engine, f"pasted {len(ok)} of {total}; words wrong {sum(errors)}, in {sum(e > 0 for e in errors)} dictations; same process to the end: {same}")
    say(engine, f"wait after release: median {st.median(wait):.2f} s, 9 in 10 under {wait[int(len(wait) * .9)]:.2f} s, longest {wait[-1]:.2f} s; short ones median {st.median(short):.2f} s")
    say(engine, f"memory after n (footprint, resident MB): {memory}")
    say(engine, f"processor: {used / total:.2f} s a dictation; idle {idle:.2f} % of one core")
    bad = [l[-200:] for l in log(home).splitlines() if re.search(r"error|traceback|warning|failed", l, re.I)]
    say(engine, f"{len(bad)} lines of trouble in the log", bad[:4])
    json.dump(result, open(f"{OUT}/soak.json", "w"), indent=1); sp.run(["cp", f"{home}/run/v2t.log", f"{OUT}/{engine}.log"])
for c in range(len(clips)):
    say(f"{clips[c][1]:.0f} s sentence, wait after release:", {e: [round(w, 1) for w in result[e]["waits"][c::len(clips)]] for e in order})
