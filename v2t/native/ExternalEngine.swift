import Darwin
import Foundation

/// How another v2t engine holding `run/v2t.lock` (not launched by this app) looks to us.
enum ExternalEngineKind: Equatable {
    case none
    /// Live engine running interactively in a Terminal window in the current login session.
    case terminal(pid: pid_t)
    /// Detached, orphaned, or ended-login-session lock holder whose hotkey listener is dead.
    case stale(pid: pid_t, reason: StaleReason)

    enum StaleReason: Equatable {
        case noTerminal
        case orphaned
        case endedLoginSession

        func explanation(pid: pid_t) -> String {
            switch self {
            case .noTerminal:
                "An older v2t process (pid \(pid)) has no Terminal window, so its hotkey no longer works. Taking over stops it and starts Voice2Text here."
            case .orphaned:
                "An older v2t process (pid \(pid)) outlived its Terminal window (reparented to launchd), so its hotkey no longer works. Taking over stops it and starts Voice2Text here."
            case .endedLoginSession:
                "An older v2t process (pid \(pid)) is left over from an ended login session, so its hotkey no longer works. Taking over stops it and starts Voice2Text here."
            }
        }
    }

    var pid: pid_t? {
        switch self {
        case .none: nil
        case .terminal(let pid), .stale(let pid, _): pid
        }
    }

    var isLiveTerminal: Bool {
        if case .terminal = self { return true }
        return false
    }

    var isStale: Bool {
        if case .stale = self { return true }
        return false
    }
}

/// Process metadata used to distinguish a live terminal engine from an orphaned or
/// ended-login-session lock holder.
struct ProcessSnapshot: Equatable {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let controllingTTY: Int32
    let hasActiveCTTY: Bool
    let startTime: TimeInterval
}

/// Inspects `run/v2t.lock` and classifies any external engine holding it.
struct ExternalEngineProbe {
    let inspectProcess: (pid_t) -> ProcessSnapshot?
    let isAlive: (pid_t) -> Bool
    let consoleLoginTime: () -> TimeInterval?

    static let live = ExternalEngineProbe(
        inspectProcess: Self.liveInspect(pid:),
        isAlive: { pid in kill(pid, 0) == 0 || errno == EPERM },
        consoleLoginTime: { Self.liveConsoleLoginTime() }
    )

    /// PID holding `flock` on `lockURL`, or nil when the lock is absent or free.
    static func lockHolderPID(lockURL: URL) -> pid_t? {
        let fd = open(lockURL.path, O_RDWR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return nil
        }
        guard errno == EWOULDBLOCK || errno == EAGAIN else { return nil }
        guard let raw = try? String(contentsOf: lockURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = Int32(raw), pid > 1
        else { return nil }
        return pid
    }

    /// Classify the process currently holding `lockURL`, ignoring `ownedByAppPID`.
    func classify(lockURL: URL, ownedByAppPID: pid_t? = nil) -> ExternalEngineKind {
        guard let pid = Self.lockHolderPID(lockURL: lockURL) else { return .none }
        return classify(pid: pid, ownedByAppPID: ownedByAppPID)
    }

    /// Classify an already-read lock holder PID.
    func classify(pid: pid_t, ownedByAppPID: pid_t? = nil) -> ExternalEngineKind {
        guard pid > 1, pid != ownedByAppPID else { return .none }
        guard let snapshot = inspectProcess(pid) else {
            return isAlive(pid) ? .terminal(pid: pid) : .none
        }
        if let loginTime = consoleLoginTime(), snapshot.startTime < loginTime {
            return .stale(pid: pid, reason: .endedLoginSession)
        }
        if snapshot.controllingTTY == -1 || !snapshot.hasActiveCTTY {
            return .stale(pid: pid, reason: .noTerminal)
        }
        if snapshot.ppid == 1 {
            return .stale(pid: pid, reason: .orphaned)
        }
        return .terminal(pid: pid)
    }

    /// Read `proc_bsdinfo` for `pid` via `proc_pidinfo`.
    static func liveInspect(pid: pid_t) -> ProcessSnapshot? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard read == size else { return nil }
        return ProcessSnapshot(
            pid: pid_t(info.pbi_pid),
            ppid: pid_t(info.pbi_ppid),
            uid: info.pbi_uid,
            controllingTTY: Int32(bitPattern: info.e_tdev),
            hasActiveCTTY: (info.pbi_flags & UInt32(PROC_FLAG_CTTY)) != 0,
            startTime: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        )
    }

    /// Start time (Unix epoch) of the current GUI console login session from `utmpx`,
    /// or nil when no active console login record is present.
    static func liveConsoleLoginTime(username: String = NSUserName()) -> TimeInterval? {
        setutxent()
        defer { endutxent() }
        var latest: TimeInterval?
        while let pointer = getutxent() {
            let entry = pointer.pointee
            guard Int32(entry.ut_type) == USER_PROCESS else { continue }
            let line = withUnsafeBytes(of: entry.ut_line) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard line == "console" else { continue }
            let user = withUnsafeBytes(of: entry.ut_user) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard username.isEmpty || user == username else { continue }
            let timestamp = TimeInterval(entry.ut_tv.tv_sec) + TimeInterval(entry.ut_tv.tv_usec) / 1_000_000
            if latest == nil || timestamp > latest! { latest = timestamp }
        }
        return latest
    }
}

