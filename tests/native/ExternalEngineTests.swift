import Darwin
import Foundation

// Tests for ExternalEngineProbe and ExternalEngineTakeover (v2t/native/ExternalEngine.swift):
// pure classification branches, takeover state machine, and live macOS process tests with
// real flock holders (reparented no-tty orphan, live pty -> closed terminal, and SIGTERM-ignoring holder).
// Built and run by tests/native/run.zsh.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

func spinRunLoop(_ seconds: TimeInterval) {
    let deadline = Date(timeIntervalSinceNow: seconds)
    while Date() < deadline {
        RunLoop.main.run(mode: .default, before: min(deadline, Date(timeIntervalSinceNow: 0.02)))
    }
}

func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.main.run(mode: .default, before: min(deadline, Date(timeIntervalSinceNow: 0.02)))
    }
    return condition()
}

/// Kill `pid` with a bounded deadline (never an unbounded wait).
func cleanupPID(_ pid: pid_t) {
    guard pid > 1 else { return }
    if kill(pid, 0) != 0 && errno == ESRCH { return }
    _ = kill(pid, SIGTERM)
    if waitUntil(0.5, { kill(pid, 0) != 0 && errno == ESRCH }) { return }
    _ = kill(pid, SIGKILL)
    _ = waitUntil(0.5, { kill(pid, 0) != 0 && errno == ESRCH })
}

func stopProcess(_ process: Process) {
    let pid = process.processIdentifier
    if process.isRunning {
        process.terminate()
        _ = waitUntil(0.5) { !process.isRunning }
    }
    if process.isRunning, pid > 1 {
        _ = kill(pid, SIGKILL)
        _ = waitUntil(0.5) { !process.isRunning }
    }
}

func canAcquireLock(_ url: URL) -> Bool {
    let fd = open(url.path, O_RDWR)
    guard fd >= 0 else { return true }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        flock(fd, LOCK_UN)
        return true
    }
    return false
}

