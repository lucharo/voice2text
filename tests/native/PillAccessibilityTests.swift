import Foundation

// Tests for PillAccessibility (v2t/native/Voice2Text.swift) against an in-memory AX bridge
// and a deterministic fake monotonic clock.
// Built and run by tests/native/run.zsh against the real Pill slice of Voice2Text.swift.

struct WriteCall: Equatable {
    let pid: pid_t
    let attribute: String
    let value: Bool
}

struct ReadCall: Equatable {
    let pid: pid_t
    let attribute: String
}

final class FakeAX {
    var reads: [ReadCall] = []
    var writes: [WriteCall] = []
    var running: Set<pid_t> = []
    var voiceOver = false
    var time: TimeInterval = 0
    var scheduled: [(fireAt: TimeInterval, delay: TimeInterval, work: () -> Void)] = []

    var readHandler: (pid_t, String) -> PillAccessibility.BoolRead = { _, _ in .unsupported }
    var writeHandler: (pid_t, String, Bool) -> PillAccessibility.WriteResult = { _, _, _ in .unsupported }

    func makeTracker() -> PillAccessibility {
        PillAccessibility(
            readBool: { [self] pid, attr in
                reads.append(ReadCall(pid: pid, attribute: attr))
                return readHandler(pid, attr)
            },
            writeBool: { [self] pid, attr, val in
                writes.append(WriteCall(pid: pid, attribute: attr, value: val))
                return writeHandler(pid, attr, val)
            },
            isRunning: { [self] pid in running.contains(pid) },
            isVoiceOverEnabled: { [self] in voiceOver },
            now: { [self] in time },
            scheduleRetry: { [self] delay, work in
                scheduled.append((fireAt: time + delay, delay: delay, work: work))
            }
        )
    }

    /// Advance the fake clock to `target` and run any scheduled timers due at or before it
    /// in chronological order (matching GCD's serial queue).
    func advance(to target: TimeInterval) {
        while true {
            var nextIdx: Int?
            for (idx, item) in scheduled.enumerated() where item.fireAt <= target {
                if let current = nextIdx {
                    if item.fireAt < scheduled[current].fireAt { nextIdx = idx }
                } else {
                    nextIdx = idx
                }
            }
            guard let idx = nextIdx else { break }
            let item = scheduled.remove(at: idx)
            if item.fireAt > time { time = item.fireAt }
            item.work()
        }
        if target > time { time = target }
    }
}

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