/// Stops an external engine that holds `run/v2t.lock` and notifies the caller once the
/// lock is free, verifying lock ownership and process start time before every signal so
/// a reused PID is never touched.
final class ExternalEngineTakeover {
    enum Outcome: Equatable {
        case readyToStart
        case failed(String)
    }

    private let pid: pid_t
    private let wasStale: Bool
    private let lockURL: URL
    private let statusURL: URL
    private let grace: TimeInterval
    private let killWait: TimeInterval
    private let pollInterval: TimeInterval
    private let probe: ExternalEngineProbe
    private let lockHolder: (URL) -> pid_t?
    private let sendSignal: (pid_t, Int32) -> Int32
    private let now: () -> Date
    private let onLog: (String) -> Void
    private let onDone: (Outcome) -> Void

    private var initialStartTime: TimeInterval?
    private var startedAt = Date()
    private var becameStaleAt: Date?
    private var statusClearedAt: Date?
    private var killSentAt: Date?
    private var timer: Timer?
    private var finished = false

    init(
        pid: pid_t,
        wasStale: Bool,
        lockURL: URL,
        statusURL: URL,
        grace: TimeInterval = 5,
        killWait: TimeInterval = 2,
        pollInterval: TimeInterval = 0.1,
        probe: ExternalEngineProbe = .live,
        lockHolder: @escaping (URL) -> pid_t? = ExternalEngineProbe.lockHolderPID(lockURL:),
        sendSignal: @escaping (pid_t, Int32) -> Int32 = { Darwin.kill($0, $1) },
        now: @escaping () -> Date = { Date() },
        onLog: @escaping (String) -> Void = { _ in },
        onDone: @escaping (Outcome) -> Void
    ) {
        self.pid = pid
        self.wasStale = wasStale
        self.lockURL = lockURL
        self.statusURL = statusURL
        self.grace = grace
        self.killWait = killWait
        self.pollInterval = pollInterval
        self.probe = probe
        self.lockHolder = lockHolder
        self.sendSignal = sendSignal
        self.now = now
        self.onLog = onLog
        self.onDone = onDone
    }

    func begin() {
        guard !finished else { return }
        switch lockHolder(lockURL) {
        case nil:
            finish(.readyToStart)
            return
        case let other? where other != pid:
            finish(.failed("another process (pid \(other)) now holds v2t.lock"))
            return
        default:
            break
        }
        initialStartTime = probe.inspectProcess(pid)?.startTime
        startedAt = now()
        becameStaleAt = wasStale ? startedAt : nil
        onLog("taking over from \(wasStale ? "stale" : "terminal") engine (pid \(pid))")
        if sendSignal(pid, SIGTERM) != 0 {
            let err = errno
            if err == ESRCH {
                finish(lockHolder(lockURL) == nil
                    ? .readyToStart
                    : .failed("pid \(pid) vanished while v2t.lock remained held"))
                return
            }
            finish(.failed("could not stop pid \(pid): \(String(cString: strerror(err)))"))
            return
        }
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.step()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        finished = true
    }

    private enum LockCheck { case sameOwner, free, replaced(pid_t) }

    private func checkLock() -> LockCheck {
        guard let holder = lockHolder(lockURL) else { return .free }
        guard holder == pid else { return .replaced(holder) }
        if let expected = initialStartTime, let current = probe.inspectProcess(pid)?.startTime, current != expected {
            return .replaced(holder)
        }
        return .sameOwner
    }

    func step() {
        guard !finished else { return }
        switch checkLock() {
        case .free:
            finish(.readyToStart)
            return
        case .replaced(let other):
            finish(.failed("another process (pid \(other)) now holds v2t.lock"))
            return
        case .sameOwner:
            break
        }
        let current = now()
        if let killSentAt {
            if current.timeIntervalSince(killSentAt) >= killWait {
                finish(.failed("pid \(pid) did not release v2t.lock after SIGKILL"))
            }
            return
        }
        if becameStaleAt == nil, probe.classify(pid: pid).isStale {
            becameStaleAt = current
        }
        let shouldKill: Bool
        if let staleSince = becameStaleAt {
            // An orphaned or dead-session engine (from the start, or whose terminal closed
            // mid-takeover) may be wedged on a dead Mach port and ignore SIGTERM without
            // clearing status.json.
            shouldKill = current.timeIntervalSince(staleSince) >= grace
        } else if !FileManager.default.fileExists(atPath: statusURL.path) {
            // Live terminal engine: preserve active work until it clears status.json,
            // then escalate only if teardown hangs past `grace` (same rule as terminateEngine).
            let since = statusClearedAt ?? current
            statusClearedAt = since
            shouldKill = current.timeIntervalSince(since) >= grace
        } else {
            statusClearedAt = nil
            shouldKill = false
        }
        if shouldKill {
            guard case .sameOwner = checkLock() else { return }
            onLog("external engine (pid \(pid)) did not exit after SIGTERM; sending SIGKILL")
            _ = sendSignal(pid, SIGKILL)
            killSentAt = current
        }
    }

    private func finish(_ outcome: Outcome) {
        guard !finished else { return }
        finished = true
        timer?.invalidate()
        timer = nil
        onDone(outcome)
    }
}