func runTests() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("v2t-external-engine-tests-\(getpid())")
    try? fm.removeItem(at: root)
    try! fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. Unit tests for ExternalEngineProbe.classify
    do {
        let loginTime: TimeInterval = 1_700_000_000
        let liveSnap = ProcessSnapshot(
            pid: 500, ppid: 400, uid: getuid(), controllingTTY: 0x10000001,
            hasActiveCTTY: true, startTime: loginTime + 10)
        let probe = ExternalEngineProbe(
            inspectProcess: { pid in
                switch pid {
                case 500: liveSnap
                case 501: ProcessSnapshot(pid: 501, ppid: 400, uid: getuid(), controllingTTY: -1, hasActiveCTTY: false, startTime: loginTime + 10)
                case 502: ProcessSnapshot(pid: 502, ppid: 400, uid: getuid(), controllingTTY: 0x10000001, hasActiveCTTY: false, startTime: loginTime + 10)
                case 503: ProcessSnapshot(pid: 503, ppid: 1, uid: getuid(), controllingTTY: 0x10000001, hasActiveCTTY: true, startTime: loginTime + 10)
                case 504: ProcessSnapshot(pid: 504, ppid: 400, uid: getuid(), controllingTTY: 0x10000001, hasActiveCTTY: true, startTime: loginTime - 60)
                default: nil
                }
            },
            isAlive: { pid in pid == 505 },
            consoleLoginTime: { loginTime }
        )

        check(probe.classify(pid: 500) == .terminal(pid: 500), "active tty + live parent + current login -> terminal")
        check(probe.classify(pid: 500, ownedByAppPID: 500) == .none, "app's own engine pid -> none")
        check(probe.classify(pid: 1) == .none, "pid 1 ignored")
        check(probe.classify(pid: 501) == .stale(pid: 501, reason: .noTerminal), "NODEV tty -> stale(.noTerminal)")
        check(probe.classify(pid: 502) == .stale(pid: 502, reason: .noTerminal), "inactive CTTY flag -> stale(.noTerminal)")
        check(probe.classify(pid: 503) == .stale(pid: 503, reason: .orphaned), "reparented to launchd -> stale(.orphaned)")
        check(probe.classify(pid: 504) == .stale(pid: 504, reason: .endedLoginSession), "started before console login -> stale(.endedLoginSession)")
        check(probe.classify(pid: 505) == .terminal(pid: 505), "uninspectable but alive -> terminal")
        check(probe.classify(pid: 506) == .none, "uninspectable and dead -> none")

        // Without a console login record, a live terminal process is still classified as terminal.
        let noConsoleProbe = ExternalEngineProbe(
            inspectProcess: { _ in liveSnap },
            isAlive: { _ in true },
            consoleLoginTime: { nil }
        )
        check(noConsoleProbe.classify(pid: 500) == .terminal(pid: 500), "nil consoleLoginTime does not mark live tty stale")

        // Missing or unlocked lock file returns nil from lockHolderPID.
        let missing = root.appendingPathComponent("missing.lock")
        check(ExternalEngineProbe.lockHolderPID(lockURL: missing) == nil, "missing lock returns nil")
        let unlocked = root.appendingPathComponent("unlocked.lock")
        try! "500\n".write(to: unlocked, atomically: true, encoding: .utf8)
        check(ExternalEngineProbe.lockHolderPID(lockURL: unlocked) == nil, "unlocked leftover file returns nil")
        print("ok   ExternalEngineProbe classifies terminal, no-tty, orphaned, ended-session, and own-pid")
    }

    // 2. Unit tests for ExternalEngineTakeover state machine
    do {
        let lockURL = root.appendingPathComponent("unit.lock")
        let statusURL = root.appendingPathComponent("unit-status.json")

        // 2a. Clean SIGTERM release.
        var holder: pid_t? = 700
        var signals: [(pid_t, Int32)] = []
        var fakeNow = Date(timeIntervalSince1970: 1000)
        var outcome: ExternalEngineTakeover.Outcome?
        let t1 = ExternalEngineTakeover(
            pid: 700, wasStale: true, lockURL: lockURL, statusURL: statusURL,
            grace: 5, killWait: 2, pollInterval: 100,
            probe: ExternalEngineProbe(
                inspectProcess: { _ in ProcessSnapshot(pid: 700, ppid: 1, uid: 501, controllingTTY: -1, hasActiveCTTY: false, startTime: 900) },
                isAlive: { _ in holder != nil },
                consoleLoginTime: { nil }
            ),
            lockHolder: { _ in holder },
            sendSignal: { pid, sig in signals.append((pid, sig)); return 0 },
            now: { fakeNow },
            onDone: { outcome = $0 }
        )
        t1.begin()
        check(signals.count == 1 && signals[0] == (700, SIGTERM), "begin sends SIGTERM")
        check(outcome == nil, "still waiting while lock is held")
        holder = nil
        t1.step()
        check(outcome == .readyToStart, "lock release completes with readyToStart")
        t1.cancel()

        // 2b. Stale holder ignores SIGTERM -> escalates to SIGKILL after grace even while status.json exists.
        try! "{}".write(to: statusURL, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: statusURL) }
        holder = 701
        signals = []
        fakeNow = Date(timeIntervalSince1970: 2000)
        outcome = nil
        let t2 = ExternalEngineTakeover(
            pid: 701, wasStale: true, lockURL: lockURL, statusURL: statusURL,
            grace: 5, killWait: 2, pollInterval: 100,
            probe: ExternalEngineProbe(
                inspectProcess: { _ in ProcessSnapshot(pid: 701, ppid: 1, uid: 501, controllingTTY: -1, hasActiveCTTY: false, startTime: 900) },
                isAlive: { _ in true },
                consoleLoginTime: { nil }
            ),
            lockHolder: { _ in holder },
            sendSignal: { pid, sig in signals.append((pid, sig)); return 0 },
            now: { fakeNow },
            onDone: { outcome = $0 }
        )
        t2.begin()
        fakeNow = Date(timeIntervalSince1970: 2004.9)
        t2.step()
        check(signals.count == 1, "no SIGKILL before grace expires")
        fakeNow = Date(timeIntervalSince1970: 2005.0)
        t2.step()
        check(signals.count == 2 && signals[1] == (701, SIGKILL), "stale holder gets SIGKILL after grace even with status.json present")
        fakeNow = Date(timeIntervalSince1970: 2007.1)
        t2.step()
        if case .failed = outcome { } else { check(false, "unreleased lock past killWait fails, got \(String(describing: outcome))") }
        t2.cancel()

        // 2c. Live terminal holder preserves active work while status.json exists, then kills grace after status clears.
        try! "{}".write(to: statusURL, atomically: true, encoding: .utf8)
        holder = 702
        signals = []
        fakeNow = Date(timeIntervalSince1970: 3000)
        outcome = nil
        let t3 = ExternalEngineTakeover(
            pid: 702, wasStale: false, lockURL: lockURL, statusURL: statusURL,
            grace: 5, killWait: 2, pollInterval: 100,
            probe: ExternalEngineProbe(
                inspectProcess: { _ in ProcessSnapshot(pid: 702, ppid: 400, uid: 501, controllingTTY: 0x10000001, hasActiveCTTY: true, startTime: 2990) },
                isAlive: { _ in true },
                consoleLoginTime: { nil }
            ),
            lockHolder: { _ in holder },
            sendSignal: { pid, sig in signals.append((pid, sig)); return 0 },
            now: { fakeNow },
            onDone: { outcome = $0 }
        )
        t3.begin()
        fakeNow = Date(timeIntervalSince1970: 3020)
        t3.step()
        check(signals.count == 1, "live terminal holder with status.json is not SIGKILLed mid-work")
        try? fm.removeItem(at: statusURL)
        t3.step()  // starts clearedAt at 3020
        fakeNow = Date(timeIntervalSince1970: 3024.9)
        t3.step()
        check(signals.count == 1, "not SIGKILLed before grace after status.json clears")
        fakeNow = Date(timeIntervalSince1970: 3025.0)
        t3.step()
        check(signals.count == 2 && signals[1] == (702, SIGKILL), "SIGKILLed grace after status.json clears")
        t3.cancel()

        // 2d. PID reuse (changed startTime) refuses to SIGKILL and fails safely.
        holder = 703
        var currentStartTime: TimeInterval = 900
        signals = []
        fakeNow = Date(timeIntervalSince1970: 4000)
        outcome = nil
        let t4 = ExternalEngineTakeover(
            pid: 703, wasStale: true, lockURL: lockURL, statusURL: statusURL,
            grace: 5, killWait: 2, pollInterval: 100,
            probe: ExternalEngineProbe(
                inspectProcess: { _ in ProcessSnapshot(pid: 703, ppid: 1, uid: 501, controllingTTY: -1, hasActiveCTTY: false, startTime: currentStartTime) },
                isAlive: { _ in true },
                consoleLoginTime: { nil }
            ),
            lockHolder: { _ in holder },
            sendSignal: { pid, sig in signals.append((pid, sig)); return 0 },
            now: { fakeNow },
            onDone: { outcome = $0 }
        )
        t4.begin()
        currentStartTime = 4001  // PID was reused by a different process
        fakeNow = Date(timeIntervalSince1970: 4006)
        t4.step()
        check(signals.count == 1, "reused PID never receives SIGKILL")
        if case .failed = outcome { } else { check(false, "reused PID returns failed, got \(String(describing: outcome))") }
        t4.cancel()

        // 2e. Live terminal holder whose terminal closes mid-takeover becomes stale and escalates to SIGKILL.
        try! "{}".write(to: statusURL, atomically: true, encoding: .utf8)
        holder = 704
        var terminalAlive = true
        signals = []
        fakeNow = Date(timeIntervalSince1970: 5000)
        outcome = nil
        let t5 = ExternalEngineTakeover(
            pid: 704, wasStale: false, lockURL: lockURL, statusURL: statusURL,
            grace: 5, killWait: 2, pollInterval: 100,
            probe: ExternalEngineProbe(
                inspectProcess: { _ in
                    terminalAlive
                        ? ProcessSnapshot(pid: 704, ppid: 400, uid: 501, controllingTTY: 0x10000001, hasActiveCTTY: true, startTime: 4990)
                        : ProcessSnapshot(pid: 704, ppid: 1, uid: 501, controllingTTY: -1, hasActiveCTTY: false, startTime: 4990)
                },
                isAlive: { _ in holder != nil },
                consoleLoginTime: { nil }
            ),
            lockHolder: { _ in holder },
            sendSignal: { pid, sig in signals.append((pid, sig)); return 0 },
            now: { fakeNow },
            onDone: { outcome = $0 }
        )
        t5.begin()
        fakeNow = Date(timeIntervalSince1970: 5020)
        t5.step()
        check(signals.count == 1, "live terminal holder with status.json stays protected before terminal closes")
        // Terminal closes at t=5020 -> holder becomes stale; grace runs from t=5020..5025.
        terminalAlive = false
        t5.step()
        check(signals.count == 1, "no immediate SIGKILL on the first stale poll")
        fakeNow = Date(timeIntervalSince1970: 5024.9)
        t5.step()
        check(signals.count == 1, "still inside stale grace period")
        fakeNow = Date(timeIntervalSince1970: 5025.0)
        t5.step()
        check(signals.count == 2 && signals[1] == (704, SIGKILL),
              "terminal-to-stale transition during takeover escalates to SIGKILL after grace even with status.json present")
        holder = nil
        t5.step()
        check(outcome == .readyToStart, "lock release after SIGKILL completes with readyToStart")
        t5.cancel()
        print("ok   ExternalEngineTakeover handles SIGTERM, SIGKILL grace, live work preservation, terminal-to-stale, and PID reuse")
    }

    // 3. Real OS test: orphaned no-tty holder reparented to launchd (ppid == 1)
    do {
        let lockURL = root.appendingPathComponent("orphan.lock")
        let statusURL = root.appendingPathComponent("orphan-status.json")
        let readyURL = root.appendingPathComponent("orphan.ready")
        let script = """
        import fcntl, os, signal, sys, time
        lock_path, ready_path = sys.argv[1], sys.argv[2]
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        if os.fork() > 0:
            os._exit(0)
        os.setsid()
        pid2 = os.fork()
        if pid2 > 0:
            os._exit(0)
        fh = open(lock_path, "a+")
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fh.seek(0); fh.truncate(); fh.write(str(os.getpid())); fh.flush()
        with open(ready_path, "w") as rf:
            rf.write(str(os.getpid()))
        os.close(0); os.close(1); os.close(2)
        time.sleep(90)
        """
        let spawner = Process()
        spawner.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        spawner.arguments = ["-c", script, lockURL.path, readyURL.path]
        try! spawner.run()
        // python3 can take over 5 s to start on a fresh Mac
        let ready = waitUntil(30) { fm.fileExists(atPath: readyURL.path) }
        stopProcess(spawner)
        check(ready, "orphan fake holder wrote ready marker")
        let pidStr = (try? String(contentsOf: readyURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let orphanPID = pid_t(pidStr) ?? 0
        defer { cleanupPID(orphanPID) }
        check(orphanPID > 1, "orphan holder has valid pid (\(orphanPID))")

        // Wait until reparented to launchd (ppid == 1).
        let reparented = waitUntil(2.0) { ExternalEngineProbe.liveInspect(pid: orphanPID)?.ppid == 1 }
        check(reparented, "orphan holder was reparented to launchd (ppid == 1)")

        let detected = ExternalEngineProbe.live.classify(lockURL: lockURL)
        check(detected.isStale && detected.pid == orphanPID,
              "live probe classifies reparented no-tty holder as stale, got \(detected)")

        // Takeover sends SIGTERM, frees the lock, and reports readyToStart.
        var outcome: ExternalEngineTakeover.Outcome?
        let takeover = ExternalEngineTakeover(
            pid: orphanPID, wasStale: true, lockURL: lockURL, statusURL: statusURL,
            grace: 2, killWait: 1, pollInterval: 0.05,
            onDone: { outcome = $0 }
        )
        takeover.begin()
        let done = waitUntil(4.0) { outcome != nil }
        takeover.cancel()
        check(done && outcome == .readyToStart, "takeover freed orphan lock, got \(String(describing: outcome))")
        check(canAcquireLock(lockURL), "v2t.lock can be acquired after takeover")
        print("ok   live orphan holder (reparented to launchd, no tty) detected as stale and taken over")
    }

    // 4. Real OS test: live pty holder -> terminal shell killed (becomes stale) -> SIGTERM-ignoring takeover (SIGKILL)
    do {
        let lockURL = root.appendingPathComponent("pty.lock")
        let statusURL = root.appendingPathComponent("pty-status.json")
        try! "{}".write(to: statusURL, atomically: true, encoding: .utf8)
        let readyURL = root.appendingPathComponent("pty.ready")
        let killShellURL = root.appendingPathComponent("pty.killshell")

        let childCode = #"""
import fcntl, os, signal, sys, time
signal.signal(signal.SIGHUP, signal.SIG_IGN)
signal.signal(signal.SIGTERM, signal.SIG_IGN)
fh = open(sys.argv[1], "a+")
fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
fh.seek(0); fh.truncate(); fh.write(str(os.getpid())); fh.flush()
with open(sys.argv[2], "w") as rf:
    rf.write(str(os.getpid()))
time.sleep(90)
"""#
        let shellCode = #"""
import fcntl, os, subprocess, sys, termios, time
os.setsid()
fcntl.ioctl(0, termios.TIOCSCTTY, 0)
subprocess.Popen([sys.executable, "-c", sys.argv[1], sys.argv[2], sys.argv[3]])
time.sleep(90)
"""#
        let driverCode = #"""
import os, pty, subprocess, sys, time
shell_code, child_code, lock_path, ready_path, kill_path = sys.argv[1:6]
master, slave = pty.openpty()
shell = subprocess.Popen(
    [sys.executable, "-c", shell_code, child_code, lock_path, ready_path],
    stdin=slave, stdout=slave, stderr=slave, close_fds=True,
)
os.close(slave)
deadline = time.time() + 60
while time.time() < deadline and not os.path.exists(kill_path):
    time.sleep(0.05)
shell.kill()
shell.wait()
os.close(master)
"""#
        let driver = Process()
        driver.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        driver.arguments = ["-c", driverCode, shellCode, childCode, lockURL.path, readyURL.path, killShellURL.path]
        try! driver.run()
        defer { stopProcess(driver) }

        let ready = waitUntil(30) { fm.fileExists(atPath: readyURL.path) }
        check(ready, "live pty fake holder acquired lock")
        let pidStr = (try? String(contentsOf: readyURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let childPID = pid_t(pidStr) ?? 0
        defer { cleanupPID(childPID) }
        check(childPID > 1, "live pty holder has valid pid (\(childPID))")

        // While the shell and pty master are alive, probe classifies it as a live terminal engine.
        let whileLive = ExternalEngineProbe.live.classify(lockURL: lockURL)
        check(whileLive == .terminal(pid: childPID),
              "live pty holder classified as .terminal, got \(whileLive)")

        // Trigger shell exit + pty close (closing the Terminal window).
        try! "go".write(to: killShellURL, atomically: true, encoding: .utf8)
        let becameStale = waitUntil(3.0) {
            ExternalEngineProbe.live.classify(lockURL: lockURL).isStale
        }
        check(becameStale, "closing shell + pty turns holder into .stale, got \(ExternalEngineProbe.live.classify(lockURL: lockURL))")

        // Take over the SIGTERM-ignoring stale holder: escalates to SIGKILL after 0.3 s grace.
        var outcome: ExternalEngineTakeover.Outcome?
        let takeover = ExternalEngineTakeover(
            pid: childPID, wasStale: true, lockURL: lockURL, statusURL: statusURL,
            grace: 0.3, killWait: 2.0, pollInterval: 0.05,
            onDone: { outcome = $0 }
        )
        takeover.begin()
        let done = waitUntil(4.0) { outcome != nil }
        takeover.cancel()
        check(done && outcome == .readyToStart,
              "takeover escalated to SIGKILL on wedged stale holder, got \(String(describing: outcome))")
        check(canAcquireLock(lockURL), "v2t.lock is free after SIGKILL takeover")
        print("ok   live pty holder -> terminal closed flips to stale -> SIGTERM-ignoring takeover frees lock")
    }
}

@main
struct ExternalEngineTestRunner {
    static func main() {
        runTests()
        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
        print("all external engine tests passed")
    }
}