func runTests() {
    // 1. Electron app holds AXManualAccessibility across stop and releases at 60 s idle.
    do {
        let ax = FakeAX()
        ax.running = [10]
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 10, kind: .electron)
        tracker.request(pid: 10, kind: .electron)  // follow poll must not repeat write
        check(ax.reads == [ReadCall(pid: 10, attribute: "AXManualAccessibility")], "electron read once")
        check(ax.writes == [WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true)], "electron enabled once")

        ax.time = 5
        tracker.release()
        check(ax.writes == [WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true)],
              "electron stays held right after stop")
        check(ax.scheduled.count == 1 && ax.scheduled[0].delay == PillAccessibility.manualHoldDuration,
              "60 s idle release scheduled")

        ax.advance(to: 64.9)
        check(ax.writes == [WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true)],
              "still held just before 60 s idle deadline")

        ax.advance(to: 65)
        check(ax.writes == [
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: false),
        ], "electron released at 60 s idle")
        check(ax.scheduled.isEmpty, "no timers left after clean release")
        print("ok   electron holds across stop and releases after 60 s idle")
    }

    // 2. Back-to-back dictations in Electron reuse the hold without re-writing true
    //    (both via noteReadable when the tree is warm and via request if < 2 s warmup is still pending).
    do {
        // 2a: Warm tree (noteReadable) refreshes the 60 s deadline without any AX writes.
        let ax = FakeAX()
        ax.running = [10]
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 10, kind: .electron)
        ax.time = 10
        tracker.release()  // deadline = 70

        ax.advance(to: 25)
        tracker.noteReadable(pid: 10)  // instant caret on dictation 2
        ax.time = 35
        tracker.release()  // refreshed deadline = 95
        check(ax.writes == [WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true)],
              "no second true write and no premature false write across burst")

        // Firing the superseded t=70 timer must do nothing.
        ax.advance(to: 70)
        check(ax.writes == [WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true)],
              "old deadline timer is ignored after hold refresh")

        ax.advance(to: 94.9)
        check(ax.writes == [WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true)],
              "still held just before refreshed deadline")

        ax.advance(to: 95)
        check(ax.writes == [
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: false),
        ], "released 60 s after second dictation")

        // 2b: Cold tree (< 2 s after dictation 1): dictation 2 calls request() and still does not re-write true.
        let ax2 = FakeAX()
        ax2.running = [10]
        ax2.readHandler = { _, _ in .value(false) }
        ax2.writeHandler = { _, _, _ in .ok }
        let tracker2 = ax2.makeTracker()
        var kindCalls = 0
        let kind: () -> PillAccessibility.AppKind = { kindCalls += 1; return .electron }

        tracker2.request(pid: 10, kind: kind())
        ax2.time = 1.0
        tracker2.release()
        ax2.time = 1.5
        tracker2.request(pid: 10, kind: kind())  // Electron 2 s timer still pending
        ax2.time = 5.0
        tracker2.release()
        check(kindCalls == 1, "held request skips appKind evaluation")
        check(ax2.writes == [WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true)],
              "held request never writes a second true")
        ax2.advance(to: 65.0)
        check(ax2.writes == [
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: false),
        ], "single false releases cleanly after refreshed 60 s idle")
        print("ok   back-to-back Electron dictations reuse hold with zero second true write")
    }

    // 3. Immediate release on quit (teardown) flushes active and held Electron apps with no timers scheduled.
    do {
        let ax = FakeAX()
        ax.running = [10, 11]
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 10, kind: .electron)
        ax.time = 5
        tracker.release()  // pid 10 now in heldManual

        ax.time = 15
        tracker.request(pid: 11, kind: .electron)  // pid 11 active in asked
        tracker.release(immediate: true)
        check(ax.writes == [
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 11, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: false),
            WriteCall(pid: 11, attribute: "AXManualAccessibility", value: false),
        ], "immediate release switches off both held and active Electron apps")
        // Verify no new timer fires on advance after immediate release.
        let countBefore = ax.writes.count
        ax.advance(to: 200)
        check(ax.writes.count == countBefore, "no pending timer runs after immediate release")
        print("ok   immediate release on quit switches off active and held Electron apps")
    }

    // 4. Already-readable app (native app or Electron with another AX tool active) is never touched.
    do {
        let ax = FakeAX()
        ax.running = [12]
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.noteReadable(pid: 12)
        tracker.release()
        tracker.release(immediate: true)
        check(ax.reads.isEmpty && ax.writes.isEmpty && ax.scheduled.isEmpty,
              "unowned readable app triggers zero AX reads, writes, or timers")
        print("ok   already-readable app (native or other AX tool) is untouched")
    }

    // 5. Electron app already has AXManualAccessibility on: neither written on nor switched off.
    do {
        let ax = FakeAX()
        ax.running = [13]
        ax.readHandler = { _, _ in .value(true) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 13, kind: .electron)
        tracker.request(pid: 13, kind: .electron)
        tracker.release()
        ax.advance(to: 120)
        tracker.release(immediate: true)
        check(ax.writes.isEmpty && ax.scheduled.isEmpty, "already-enabled electron app is never toggled")
        print("ok   already-enabled electron app is left alone")
    }

    // 6. Electron app with unreadable getter (write-only fallback) still enables, holds, and releases.
    do {
        let ax = FakeAX()
        ax.running = [14]
        ax.readHandler = { _, _ in .unsupported }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 14, kind: .electron)
        tracker.release()
        ax.advance(to: 60)
        check(ax.writes == [
            WriteCall(pid: 14, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 14, attribute: "AXManualAccessibility", value: false),
        ], "write-only electron fallback enables, holds, and releases")
        print("ok   electron write-only fallback enables, holds, and releases")
    }

    // 7. Busy Electron app timing out on read retries next poll; timing out on write is not repeated and still releases.
    do {
        let ax = FakeAX()
        ax.running = [15, 16]
        var attempt = 0
        ax.readHandler = { pid, _ in
            if pid == 15 {
                attempt += 1
                return attempt == 1 ? .cannotComplete : .value(false)
            }
            return .value(false)
        }
        ax.writeHandler = { pid, _, val in (pid == 16 && val) ? .cannotComplete : .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 15, kind: .electron)
        check(ax.writes.isEmpty, "read timeout does not immediately write")
        tracker.request(pid: 15, kind: .electron)
        tracker.request(pid: 15, kind: .electron)

        tracker.request(pid: 16, kind: .electron)
        tracker.request(pid: 16, kind: .electron)  // timed-out true must not repeat
        tracker.release()
        ax.advance(to: 60)
        check(ax.writes == [
            WriteCall(pid: 15, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 16, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 15, attribute: "AXManualAccessibility", value: false),
            WriteCall(pid: 16, attribute: "AXManualAccessibility", value: false),
        ], "read timeout recovers; write timeout is not repeated and both release after idle")
        print("ok   busy electron read/write timeouts behave safely")
    }

    // 8. Lazy appKind evaluation: never runs on repeated polls, VoiceOver, confirmEnhanced, or held pids.
    do {
        let ax = FakeAX()
        ax.running = [20, 21, 22]
        ax.readHandler = { pid, attr in
            if pid == 20 { return .unsupported }
            if pid == 21 && attr == "AXEnhancedUserInterface" { return .value(false) }
            return .value(false)
        }
        ax.writeHandler = { pid, _, val in (pid == 21 && val) ? .cannotComplete : .ok }
        let tracker = ax.makeTracker()

        var calls = 0
        let makeKind: (PillAccessibility.AppKind) -> () -> PillAccessibility.AppKind = { result in
            { calls += 1; return result }
        }

        // Native app: evaluated once, skipped on follow polls.
        tracker.request(pid: 20, kind: makeKind(.other)())
        tracker.request(pid: 20, kind: makeKind(.other)())
        tracker.request(pid: 20, kind: makeKind(.other)())
        check(calls == 1, "native appKind evaluated once per dictation, got \(calls)")

        // Browser confirmEnhanced poll skips appKind.
        tracker.request(pid: 21, kind: makeKind(.browser)())
        check(calls == 2, "browser appKind evaluated on initial request")
        tracker.request(pid: 21, kind: makeKind(.browser)())  // confirmEnhanced path
        check(calls == 2, "confirmEnhanced skips appKind")

        // VoiceOver active skips appKind.
        ax.voiceOver = true
        tracker.request(pid: 22, kind: makeKind(.electron)())
        check(calls == 2, "VoiceOver active skips appKind")
        print("ok   appKind is evaluated lazily behind asked/held/VoiceOver/confirm guards")
    }

    // 9. Hung app release retries every 5 s while idle, stands down during active dictation,
    //    clears on recovery or exit, and caps at exactly maxReleaseRetries (12 retries = 60 s).
    do {
        // 9a: Recovery, stand-down during active dictation, and exited-app clear.
        let ax = FakeAX()
        ax.running = [30, 31]
        ax.readHandler = { pid, _ in pid == 30 ? .value(false) : .unsupported }
        var releaseFails = true
        ax.writeHandler = { pid, _, val in
            if pid == 30 && !val && releaseFails { return .cannotComplete }
            return .ok
        }
        let tracker = ax.makeTracker()

        tracker.request(pid: 30, kind: .electron)
        tracker.release()
        ax.advance(to: 60)  // initial idle release attempt fails; 5 s retry scheduled
        check(ax.writes == [
            WriteCall(pid: 30, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 30, attribute: "AXManualAccessibility", value: false),
        ], "initial idle release attempted at t=60")
        check(ax.scheduled.count == 1 && ax.scheduled[0].delay == 5, "5 s retry scheduled")

        // New dictation in native app 31 starts before retry fires: retry stands down.
        ax.time = 62
        tracker.noteReadable(pid: 31)
        ax.advance(to: 65)  // old t=65 timer invalidated while active
        check(ax.writes.count == 2, "retry skipped while another dictation is active")

        // Dictation in 31 ends while 30 is still hung: retries 30 immediately and reschedules +5 s.
        ax.time = 66
        tracker.release()
        check(ax.writes.count == 3 && ax.writes[2] == WriteCall(pid: 30, attribute: "AXManualAccessibility", value: false),
              "next dictation end retries unreleased pid")

        // App recovers and next idle retry succeeds.
        releaseFails = false
        ax.advance(to: 71)
        check(ax.writes.count == 4 && ax.writes[3] == WriteCall(pid: 30, attribute: "AXManualAccessibility", value: false),
              "idle retry succeeds after recovery")
        check(ax.scheduled.isEmpty, "no further retry after recovery")

        // Exited app clears without writing.
        releaseFails = true
        tracker.request(pid: 30, kind: .electron)
        tracker.release()
        ax.advance(to: 131)  // initial release at +60 s fails, retry scheduled for 136
        let writesBeforeExit = ax.writes.count
        ax.running.remove(30)
        ax.advance(to: 136)
        check(ax.writes.count == writesBeforeExit && ax.scheduled.isEmpty,
              "exited app clears retry queue without writing")

        // 9b: Exact retry-cap boundary (1 initial + 12 retries = 13 off-writes over 60 s, then stops).
        let axCap = FakeAX()
        axCap.running = [32]
        axCap.readHandler = { _, _ in .value(false) }
        axCap.writeHandler = { _, _, val in val ? .ok : .cannotComplete }
        let capTracker = axCap.makeTracker()

        capTracker.request(pid: 32, kind: .electron)
        capTracker.release()
        axCap.advance(to: 60)  // initial off-write (#1)
        let offWrites = { axCap.writes.filter { !$0.value }.count }
        check(offWrites() == 1, "1 initial off-write at t=60")

        // Advance right before the 12th retry (t=115: 1 initial + 11 retries = 12 off-writes, 1 retry left).
        axCap.advance(to: 115)
        check(offWrites() == 12, "12 off-writes after 11th retry at t=115, got \(offWrites())")
        check(axCap.scheduled.count == 1 && axCap.scheduled[0].fireAt == 120,
              "12th retry still scheduled at t=120")

        // Advance to the 12th retry (t=120: 1 initial + 12 retries = 13 off-writes, now capped).
        axCap.advance(to: 120)
        check(offWrites() == PillAccessibility.maxReleaseRetries + 1,
              "exact boundary: 1 initial + 12 retries = 13 off-writes, got \(offWrites())")
        check(axCap.scheduled.isEmpty, "no 13th retry scheduled past 60 s cap")

        // Advancing further produces zero extra writes.
        axCap.advance(to: 500)
        check(offWrites() == PillAccessibility.maxReleaseRetries + 1, "permanently hung app stays dropped")
        print("ok   hung-app retries recover, stand down when active, clear on exit, and cap at 12 retries (60 s)")
    }

    // 10. Staggered Electron holds + interleaved browser release (browser releases immediately on stop).
    do {
        let ax = FakeAX()
        ax.running = [40, 41, 42]
        ax.readHandler = { pid, attr in
            if (pid == 40 || pid == 42) && attr == "AXManualAccessibility" { return .value(false) }
            if pid == 41 && attr == "AXEnhancedUserInterface" { return .value(false) }
            return .unsupported
        }
        ax.writeHandler = { pid, _, _ in pid == 41 ? .unsupported : .ok }  // Chromium answers error even when applying
        let tracker = ax.makeTracker()

        // Electron A ends at t=5 (due t=65).
        tracker.request(pid: 40, kind: .electron)
        ax.time = 5
        tracker.release()

        // Browser B runs t=15..20 -> releases IMMEDIATELY at t=20; Electron A stays held.
        ax.advance(to: 15)
        tracker.request(pid: 41, kind: .browser)
        ax.time = 20
        tracker.release()
        check(ax.writes == [
            WriteCall(pid: 40, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 41, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 41, attribute: "AXEnhancedUserInterface", value: false),
        ], "browser releases immediately on stop while Electron A remains held")

        // Electron C ends at t=25 (due t=85).
        ax.advance(to: 25)
        tracker.request(pid: 42, kind: .electron)
        tracker.release()

        // At t=65: ONLY Electron A releases; Electron C stays held until t=85.
        ax.advance(to: 65)
        check(ax.writes == [
            WriteCall(pid: 40, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 41, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 41, attribute: "AXEnhancedUserInterface", value: false),
            WriteCall(pid: 42, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 40, attribute: "AXManualAccessibility", value: false),
        ], "only Electron A releases at its t=65 deadline")

        ax.advance(to: 85)
        check(ax.writes == [
            WriteCall(pid: 40, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 41, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 41, attribute: "AXEnhancedUserInterface", value: false),
            WriteCall(pid: 42, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 40, attribute: "AXManualAccessibility", value: false),
            WriteCall(pid: 42, attribute: "AXManualAccessibility", value: false),
        ], "Electron C releases at its t=85 deadline")
        check(ax.scheduled.isEmpty, "all timers drained")
        print("ok   browser releases immediately while staggered Electron holds expire independently")
    }

    // 11. Electron 44 timed-out release: request() flushes false before true; noteReadable() reclaims without writes.
    do {
        final class Electron44Sim {
            var pending = 0
            var timerScheduled = false
            var scopedModeOn = false

            func readManual() -> Bool { false }  // Electron 44: 0x60f != 0xf returns false

            func setManual(_ enable: Bool) {
                if !enable && pending == 0 {
                    scopedModeOn = false
                    return
                }
                pending += enable ? 1 : -1
                precondition(pending >= 0)
                timerScheduled = pending > 0
            }

            func fireTimer() {
                guard timerScheduled else { return }
                timerScheduled = false
                pending = 0
                scopedModeOn = true
            }
        }

        // 11a: Unreadable after timed-out release -> flushes false before true; <2 s dictation 2 + immediate release resets cleanly.
        do {
            let sim = Electron44Sim()
            let ax = FakeAX()
            ax.running = [50]
            var dropOff = true
            ax.readHandler = { _, _ in .value(sim.readManual()) }
            ax.writeHandler = { _, _, val in
                if !val && dropOff { return .cannotComplete }
                sim.setManual(val)
                return .ok
            }
            let tracker = ax.makeTracker()

            tracker.request(pid: 50, kind: .electron)
            sim.fireTimer()  // >2 s dictation
            tracker.release()
            ax.advance(to: 60)  // idle release timed out unapplied
            check(sim.scopedModeOn == true, "scoped mode still on after timed-out release")

            dropOff = false
            tracker.request(pid: 50, kind: .electron)  // unreadable path flushes false before true
            tracker.release(immediate: true)  // quit before 2 s timer fires
            sim.fireTimer()
            check(sim.scopedModeOn == false && sim.pending == 0 && !sim.timerScheduled,
                  "flushing false before true prevents <2 s dictation 2 from sticking scoped mode")
            check(ax.writes == [
                WriteCall(pid: 50, attribute: "AXManualAccessibility", value: true),
                WriteCall(pid: 50, attribute: "AXManualAccessibility", value: false),
                WriteCall(pid: 50, attribute: "AXManualAccessibility", value: false),
                WriteCall(pid: 50, attribute: "AXManualAccessibility", value: true),
                WriteCall(pid: 50, attribute: "AXManualAccessibility", value: false),
            ], "exact flush-then-enable write sequence")
        }

        // 11b: Tree still readable after timed-out release -> noteReadable reclaims ownership with zero writes,
        //      then releases cleanly after 60 s idle.
        do {
            let ax = FakeAX()
            ax.running = [51]
            var dropOff = true
            ax.readHandler = { _, _ in .value(false) }
            ax.writeHandler = { _, _, val in (!val && dropOff) ? .cannotComplete : .ok }
            let tracker = ax.makeTracker()

            tracker.request(pid: 51, kind: .electron)
            tracker.release()
            ax.advance(to: 60)  // off-write timed out (tree still live!)
            let writesBefore = ax.writes.count

            dropOff = false
            ax.time = 62
            tracker.noteReadable(pid: 51)  // live tree reclaimed without tearing down or rewriting true
            ax.time = 70
            tracker.release()
            check(ax.writes.count == writesBefore, "reclaiming live tree via noteReadable performs zero writes")

            ax.advance(to: 130)  // 60 s after dictation 2 ended
            check(ax.writes.count == writesBefore + 1
                  && ax.writes.last == WriteCall(pid: 51, attribute: "AXManualAccessibility", value: false),
                  "reclaimed app releases cleanly after 60 s idle")
        }

        // 11c: App still hung during flush -> sends only false, does not stack true.
        do {
            let ax = FakeAX()
            ax.running = [52]
            var failOff = true
            ax.readHandler = { _, _ in .value(false) }
            ax.writeHandler = { _, _, val in (!val && failOff) ? .cannotComplete : .ok }
            let tracker = ax.makeTracker()

            tracker.request(pid: 52, kind: .electron)
            tracker.release()
            ax.advance(to: 60)
            let writesAfterIdle = ax.writes.count
            tracker.request(pid: 52, kind: .electron)  // flush fails; must not write true
            check(ax.writes.count == writesAfterIdle + 1
                  && ax.writes.last == WriteCall(pid: 52, attribute: "AXManualAccessibility", value: false),
                  "hung flush sends only false and does not stack true")
            failOff = false
            tracker.release()
            check(ax.writes.last == WriteCall(pid: 52, attribute: "AXManualAccessibility", value: false),
                  "still tracked in unreleased until flush succeeds")
        }
        print("ok   Electron 44 timed-out release flushes when unreadable and reclaims cleanly when readable")
    }

    // 12. VoiceOver active suppresses all writes and cancels pending Electron holds without switching them off.
    do {
        let ax = FakeAX()
        ax.running = [60, 61]
        ax.voiceOver = true
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 60, kind: .electron)
        tracker.request(pid: 61, kind: .browser)
        tracker.release()
        ax.advance(to: 120)
        check(ax.writes.isEmpty, "VoiceOver active suppresses all writes")

        // VoiceOver turns on while Electron is sitting in its 60 s idle hold: hold must drop silently.
        ax.voiceOver = false
        tracker.request(pid: 60, kind: .electron)
        tracker.release()
        check(ax.writes == [WriteCall(pid: 60, attribute: "AXManualAccessibility", value: true)], "electron enabled before VO")
        ax.voiceOver = true
        ax.advance(to: 200)
        tracker.release(immediate: true)
        check(ax.writes == [WriteCall(pid: 60, attribute: "AXManualAccessibility", value: true)],
              "VoiceOver enabled during idle hold suppresses switch-off on timer and quit")
        print("ok   VoiceOver active suppresses toggles, idle holds, and quit switch-offs")
    }

    // 13. Browser AXEnhancedUserInterface timeout confirmation: applied, unapplied, and readable-shortcut paths.
    do {
        // 13a: Timed-out write applied -> confirm reads true, no duplicate write, releases on stop.
        let ax1 = FakeAX()
        ax1.running = [70]
        var enhancedOn = false
        var firstWrite = true
        ax1.readHandler = { _, attr in attr == "AXEnhancedUserInterface" ? .value(enhancedOn) : .unsupported }
        ax1.writeHandler = { _, _, val in
            if val && firstWrite { firstWrite = false; enhancedOn = true; return .cannotComplete }
            enhancedOn = val
            return .ok
        }
        let t1 = ax1.makeTracker()
        t1.request(pid: 70, kind: .browser)
        t1.request(pid: 70, kind: .browser)
        t1.release()
        check(ax1.writes == [
            WriteCall(pid: 70, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 70, attribute: "AXEnhancedUserInterface", value: false),
        ], "browser timeout confirmation avoids duplicate true write and releases on stop")

        // 13b: Timed-out write did not apply -> confirm retries true once, then stops and releases.
        let ax2 = FakeAX()
        ax2.running = [71]
        var on2 = false
        var first2 = true
        ax2.readHandler = { _, attr in attr == "AXEnhancedUserInterface" ? .value(on2) : .unsupported }
        ax2.writeHandler = { _, _, val in
            if val && first2 { first2 = false; return .cannotComplete }
            on2 = val
            return .ok
        }
        let t2 = ax2.makeTracker()
        t2.request(pid: 71, kind: .browser)
        t2.request(pid: 71, kind: .browser)
        t2.request(pid: 71, kind: .browser)
        t2.release()
        check(ax2.writes == [
            WriteCall(pid: 71, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 71, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 71, attribute: "AXEnhancedUserInterface", value: false),
        ], "browser confirmEnhanced retries once when unapplied, then stops and releases")

        // 13c: Tree becomes readable on poll 2 -> noteReadable clears unconfirmed without extra read/write.
        let ax3 = FakeAX()
        ax3.running = [72]
        ax3.readHandler = { _, attr in attr == "AXEnhancedUserInterface" ? .value(false) : .unsupported }
        ax3.writeHandler = { _, _, val in val ? .cannotComplete : .ok }
        let t3 = ax3.makeTracker()
        t3.request(pid: 72, kind: .browser)
        let readsAfterPoll1 = ax3.reads.count
        t3.noteReadable(pid: 72)
        t3.request(pid: 72, kind: .browser)  // already asked and confirmed
        t3.release()
        check(ax3.reads.count == readsAfterPoll1, "noteReadable clears unconfirmedEnhanced with zero extra reads")
        check(ax3.writes == [
            WriteCall(pid: 72, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 72, attribute: "AXEnhancedUserInterface", value: false),
        ], "browser confirmed via readable tree still releases on stop")
        print("ok   browser AXEnhancedUserInterface timeout confirmation handles all three paths")
    }

    // 14. An expired Electron hold whose deadline passes during another app's dictation stands down
    //     while dictating and releases immediately when that dictation ends.
    do {
        let ax = FakeAX()
        ax.running = [80, 81]
        ax.readHandler = { pid, _ in pid == 80 ? .value(false) : .unsupported }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 80, kind: .electron)
        ax.time = 5
        tracker.release()  // Electron 80 due at t=65

        ax.advance(to: 60)
        tracker.noteReadable(pid: 81)  // Notes dictation runs t=60..80 (crosses t=65)
        ax.advance(to: 80)
        check(ax.writes == [WriteCall(pid: 80, attribute: "AXManualAccessibility", value: true)],
              "expired hold does not run AX writes during another active dictation")

        tracker.release()  // Notes dictation ends at t=80 -> expired Electron 80 releases immediately
        check(ax.writes == [
            WriteCall(pid: 80, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 80, attribute: "AXManualAccessibility", value: false),
        ], "expired Electron hold releases immediately when the interrupting dictation ends")
        check(ax.scheduled.isEmpty, "no timers left")
        print("ok   expired Electron hold defers during active dictation and releases right when it ends")
    }

    // 15. An Electron hold expiring does not burn an unrelated hung browser's 5 s retry budget early.
    do {
        let ax = FakeAX()
        ax.running = [90, 91]
        ax.readHandler = { pid, attr in
            if pid == 90 && attr == "AXManualAccessibility" { return .value(false) }
            if pid == 91 && attr == "AXEnhancedUserInterface" { return .value(false) }
            return .unsupported
        }
        ax.writeHandler = { pid, _, val in
            if pid == 91 && !val { return .cannotComplete }
            return .ok
        }
        let tracker = ax.makeTracker()

        tracker.request(pid: 90, kind: .electron)
        ax.time = 0
        tracker.release()  // Electron 90 due at t=60

        ax.advance(to: 58)
        tracker.request(pid: 91, kind: .browser)
        tracker.release()  // Browser 91 initial off-write fails at t=58 -> next retry due at t=63
        let browserOffWrites = { ax.writes.filter { $0.pid == 91 && !$0.value }.count }
        check(browserOffWrites() == 1, "browser initial off-write at t=58")

        // At t=60 Electron 90 releases, but Browser 91 must NOT be retried early (its retry is at t=63).
        ax.advance(to: 60)
        check(ax.writes.contains(WriteCall(pid: 90, attribute: "AXManualAccessibility", value: false)),
              "Electron 90 releases on schedule at t=60")
        check(browserOffWrites() == 1, "Browser 91 is not retried early at t=60")

        // At t=63 Browser 91 retries on its own 5 s schedule.
        ax.advance(to: 63)
        check(browserOffWrites() == 2, "Browser 91 retries on schedule at t=63")
        print("ok   Electron hold expiration does not burn another app's retry cadence early")
    }

    // 16. handleFocus readability gate:
    //     - caretMeasured=true records unowned pid as already readable, so a later non-caret poll
    //       in the same dictation cannot steal ownership from another assistive tool;
    //     - caretMeasured=false (e.g. partial-AX Electron or Gecko marker-field with no caret) requests;
    //     - nonText=true pauses idle releases without requesting or locking out a later text-field poll.
    do {
        // 16a: Electron app whose tree another assistive tool already enabled (getter returns false on Electron 44).
        let ax = FakeAX()
        ax.running = [95]
        ax.readHandler = { _, _ in .value(false) }  // Electron 44 getter returns false even while another tool's scoped mode is active
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()
        var kindCalls = 0
        let kind: () -> PillAccessibility.AppKind = { kindCalls += 1; return .electron }

        tracker.handleFocus(pid: 95, caretMeasured: true, kind: kind())   // poll 1: caret readable
        tracker.handleFocus(pid: 95, caretMeasured: false, kind: kind())  // poll 2: blur / empty rich field
        tracker.release()
        ax.advance(to: 120)
        tracker.release(immediate: true)
        check(kindCalls == 0 && ax.reads.isEmpty && ax.writes.isEmpty,
              "already-readable Electron app is never claimed on a later non-caret poll in the same dictation")

        // 16b: Partial-AX Electron / Gecko marker-field (caretMeasured=false) still requests accessibility.
        let ax2 = FakeAX()
        ax2.running = [96, 97]
        ax2.readHandler = { _, _ in .value(false) }
        ax2.writeHandler = { _, _, _ in .ok }
        let tracker2 = ax2.makeTracker()
        tracker2.handleFocus(pid: 96, caretMeasured: false, kind: .electron)
        tracker2.handleFocus(pid: 97, caretMeasured: false, kind: .browser)
        check(ax2.writes == [
            WriteCall(pid: 96, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 97, attribute: "AXEnhancedUserInterface", value: true),
        ], "caretMeasured=false requests accessibility for partial-AX Electron and browser")

        // 16c: nonText button poll does not request, does not call kind(), and does not block a later text-field poll.
        let ax3 = FakeAX()
        ax3.running = [98]
        ax3.readHandler = { _, _ in .value(false) }
        ax3.writeHandler = { _, _, _ in .ok }
        let tracker3 = ax3.makeTracker()
        var calls3 = 0
        let kind3: () -> PillAccessibility.AppKind = { calls3 += 1; return .electron }

        tracker3.handleFocus(pid: 98, caretMeasured: false, nonText: true, kind: kind3())
        check(calls3 == 0 && ax3.writes.isEmpty, "nonText poll skips kind() and AX writes")
        tracker3.handleFocus(pid: 98, caretMeasured: false, nonText: false, kind: kind3())
        check(calls3 == 1 && ax3.writes == [WriteCall(pid: 98, attribute: "AXManualAccessibility", value: true)],
              "moving from nonText button into a hidden Electron field still requests accessibility")
        print("ok   handleFocus protects other AX tools on blur, requests when caret missing, and handles nonText")
    }

    // 17. appKind classifies Electron, Chromium/Gecko browsers, and native apps by bundle contents.
    do {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("v2t-appkind-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let mk = { (rel: String, isDir: Bool) -> URL in
            let url = root.appendingPathComponent(rel)
            if isDir {
                try! fm.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: Data())
            }
            return url
        }
        _ = mk("Electron.app/Contents/Frameworks/Electron Framework.framework", true)
        _ = mk("ElectronPlus.app/Contents/Frameworks/Electron Framework.framework", true)
        _ = mk("ElectronPlus.app/Contents/Frameworks/Helper Framework.framework", true)
        _ = mk("Brave.app/Contents/Frameworks/Brave Browser Framework.framework", true)
        _ = mk("Firefox.app/Contents/MacOS/XUL", false)
        _ = mk("Notes.app/Contents/MacOS/Notes", false)

        check(PillAccessibility.appKind(bundleURL: root.appendingPathComponent("Electron.app")) == .electron, "electron")
        check(PillAccessibility.appKind(bundleURL: root.appendingPathComponent("ElectronPlus.app")) == .electron, "electron wins over other Framework")
        check(PillAccessibility.appKind(bundleURL: root.appendingPathComponent("Brave.app")) == .browser, "chromium browser")
        check(PillAccessibility.appKind(bundleURL: root.appendingPathComponent("Firefox.app")) == .browser, "gecko browser")
        check(PillAccessibility.appKind(bundleURL: root.appendingPathComponent("Notes.app")) == .other, "native app")
        check(PillAccessibility.appKind(bundleURL: nil) == .other, "nil bundle")
        print("ok   appKind classifies Electron, browsers, and native apps")
    }

    // 18. Persistence across Quit / crash: restores hung browser on next launch, skips dead/reused PIDs & VoiceOver.
    do {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("v2t-ax-persist-\(UUID().uuidString)")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent("run/pill-ax-owned.json")
        let store = PillAccessibility.fileStore(at: storeURL)

        var startTimes: [pid_t: UInt64] = [101: 111_000, 102: 222_000, 103: 333_000]
        let ax1 = FakeAX()
        ax1.running = [101, 102, 103]
        ax1.readHandler = { _, _ in .value(false) }
        // Browser 101 & Electron 102 hang during Quit; Electron 103 releases cleanly.
        ax1.writeHandler = { pid, _, val in
            if !val && (pid == 101 || pid == 102) { return .cannotComplete }
            return .ok
        }
        let tracker1 = PillAccessibility(
            readBool: { pid, attr in ax1.reads.append(ReadCall(pid: pid, attribute: attr)); return ax1.readHandler(pid, attr) },
            writeBool: { pid, attr, val in ax1.writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return ax1.writeHandler(pid, attr, val) },
            isRunning: { ax1.running.contains($0) },
            isVoiceOverEnabled: { ax1.voiceOver },
            now: { ax1.time },
            scheduleRetry: { delay, work in ax1.scheduled.append((fireAt: ax1.time + delay, delay: delay, work: work)) },
            processStartTime: { startTimes[$0] },
            loadPersisted: store.load,
            savePersisted: store.save
        )

        tracker1.request(pid: 101, kind: .browser)
        tracker1.request(pid: 102, kind: .electron)
        tracker1.request(pid: 103, kind: .electron)
        check(fm.fileExists(atPath: storeURL.path), "owned switches persisted while active")
        let attrs = try! fm.attributesOfItem(atPath: storeURL.path)
        let posixMode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check(posixMode == 0o600, "persisted file permissions are 0600, got \(String(posixMode, radix: 8))")

        // Quit while 101 & 102 are hung: 103 clears, 101 & 102 remain persisted on disk.
        tracker1.release(immediate: true, synchronous: true)
        let savedAfterQuit = store.load()
        check(savedAfterQuit == [
            PillAccessibility.PersistedSwitch(pid: 101, attribute: "AXEnhancedUserInterface", startTimeMicros: 111_000),
            PillAccessibility.PersistedSwitch(pid: 102, attribute: "AXManualAccessibility", startTimeMicros: 222_000),
        ], "only timed-out switches remain persisted after Quit, got \(savedAfterQuit)")

        // Before next launch: PID 102 was reused by a newer process (different startTimeMicros);
        // PID 101 is the same browser process and has recovered.
        startTimes[102] = 999_999
        let ax2 = FakeAX()
        ax2.running = [101, 102]
        ax2.writeHandler = { _, _, _ in .ok }
        let tracker2 = PillAccessibility(
            readBool: { pid, attr in ax2.reads.append(ReadCall(pid: pid, attribute: attr)); return ax2.readHandler(pid, attr) },
            writeBool: { pid, attr, val in ax2.writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return ax2.writeHandler(pid, attr, val) },
            isRunning: { ax2.running.contains($0) },
            isVoiceOverEnabled: { ax2.voiceOver },
            now: { ax2.time },
            scheduleRetry: { delay, work in ax2.scheduled.append((fireAt: ax2.time + delay, delay: delay, work: work)) },
            processStartTime: { startTimes[$0] },
            loadPersisted: store.load,
            savePersisted: store.save
        )
        tracker2.restorePersisted()
        check(ax2.writes == [WriteCall(pid: 101, attribute: "AXEnhancedUserInterface", value: false)],
              "next launch restores surviving PID 101 and skips reused PID 102, got \(ax2.writes)")
        check(!fm.fileExists(atPath: storeURL.path), "persisted file deleted once all switches restored")

        // 18b: Relaunch with VoiceOver enabled skips writes and deletes the persisted file.
        store.save([
            PillAccessibility.PersistedSwitch(pid: 101, attribute: "AXEnhancedUserInterface", startTimeMicros: 111_000),
        ])
        let ax3 = FakeAX()
        ax3.running = [101]
        ax3.voiceOver = true
        let tracker3 = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in ax3.writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return .ok },
            isRunning: { ax3.running.contains($0) },
            isVoiceOverEnabled: { ax3.voiceOver },
            now: { ax3.time },
            scheduleRetry: { _, _ in },
            processStartTime: { startTimes[$0] },
            loadPersisted: store.load,
            savePersisted: store.save
        )
        tracker3.restorePersisted()
        check(ax3.writes.isEmpty && !fm.fileExists(atPath: storeURL.path),
              "VoiceOver on relaunch skips restoring persisted switches and clears the file")

        // 18c: Entry with startTimeMicros == 0 (unverifiable identity) is never restored.
        store.save([
            PillAccessibility.PersistedSwitch(pid: 101, attribute: "AXEnhancedUserInterface", startTimeMicros: 0),
        ])
        let ax4 = FakeAX()
        ax4.running = [101]
        let tracker4 = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in ax4.writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return .ok },
            isRunning: { ax4.running.contains($0) },
            isVoiceOverEnabled: { false },
            now: { ax4.time },
            scheduleRetry: { _, _ in },
            processStartTime: { startTimes[$0] },
            loadPersisted: store.load,
            savePersisted: store.save
        )
        tracker4.restorePersisted()
        check(ax4.writes.isEmpty && !fm.fileExists(atPath: storeURL.path),
              "unverifiable startTimeMicros == 0 entry is ignored and pruned")
        print("ok   persisted AX ownership restores across Quit/crash, guards PID reuse, and respects VoiceOver")
    }

    // 19. Non-blocking dictation start behind a hung browser's off-write on releaseQueue + same-PID race safety.
    do {
        let releaseQueue = DispatchQueue(label: "v2t.test.release")
        let followQueue = DispatchQueue(label: "v2t.test.follow")
        let writeLock = NSLock()
        var recordedWrites: [WriteCall] = []
        let hungEntered = DispatchSemaphore(value: 0)
        let unblockHung = DispatchSemaphore(value: 0)
        let hungFinished = DispatchSemaphore(value: 0)

        let tracker = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in
                if pid == 201 && !val {
                    hungEntered.signal()
                    _ = unblockHung.wait(timeout: .now() + 5)
                    writeLock.lock()
                    recordedWrites.append(WriteCall(pid: pid, attribute: attr, value: val))
                    writeLock.unlock()
                    hungFinished.signal()
                    return .ok
                }
                writeLock.lock()
                recordedWrites.append(WriteCall(pid: pid, attribute: attr, value: val))
                writeLock.unlock()
                return .ok
            },
            isRunning: { _ in true },
            isVoiceOverEnabled: { false },
            now: { ProcessInfo.processInfo.systemUptime },
            scheduleRetry: { delay, work in releaseQueue.asyncAfter(deadline: .now() + delay, execute: work) },
            runRelease: { work in releaseQueue.async(execute: work) }
        )

        // Dictation 1 enables browser 201 and ends -> off-write blocks on releaseQueue.
        tracker.request(pid: 201, kind: .browser)
        tracker.release()
        check(hungEntered.wait(timeout: .now() + 2) == .success, "browser 201 off-write entered releaseQueue")

        // While 201 is blocked on releaseQueue:
        // (a) A new dictation in Electron 202 on followQueue finishes immediately without waiting for 201.
        let otherDone = DispatchSemaphore(value: 0)
        let startTime = ProcessInfo.processInfo.systemUptime
        followQueue.async {
            tracker.request(pid: 202, kind: .electron)
            otherDone.signal()
        }
        check(otherDone.wait(timeout: .now() + 0.5) == .success,
              "Electron 202 request did not block behind hung browser 201 release")
        let elapsed = ProcessInfo.processInfo.systemUptime - startTime
        check(elapsed < 0.25, "other-app request completed quickly (\(elapsed)s)")

        // (b) A request for the SAME PID 201 while its off-write is in flight yields instead of racing true vs false.
        tracker.request(pid: 201, kind: .browser)
        writeLock.lock()
        let writesWhileBlocked = recordedWrites
        writeLock.unlock()
        check(writesWhileBlocked == [
            WriteCall(pid: 201, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 202, attribute: "AXManualAccessibility", value: true),
        ], "same-PID request yielded while off-write was in flight, got \(writesWhileBlocked)")

        // Unblock 201's off-write, then the next poll for 201 cleanly re-enables it.
        unblockHung.signal()
        check(hungFinished.wait(timeout: .now() + 2) == .success, "browser 201 off-write drained")
        releaseQueue.sync {}  // wait for post-write unlock
        tracker.request(pid: 201, kind: .browser)
        writeLock.lock()
        let finalWrites = recordedWrites
        writeLock.unlock()
        check(finalWrites.last == WriteCall(pid: 201, attribute: "AXEnhancedUserInterface", value: true),
              "next poll cleanly re-enables PID 201 after in-flight off-write finishes, got \(finalWrites)")
        print("ok   hung browser release on releaseQueue never blocks other apps and prevents same-PID race")
    }

    // 20. Pill switched Off mid-dictation / during idle hold flushes active & held switches immediately via runRelease.
    do {
        var dispatchedToReleaseQueue = 0
        let ax = FakeAX()
        ax.running = [301, 302]
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = PillAccessibility(
            readBool: { pid, attr in ax.reads.append(ReadCall(pid: pid, attribute: attr)); return ax.readHandler(pid, attr) },
            writeBool: { pid, attr, val in ax.writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return ax.writeHandler(pid, attr, val) },
            isRunning: { ax.running.contains($0) },
            isVoiceOverEnabled: { ax.voiceOver },
            now: { ax.time },
            scheduleRetry: { delay, work in ax.scheduled.append((fireAt: ax.time + delay, delay: delay, work: work)) },
            runRelease: { work in dispatchedToReleaseQueue += 1; work() }
        )

        // Electron 301 is in its 60 s idle hold; browser 302 is active in a dictation.
        tracker.request(pid: 301, kind: .electron)
        tracker.release()
        ax.time = 10
        tracker.request(pid: 302, kind: .browser)
        check(ax.writes == [
            WriteCall(pid: 301, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 302, attribute: "AXEnhancedUserInterface", value: true),
        ], "Electron 301 held and browser 302 active before Pill switched Off")

        // Switching Pill Off invokes release(immediate: true) asynchronously (synchronous: false).
        let beforeDispatches = dispatchedToReleaseQueue
        tracker.release(immediate: true)
        check(dispatchedToReleaseQueue == beforeDispatches + 1, "Pill-Off release dispatches through runRelease off main thread")
        check(ax.writes == [
            WriteCall(pid: 301, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 302, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 301, attribute: "AXManualAccessibility", value: false),
            WriteCall(pid: 302, attribute: "AXEnhancedUserInterface", value: false),
        ], "Pill-Off immediately releases both held Electron and active browser switches")

        // 20b: If a browser is hung when Pill is switched Off, a 5 s retry is scheduled and recovers cleanly.
        var offFails = true
        ax.writeHandler = { pid, _, val in
            if pid == 302 && !val && offFails { return .cannotComplete }
            return .ok
        }
        let before20b = ax.scheduled.count
        tracker.request(pid: 302, kind: .browser)
        tracker.release(immediate: true)
        check(ax.scheduled.count == before20b + 1 && ax.scheduled.last?.delay == 5,
              "hung browser during Pill-Off schedules 5 s retry")
        offFails = false
        ax.advance(to: ax.time + 5)
        check(ax.writes.last == WriteCall(pid: 302, attribute: "AXEnhancedUserInterface", value: false),
              "hung browser during Pill-Off recovers on idle retry")
        let countAfterRecover = ax.writes.count
        ax.advance(to: ax.time + 100)
        check(ax.scheduled.isEmpty && ax.writes.count == countAfterRecover,
              "no further writes after Pill-Off retry recovers")
        print("ok   switching Pill Off releases active and held switches off-thread and retries if hung")
    }

    // 21. Stale session requests are ignored and a true-write racing with release() cleans itself up (#48).
    do {
        // 21a: Delayed request carrying a pre-release session token performs zero AX reads or writes.
        let ax = FakeAX()
        ax.running = [401]
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        let staleSession = tracker.beginSession()
        tracker.release(immediate: true)
        tracker.handleFocus(pid: 401, caretMeasured: false, kind: .browser, session: staleSession)
        check(ax.reads.isEmpty && ax.writes.isEmpty,
              "stale session focus read after release performs zero AX calls, got reads=\(ax.reads) writes=\(ax.writes)")

        // 21b: If release() fires while writeBool(..., true) is already in flight, the late enable is immediately undone.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("v2t-ax-race-\(UUID().uuidString)")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let store = PillAccessibility.fileStore(at: dir.appendingPathComponent("pill-ax-owned.json"))

        var raceWrites: [WriteCall] = []
        var lateTracker: PillAccessibility?
        var releasedDuringWrite = false
        lateTracker = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in
                raceWrites.append(WriteCall(pid: pid, attribute: attr, value: val))
                if val && !releasedDuringWrite {
                    releasedDuringWrite = true
                    // Simulate dictation ending / Pill switched Off while the true-write was in flight.
                    lateTracker?.release(immediate: true)
                }
                return .ok
            },
            isRunning: { _ in true },
            isVoiceOverEnabled: { false },
            scheduleRetry: { _, _ in },
            processStartTime: { _ in 402_000 },
            loadPersisted: store.load,
            savePersisted: store.save
        )
        let s2 = lateTracker!.beginSession()
        lateTracker!.request(pid: 402, kind: .electron, session: s2)
        check(raceWrites == [
            WriteCall(pid: 402, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 402, attribute: "AXManualAccessibility", value: false),
        ], "late true-write that raced with release() is automatically cleaned up, got \(raceWrites)")
        check(store.load().isEmpty, "persisted file cleared after late-write cleanup")
        print("ok   stale session reads are dropped and late in-flight true-writes self-clean after release")
    }

    // 22. Exceeding the 60 s idle retry cap stops timers while retaining durable ownership for Quit and next launch (#48).
    do {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("v2t-ax-cap-\(UUID().uuidString)")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent("run/pill-ax-owned.json")
        let store = PillAccessibility.fileStore(at: storeURL)

        let ax1 = FakeAX()
        ax1.running = [403]
        ax1.readHandler = { _, _ in .value(false) }
        ax1.writeHandler = { _, _, val in val ? .ok : .cannotComplete }
        let tracker1 = PillAccessibility(
            readBool: { pid, attr in ax1.reads.append(ReadCall(pid: pid, attribute: attr)); return ax1.readHandler(pid, attr) },
            writeBool: { pid, attr, val in ax1.writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return ax1.writeHandler(pid, attr, val) },
            isRunning: { ax1.running.contains($0) },
            isVoiceOverEnabled: { ax1.voiceOver },
            now: { ax1.time },
            scheduleRetry: { delay, work in ax1.scheduled.append((fireAt: ax1.time + delay, delay: delay, work: work)) },
            processStartTime: { _ in 403_000 },
            loadPersisted: store.load,
            savePersisted: store.save
        )

        tracker1.request(pid: 403, kind: .browser)
        tracker1.release()
        ax1.advance(to: 120)
        let offWrites = ax1.writes.filter { !$0.value }.count
        check(offWrites == PillAccessibility.maxReleaseRetries + 1 && ax1.scheduled.isEmpty,
              "idle retries stop at 13 off-writes, got \(offWrites)")
        check(store.load() == [
            PillAccessibility.PersistedSwitch(pid: 403, attribute: "AXEnhancedUserInterface", startTimeMicros: 403_000),
        ], "durable recovery entry is retained on disk past the idle retry cap, got \(store.load())")

        // Quit retries the retained entry once; still hung -> stays persisted.
        tracker1.release(immediate: true, synchronous: true)
        check(ax1.writes.filter { !$0.value }.count == PillAccessibility.maxReleaseRetries + 2,
              "Quit attempts one more release on retained target")
        check(store.load().count == 1, "retained entry still persisted after timed-out Quit")

        // Next launch after browser recovers restores it and deletes the file.
        let ax2 = FakeAX()
        ax2.running = [403]
        ax2.writeHandler = { _, _, _ in .ok }
        let tracker2 = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in ax2.writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return ax2.writeHandler(pid, attr, val) },
            isRunning: { ax2.running.contains($0) },
            isVoiceOverEnabled: { false },
            now: { ax2.time },
            scheduleRetry: { _, _ in },
            processStartTime: { _ in 403_000 },
            loadPersisted: store.load,
            savePersisted: store.save
        )
        tracker2.restorePersisted()
        check(ax2.writes == [WriteCall(pid: 403, attribute: "AXEnhancedUserInterface", value: false)],
              "next launch restores retained entry after browser recovers, got \(ax2.writes)")
        check(!fm.fileExists(atPath: storeURL.path), "recovery file deleted after restore")
        print("ok   idle retry cap retains durable ownership for Quit and next-launch recovery")
    }

    // 23. noteReadable while same-PID off-write is in flight allows re-enabling once off-write completes (#48).
    do {
        let releaseQueue = DispatchQueue(label: "v2t.test.release.23")
        let writeLock = NSLock()
        var writes: [WriteCall] = []
        let offEntered = DispatchSemaphore(value: 0)
        let unblockOff = DispatchSemaphore(value: 0)
        let offDone = DispatchSemaphore(value: 0)

        let tracker = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in
                if pid == 404 && !val {
                    offEntered.signal()
                    _ = unblockOff.wait(timeout: .now() + 5)
                    writeLock.lock(); writes.append(WriteCall(pid: pid, attribute: attr, value: val)); writeLock.unlock()
                    offDone.signal()
                    return .ok
                }
                writeLock.lock(); writes.append(WriteCall(pid: pid, attribute: attr, value: val)); writeLock.unlock()
                return .ok
            },
            isRunning: { _ in true },
            isVoiceOverEnabled: { false },
            scheduleRetry: { delay, work in releaseQueue.asyncAfter(deadline: .now() + delay, execute: work) },
            runRelease: { work in releaseQueue.async(execute: work) }
        )

        tracker.request(pid: 404, kind: .browser)
        tracker.release()
        check(offEntered.wait(timeout: .now() + 2) == .success, "PID 404 off-write started on releaseQueue")

        // New dictation starts and measures a caret before the off-write finishes.
        let s = tracker.beginSession()
        tracker.noteReadable(pid: 404, session: s)

        // Off-write completes and turns the switch off.
        unblockOff.signal()
        check(offDone.wait(timeout: .now() + 2) == .success, "PID 404 off-write finished")
        releaseQueue.sync {}

        // Next poll loses caret and requests accessibility again: must NOT be blocked by stale asked[404].
        tracker.request(pid: 404, kind: .browser, session: s)
        writeLock.lock(); let snapshot = writes; writeLock.unlock()
        check(snapshot == [
            WriteCall(pid: 404, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 404, attribute: "AXEnhancedUserInterface", value: false),
            WriteCall(pid: 404, attribute: "AXEnhancedUserInterface", value: true),
        ], "next poll after in-flight off-write cleanly re-enables PID 404, got \(snapshot)")
        print("ok   noteReadable during in-flight off-write does not lock out later re-enable")
    }

    // 24. Provisional persistence before manual true-write (both getter=false and write-only Electron) + rollback on rejection (#48).
    do {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("v2t-ax-prov-\(UUID().uuidString)")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let store = PillAccessibility.fileStore(at: dir.appendingPathComponent("pill-ax-owned.json"))

        var persistedDuringWrite: [pid_t: [PillAccessibility.PersistedSwitch]] = [:]
        let tracker = PillAccessibility(
            readBool: { pid, _ in pid == 405 ? .value(false) : .unsupported },
            writeBool: { pid, _, val in
                if val { persistedDuringWrite[pid] = store.load() }
                return pid == 407 ? .unsupported : .ok
            },
            isRunning: { _ in true },
            isVoiceOverEnabled: { false },
            scheduleRetry: { _, _ in },
            processStartTime: { UInt64($0) * 1_000 },
            loadPersisted: store.load,
            savePersisted: store.save
        )

        tracker.request(pid: 405, kind: .electron)  // getter == false
        tracker.request(pid: 406, kind: .electron)  // write-only getter == unsupported
        tracker.request(pid: 407, kind: .electron)  // definitively rejected write == unsupported
        check(persistedDuringWrite[405]?.contains(where: { $0.pid == 405 && $0.startTimeMicros == 405_000 }) == true,
              "getter=false Electron persisted before writeBool returns")
        check(persistedDuringWrite[406]?.contains(where: { $0.pid == 406 && $0.startTimeMicros == 406_000 }) == true,
              "write-only Electron persisted before writeBool returns")
        check(persistedDuringWrite[407]?.contains(where: { $0.pid == 407 && $0.startTimeMicros == 407_000 }) == true,
              "provisional entry written before rejected writeBool")
        check(!store.load().contains(where: { $0.pid == 407 }),
              "definitively rejected write rolls back provisional persisted entry, got \(store.load())")
        check(store.load().map(\.pid) == [405, 406],
              "accepted Electron entries stay persisted, got \(store.load())")
        print("ok   manual AX ownership is persisted provisionally before writeBool and rolled back on rejection")
    }

    // 25. Off-write completing right before noteReadable does not lock out re-enabling (#48).
    do {
        let releaseQueue = DispatchQueue(label: "v2t.test.release.25")
        let writeLock = NSLock()
        var writes: [WriteCall] = []
        let offEntered = DispatchSemaphore(value: 0)
        let unblockOff = DispatchSemaphore(value: 0)
        let offDone = DispatchSemaphore(value: 0)

        let tracker = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in
                if pid == 501 && !val {
                    offEntered.signal()
                    _ = unblockOff.wait(timeout: .now() + 5)
                    writeLock.lock(); writes.append(WriteCall(pid: pid, attribute: attr, value: val)); writeLock.unlock()
                    offDone.signal()
                    return .ok
                }
                writeLock.lock(); writes.append(WriteCall(pid: pid, attribute: attr, value: val)); writeLock.unlock()
                return .ok
            },
            isRunning: { _ in true },
            isVoiceOverEnabled: { false },
            scheduleRetry: { delay, work in releaseQueue.asyncAfter(deadline: .now() + delay, execute: work) },
            runRelease: { work in releaseQueue.async(execute: work) }
        )

        tracker.request(pid: 501, kind: .browser)
        tracker.release()
        check(offEntered.wait(timeout: .now() + 2) == .success, "PID 501 off-write entered releaseQueue")

        // New dictation begins while off-write is running; off-write completes BEFORE noteReadable runs.
        let s = tracker.beginSession()
        unblockOff.signal()
        check(offDone.wait(timeout: .now() + 2) == .success, "PID 501 off-write completed")
        releaseQueue.sync {}

        // Pre-disable caret measurement arrives at noteReadable -> must not lock asked[501] = [].
        tracker.noteReadable(pid: 501, session: s)
        tracker.request(pid: 501, kind: .browser, session: s)
        writeLock.lock(); let snapshot = writes; writeLock.unlock()
        check(snapshot == [
            WriteCall(pid: 501, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 501, attribute: "AXEnhancedUserInterface", value: false),
            WriteCall(pid: 501, attribute: "AXEnhancedUserInterface", value: true),
        ], "noteReadable after in-session off-write leaves PID 501 re-requestable, got \(snapshot)")
        print("ok   in-session off-write completion before noteReadable does not lock out re-enable")
    }

    // 26. Retained capped target whose PID is reused in-process is pruned without writing to the replacement app (#48).
    do {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("v2t-ax-reuse-\(UUID().uuidString)")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent("run/pill-ax-owned.json")
        let store = PillAccessibility.fileStore(at: storeURL)

        var currentStart: UInt64 = 502_000
        let ax = FakeAX()
        ax.running = [502]
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, val in val ? .ok : .cannotComplete }
        let tracker = PillAccessibility(
            readBool: { pid, attr in ax.reads.append(ReadCall(pid: pid, attribute: attr)); return ax.readHandler(pid, attr) },
            writeBool: { pid, attr, val in ax.writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return ax.writeHandler(pid, attr, val) },
            isRunning: { ax.running.contains($0) },
            isVoiceOverEnabled: { false },
            now: { ax.time },
            scheduleRetry: { delay, work in ax.scheduled.append((fireAt: ax.time + delay, delay: delay, work: work)) },
            processStartTime: { _ in currentStart },
            loadPersisted: store.load,
            savePersisted: store.save
        )

        tracker.request(pid: 502, kind: .browser)
        tracker.release()
        ax.advance(to: 120)
        check(store.load().count == 1, "retained entry still persisted at retry cap")

        // PID 502 exits and is reused by a different process before Quit.
        currentStart = 999_999
        let writesBeforeQuit = ax.writes.count
        tracker.release(immediate: true, synchronous: true)
        check(ax.writes.count == writesBeforeQuit,
              "in-process Quit cleanup never writes false to a reused PID")
        check(!fm.fileExists(atPath: storeURL.path),
              "reused PID entry is pruned from disk on Quit")
        print("ok   in-process cleanup checks processStartTime and prunes reused PIDs without AX writes")
    }

    // 27. configureStore merges previous-launch recovery entries so an early recording cannot overwrite them (#48).
    do {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("v2t-ax-merge-\(UUID().uuidString)")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent("run/pill-ax-owned.json")
        let store = PillAccessibility.fileStore(at: storeURL)
        store.save([
            PillAccessibility.PersistedSwitch(pid: 601, attribute: "AXEnhancedUserInterface", startTimeMicros: 601_000),
        ])

        var writes: [WriteCall] = []
        let tracker = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return .ok },
            isRunning: { $0 == 601 || $0 == 602 },
            isVoiceOverEnabled: { false },
            scheduleRetry: { _, _ in },
            processStartTime: { UInt64($0) * 1_000 }
        )
        tracker.configureStore(url: storeURL)

        // New recording starts BEFORE restorePersisted() runs on releaseQueue.
        let s = tracker.beginSession()
        tracker.request(pid: 602, kind: .browser, session: s)
        let savedMidDictation = store.load()
        check(savedMidDictation.map(\.pid) == [601, 602],
              "early recording merges with previous-launch recovery entries instead of overwriting, got \(savedMidDictation)")

        // restorePersisted() runs while dictation is active (stages 601), then dictation ends -> both 601 and 602 release!
        tracker.restorePersisted()
        tracker.release()
        check(writes.contains(WriteCall(pid: 601, attribute: "AXEnhancedUserInterface", value: false))
              && writes.contains(WriteCall(pid: 602, attribute: "AXEnhancedUserInterface", value: false)),
              "both previous-launch PID 601 and new PID 602 are restored cleanly, got \(writes)")
        check(!fm.fileExists(atPath: storeURL.path), "store file removed after both targets restored")
        print("ok   configureStore preserves previous-launch recovery entries across early recordings")
    }

    // 28. PID reused during Electron 60 s idle hold does not skip classification/negotiation (#48).
    do {
        var currentStart: UInt64 = 701_000
        var writes: [WriteCall] = []
        var kindCalls = 0
        let tracker = PillAccessibility(
            readBool: { _, _ in .value(false) },
            writeBool: { pid, attr, val in writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return .ok },
            isRunning: { _ in true },
            isVoiceOverEnabled: { false },
            scheduleRetry: { _, _ in },
            processStartTime: { _ in currentStart }
        )

        tracker.request(pid: 701, kind: { kindCalls += 1; return .electron }())
        tracker.release()  // enters 60 s idle hold
        check(kindCalls == 1 && writes == [WriteCall(pid: 701, attribute: "AXManualAccessibility", value: true)],
              "original Electron PID enabled and held")

        // Original Electron exits and PID 701 is reused by a browser before the 60 s hold expires.
        currentStart = 888_000
        tracker.request(pid: 701, kind: { kindCalls += 1; return .browser }())
        check(kindCalls == 2 && writes == [
            WriteCall(pid: 701, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 701, attribute: "AXEnhancedUserInterface", value: true),
        ], "reused PID during idle hold is re-classified and negotiated freshly, got \(writes)")
        print("ok   PID reuse during Electron idle hold prunes stale hold and negotiates replacement app")
    }

    // 29. Early recording in a previously owned Electron app flushes false before true before restorePersisted runs (#48).
    do {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("v2t-ax-early-el-\(UUID().uuidString)")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let storeURL = dir.appendingPathComponent("run/pill-ax-owned.json")
        let store = PillAccessibility.fileStore(at: storeURL)
        store.save([
            PillAccessibility.PersistedSwitch(pid: 702, attribute: "AXManualAccessibility", startTimeMicros: 702_000),
        ])

        var writes: [WriteCall] = []
        let tracker = PillAccessibility(
            readBool: { _, _ in .value(false) },  // Electron 44 getter returns false while scoped mode active
            writeBool: { pid, attr, val in writes.append(WriteCall(pid: pid, attribute: attr, value: val)); return .ok },
            isRunning: { $0 == 702 },
            isVoiceOverEnabled: { false },
            scheduleRetry: { _, _ in },
            processStartTime: { _ in 702_000 }
        )
        tracker.configureStore(url: storeURL)

        // Recording starts in PID 702 BEFORE restorePersisted() runs on releaseQueue.
        let s = tracker.beginSession()
        tracker.request(pid: 702, kind: .electron, session: s)
        check(writes == [
            WriteCall(pid: 702, attribute: "AXManualAccessibility", value: false),
            WriteCall(pid: 702, attribute: "AXManualAccessibility", value: true),
        ], "staged previous-launch Electron ownership triggers false-before-true flush, got \(writes)")
        print("ok   early recording in previously owned Electron app flushes false before true")
    }

    // 30. Timed-out off-write (.cannotComplete) during a new session prevents noteReadable from promoting uncertain ownership (#48).
    do {
        let releaseQueue = DispatchQueue(label: "v2t.test.release.30")
        let writeLock = NSLock()
        var writes: [WriteCall] = []
        let offEntered = DispatchSemaphore(value: 0)
        let unblockOff = DispatchSemaphore(value: 0)
        let offDone = DispatchSemaphore(value: 0)
        var browserOn = false

        let tracker = PillAccessibility(
            readBool: { _, _ in
                writeLock.lock(); defer { writeLock.unlock() }
                return .value(browserOn)
            },
            writeBool: { pid, attr, val in
                if pid == 703 && !val {
                    offEntered.signal()
                    _ = unblockOff.wait(timeout: .now() + 5)
                    writeLock.lock()
                    browserOn = false  // applied in browser even though IPC reply timed out!
                    writes.append(WriteCall(pid: pid, attribute: attr, value: val))
                    writeLock.unlock()
                    offDone.signal()
                    return .cannotComplete
                }
                writeLock.lock()
                browserOn = val
                writes.append(WriteCall(pid: pid, attribute: attr, value: val))
                writeLock.unlock()
                return .ok
            },
            isRunning: { _ in true },
            isVoiceOverEnabled: { false },
            scheduleRetry: { delay, work in releaseQueue.asyncAfter(deadline: .now() + delay, execute: work) },
            runRelease: { work in releaseQueue.async(execute: work) }
        )

        tracker.request(pid: 703, kind: .browser)
        tracker.release()
        check(offEntered.wait(timeout: .now() + 2) == .success, "PID 703 off-write entered releaseQueue")

        let s = tracker.beginSession()
        unblockOff.signal()
        check(offDone.wait(timeout: .now() + 2) == .success, "PID 703 timed-out off-write finished")
        releaseQueue.sync {}

        // Pre-disable caret arrives at noteReadable: must NOT promote uncertain unreleased target into asked.
        tracker.noteReadable(pid: 703, session: s)
        // Next poll sees caret gone and requests accessibility -> reads browserOn == false and re-enables!
        tracker.request(pid: 703, kind: .browser, session: s)
        writeLock.lock(); let snapshot = writes; writeLock.unlock()
        check(snapshot == [
            WriteCall(pid: 703, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 703, attribute: "AXEnhancedUserInterface", value: false),
            WriteCall(pid: 703, attribute: "AXEnhancedUserInterface", value: true),
        ], "timed-out off-write does not let noteReadable lock out re-enable, got \(snapshot)")
        print("ok   timed-out off-write prevents stale noteReadable promotion and allows re-enable")
    }
}

@main
struct PillAccessibilityTestRunner {
    static func main() {
        runTests()
        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
        print("all 30 pill accessibility cases passed")
    }
}
