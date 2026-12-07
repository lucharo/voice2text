import Foundation

// Tests for PillAccessibility (v2t/native/Voice2Text.swift) against an in-memory AX bridge.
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
    var scheduledRetries: [(TimeInterval, () -> Void)] = []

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
            scheduleRetry: { [self] delay, work in scheduledRetries.append((delay, work)) }
        )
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
    // 1. Electron app idle: enables AXManualAccessibility once per dictation, releases on stop.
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

        tracker.release()
        check(ax.writes == [
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 10, attribute: "AXManualAccessibility", value: false),
        ], "electron released on dictation end")
        check(ax.scheduledRetries.isEmpty, "no retry scheduled after clean release")
        print("ok   electron app enables once and releases on stop")
    }

    // 2. Electron app already has AXManualAccessibility on: neither written on nor switched off.
    do {
        let ax = FakeAX()
        ax.running = [11]
        ax.readHandler = { _, _ in .value(true) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 11, kind: .electron)
        tracker.request(pid: 11, kind: .electron)
        tracker.release()
        check(ax.writes.isEmpty, "already-enabled electron app is never toggled")
        print("ok   already-enabled electron app is left alone")
    }

    // 3. Electron app with unreadable getter (write-only fallback) still enables and releases.
    do {
        let ax = FakeAX()
        ax.running = [12]
        ax.readHandler = { _, _ in .unsupported }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 12, kind: .electron)
        tracker.release()
        check(ax.writes == [
            WriteCall(pid: 12, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 12, attribute: "AXManualAccessibility", value: false),
        ], "write-only electron fallback enables and releases")
        print("ok   electron write-only fallback enables and releases")
    }

    // 4. Busy Electron app timing out on read retries on the next poll, then enables and releases.
    do {
        let ax = FakeAX()
        ax.running = [13]
        var attempt = 0
        ax.readHandler = { _, _ in
            attempt += 1
            return attempt == 1 ? .cannotComplete : .value(false)
        }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 13, kind: .electron)
        check(ax.writes.isEmpty, "read timeout does not immediately write")
        tracker.request(pid: 13, kind: .electron)
        tracker.request(pid: 13, kind: .electron)
        tracker.release()
        check(ax.writes == [
            WriteCall(pid: 13, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 13, attribute: "AXManualAccessibility", value: false),
        ], "electron read timeout recovers on next poll and releases")
        print("ok   busy electron read timeout recovers on next poll")
    }

    // 5. Busy Electron app timing out on write does not repeat true (avoids 2 s reset) and still releases.
    do {
        let ax = FakeAX()
        ax.running = [14]
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, val in val ? .cannotComplete : .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 14, kind: .electron)
        tracker.request(pid: 14, kind: .electron)
        tracker.release()
        check(ax.writes == [
            WriteCall(pid: 14, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 14, attribute: "AXManualAccessibility", value: false),
        ], "electron write timeout is not repeated and is still released")
        print("ok   busy electron write timeout is not repeated and still releases")
    }

    // 6. Electron release timeout retries every 5 s while idle, skips during a new dictation, clears on recovery or exit.
    do {
        let ax = FakeAX()
        ax.running = [15, 16]
        ax.readHandler = { pid, _ in pid == 15 ? .value(false) : .unsupported }
        var releaseFails = true
        ax.writeHandler = { pid, _, val in
            if pid == 15 && !val && releaseFails { return .cannotComplete }
            return .ok
        }
        let tracker = ax.makeTracker()

        tracker.request(pid: 15, kind: .electron)
        tracker.release()
        check(ax.scheduledRetries.count == 1 && ax.scheduledRetries[0].0 == 5, "one 5 s retry scheduled")

        // New dictation in native app 16 starts before retry fires: retry must stand down.
        tracker.request(pid: 16, kind: .other)
        let retry1 = ax.scheduledRetries.removeFirst().1
        retry1()
        check(ax.writes.count == 2, "retry skipped while another dictation is active")
        check(ax.scheduledRetries.isEmpty, "skipped retry schedules nothing until dictation ends")

        // Dictation in 16 ends while 15 is still hung: retries 15 and reschedules.
        tracker.release()
        check(ax.writes.count == 3 && ax.writes[2] == WriteCall(pid: 15, attribute: "AXManualAccessibility", value: false),
              "next dictation end retries unreleased electron pid")
        check(ax.scheduledRetries.count == 1, "rescheduled while still hung")

        // App recovers and idle retry succeeds.
        releaseFails = false
        let retry2 = ax.scheduledRetries.removeFirst().1
        retry2()
        check(ax.writes.count == 4 && ax.writes[3] == WriteCall(pid: 15, attribute: "AXManualAccessibility", value: false),
              "idle retry succeeds after recovery")
        check(ax.scheduledRetries.isEmpty, "no further retry after recovery")

        // Dead app clears without writing.
        releaseFails = true
        tracker.request(pid: 15, kind: .electron)
        tracker.release()
        check(ax.scheduledRetries.count == 1, "retry scheduled for second timeout")
        ax.running.remove(15)
        let writesBeforeExitRetry = ax.writes.count
        let retry3 = ax.scheduledRetries.removeFirst().1
        retry3()
        check(ax.writes.count == writesBeforeExitRetry, "exited app needs no release write")
        check(ax.scheduledRetries.isEmpty, "exited app clears retry queue")
        print("ok   electron release timeout retries while idle and clears on recovery or exit")
    }

    // 7. Electron 44 state machine: getter returns false even when scoped mode is active (0x60f != 0xf).
    // Flushing false before true on a prior timed-out release prevents a short (<2 s) second dictation
    // from leaving the active scoped mode or pending 2 s timer stuck on.
    do {
        final class Electron44Sim {
            var pending = 0
            var timerScheduled = false
            var scopedModeOn = false

            func readManual() -> Bool {
                // Electron 44 checks GetAccessibilityMode() == kAXModeComplete (0xf), which is false
                // when _scoped_accessibility_mode_voiceover adds kFromPlatform | kScreenReader (0x60f).
                false
            }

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

        // 7a: Dictation 1 (>2 s) activates scopedModeOn, release times out unapplied; Dictation 2 (<2 s) still resets it.
        do {
            let sim = Electron44Sim()
            let ax = FakeAX()
            ax.running = [17]
            var dropOff = true
            ax.readHandler = { _, _ in .value(sim.readManual()) }
            ax.writeHandler = { _, _, val in
                if !val && dropOff { return .cannotComplete }
                sim.setManual(val)
                return .ok
            }
            let tracker = ax.makeTracker()

            tracker.request(pid: 17, kind: .electron)
            sim.fireTimer()  // >2 s dictation
            check(sim.scopedModeOn == true && sim.pending == 0, "dictation 1 enabled Electron scoped mode")
            tracker.release()  // timed out, unapplied
            check(sim.scopedModeOn == true, "scoped mode still on after timed-out release")

            dropOff = false
            tracker.request(pid: 17, kind: .electron)  // flushes false before true
            // Short <2 s dictation: release before fireTimer()
            tracker.release()
            sim.fireTimer()
            check(sim.scopedModeOn == false && sim.pending == 0 && !sim.timerScheduled,
                  "flushing false before true prevents <2 s dictation 2 from leaving scoped mode stuck on")
            check(ax.writes == [
                WriteCall(pid: 17, attribute: "AXManualAccessibility", value: true),
                WriteCall(pid: 17, attribute: "AXManualAccessibility", value: false),
                WriteCall(pid: 17, attribute: "AXManualAccessibility", value: false),
                WriteCall(pid: 17, attribute: "AXManualAccessibility", value: true),
                WriteCall(pid: 17, attribute: "AXManualAccessibility", value: false),
            ], "exact write sequence across timed-out release and short dictation 2")
        }

        // 7b: Dictation 1 (<2 s) leaves pending=1 after timed-out release; Dictation 2 (<2 s) does not stack pending to 2.
        do {
            let sim = Electron44Sim()
            let ax = FakeAX()
            ax.running = [17]
            var dropOff = true
            ax.readHandler = { _, _ in .value(sim.readManual()) }
            ax.writeHandler = { _, _, val in
                if !val && dropOff { return .cannotComplete }
                sim.setManual(val)
                return .ok
            }
            let tracker = ax.makeTracker()

            tracker.request(pid: 17, kind: .electron)
            tracker.release()  // <2 s, timed out unapplied (pending stays 1)
            check(sim.pending == 1 && sim.timerScheduled, "pending=1 after unapplied release")

            dropOff = false
            tracker.request(pid: 17, kind: .electron)
            tracker.release()
            sim.fireTimer()
            check(sim.pending == 0 && !sim.timerScheduled && !sim.scopedModeOn,
                  "flushing false prevents pending stacking to 2 across two <2 s dictations")
        }

        // 7c: App still hung during flush: does not stack true and keeps target unreleased.
        do {
            let ax = FakeAX()
            ax.running = [17]
            var failOff = true
            ax.readHandler = { _, _ in .value(false) }
            ax.writeHandler = { _, _, val in (!val && failOff) ? .cannotComplete : .ok }
            let tracker = ax.makeTracker()

            tracker.request(pid: 17, kind: .electron)
            tracker.release()
            let writesAfterRelease = ax.writes.count
            tracker.request(pid: 17, kind: .electron)  // flush fails; must not write true
            check(ax.writes.count == writesAfterRelease + 1
                  && ax.writes.last == WriteCall(pid: 17, attribute: "AXManualAccessibility", value: false),
                  "hung flush sends only false and does not stack true")
            failOff = false
            tracker.release()
            check(ax.writes.last == WriteCall(pid: 17, attribute: "AXManualAccessibility", value: false),
                  "still unreleased until flush/release succeeds")
        }
        print("ok   Electron 44 timed-out release flushes cleanly without sticking scoped mode or timer")
    }

    // 8. VoiceOver active: never writes AXManualAccessibility or AXEnhancedUserInterface, and never clears them on release.
    do {
        let ax = FakeAX()
        ax.running = [18, 19]
        ax.voiceOver = true
        ax.readHandler = { _, _ in .value(false) }
        ax.writeHandler = { _, _, _ in .ok }
        let tracker = ax.makeTracker()

        tracker.request(pid: 18, kind: .electron)
        tracker.request(pid: 19, kind: .browser)
        tracker.release()
        check(ax.writes.isEmpty, "VoiceOver active suppresses all writes")

        // VoiceOver turns on mid-dictation: release must not switch off VoiceOver's flags.
        ax.voiceOver = false
        tracker.request(pid: 19, kind: .browser)
        check(ax.writes == [WriteCall(pid: 19, attribute: "AXEnhancedUserInterface", value: true)], "browser enabled before VO")
        ax.voiceOver = true
        tracker.release()
        check(ax.writes == [WriteCall(pid: 19, attribute: "AXEnhancedUserInterface", value: true)],
              "release skips switch-off when VoiceOver turned on mid-dictation")
        print("ok   VoiceOver active suppresses toggles and mid-dictation release")
    }

    // 9. Multi-app switch mid-dictation: Electron, browser, and native app each get the right switch and cleanup.
    do {
        let ax = FakeAX()
        ax.running = [20, 21, 22]
        ax.readHandler = { pid, attr in
            if pid == 20 && attr == "AXManualAccessibility" { return .value(false) }
            if pid == 21 && attr == "AXEnhancedUserInterface" { return .value(false) }
            return .unsupported
        }
        ax.writeHandler = { pid, _, _ in pid == 21 ? .unsupported : .ok }  // Chromium answers error even when applying
        let tracker = ax.makeTracker()

        tracker.request(pid: 20, kind: .electron)
        tracker.request(pid: 21, kind: .browser)
        tracker.request(pid: 22, kind: .other)
        tracker.request(pid: 22, kind: .other)  // native app not re-read on follow polls
        check(ax.reads == [
            ReadCall(pid: 20, attribute: "AXManualAccessibility"),
            ReadCall(pid: 21, attribute: "AXEnhancedUserInterface"),
            ReadCall(pid: 22, attribute: "AXManualAccessibility"),
        ], "exact reads across electron, browser and native apps")

        tracker.release()
        check(ax.writes == [
            WriteCall(pid: 20, attribute: "AXManualAccessibility", value: true),
            WriteCall(pid: 21, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 20, attribute: "AXManualAccessibility", value: false),
            WriteCall(pid: 21, attribute: "AXEnhancedUserInterface", value: false),
        ], "both electron and browser released in deterministic order; native untouched")
        print("ok   mid-dictation app switch releases electron and browser only")
    }

    // 10. Browser AXEnhancedUserInterface timeout confirms on next poll without repeating when applied.
    do {
        let ax = FakeAX()
        ax.running = [23]
        var enhancedOn = false
        var firstWrite = true
        ax.readHandler = { _, attr in attr == "AXEnhancedUserInterface" ? .value(enhancedOn) : .unsupported }
        ax.writeHandler = { _, _, val in
            if val && firstWrite {
                firstWrite = false
                enhancedOn = true  // applied despite timing out
                return .cannotComplete
            }
            enhancedOn = val
            return .ok
        }
        let tracker = ax.makeTracker()

        tracker.request(pid: 23, kind: .browser)
        tracker.request(pid: 23, kind: .browser)  // confirms it took; must not rewrite true
        tracker.release()
        check(ax.writes == [
            WriteCall(pid: 23, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 23, attribute: "AXEnhancedUserInterface", value: false),
        ], "browser timeout confirmation avoids duplicate true write and still releases")
        print("ok   browser timeout confirms without restarting countdown")
    }

    // 11. Stale retry from Dictation 1 does not fire during Dictation 2 even while Dictation 2's first read times out.
    do {
        let ax = FakeAX()
        ax.running = [24]
        var phase = 0
        ax.readHandler = { _, _ in phase == 0 ? .value(false) : .cannotComplete }
        ax.writeHandler = { _, _, val in val ? .ok : .cannotComplete }
        let tracker = ax.makeTracker()

        tracker.request(pid: 24, kind: .electron)
        tracker.release()
        check(ax.scheduledRetries.count == 1, "retry scheduled after failed release")

        phase = 1
        tracker.request(pid: 24, kind: .electron)  // read times out so asked is still empty, but active is true
        let writesBefore = ax.writes.count
        let staleRetry = ax.scheduledRetries.removeFirst().1
        staleRetry()
        check(ax.writes.count == writesBefore, "stale idle retry stands down while active even before asked fills")
        print("ok   stale retry stands down while a new dictation's first read is pending")
    }

    // 12. Browser confirmEnhanced retries write when initial timed-out write did not apply.
    do {
        let ax = FakeAX()
        ax.running = [25]
        var enhancedOn = false
        var firstWrite = true
        ax.readHandler = { _, attr in attr == "AXEnhancedUserInterface" ? .value(enhancedOn) : .unsupported }
        ax.writeHandler = { _, _, val in
            if val && firstWrite {
                firstWrite = false
                return .cannotComplete  // did NOT apply
            }
            enhancedOn = val
            return .ok
        }
        let tracker = ax.makeTracker()

        tracker.request(pid: 25, kind: .browser)
        tracker.request(pid: 25, kind: .browser)  // sees false, retries true and clears unconfirmed
        tracker.request(pid: 25, kind: .browser)  // now asked & confirmed: no more writes
        tracker.release()
        check(ax.writes == [
            WriteCall(pid: 25, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 25, attribute: "AXEnhancedUserInterface", value: true),
            WriteCall(pid: 25, attribute: "AXEnhancedUserInterface", value: false),
        ], "browser confirmEnhanced retries once when unapplied, then stops and releases")
        print("ok   browser confirmEnhanced retries when timed-out write did not apply")
    }

    // 13. appKind classifies Electron, Chromium/Gecko browsers, and native apps by bundle contents.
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
}

@main
struct PillAccessibilityTestRunner {
    static func main() {
        runTests()
        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
        print("all 13 pill accessibility cases passed")
    }
}
