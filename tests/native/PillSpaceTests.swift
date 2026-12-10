import AppKit
import CoreGraphics
import Darwin
import Foundation

// Tests for Pill Space-membership recovery, panel renewal and hide/show lifecycle
// (v2t/native/Voice2Text.swift). Built and run by tests/native/run.zsh against the
// real Pill slice of Voice2Text.swift with `-pillPlacement bottom` (no AX writes)
// and `opacity = 0` (no visible pixels on screen).

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

/// Run a single action inside its own autoreleasepool, matching one turn of
/// `NSApplication.run()`.
@discardableResult
func step<T>(_ body: () -> T) -> T {
    autoreleasepool(invoking: body)
}

func spin(_ seconds: TimeInterval) {
    let deadline = Date(timeIntervalSinceNow: seconds)
    repeat {
        autoreleasepool {
            let until = min(deadline, Date(timeIntervalSinceNow: 0.02))
            if let event = NSApp.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            NSApp.updateWindows()
        }
    } while Date() < deadline
}

func waitUntil(_ timeout: TimeInterval, stepInterval: TimeInterval = 0.02, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if autoreleasepool(invoking: condition) { return true }
        spin(stepInterval)
    }
    return autoreleasepool(invoking: condition)
}

/// All WindowServer window numbers owned by this process at `.statusBar` level (25).
func myPillWindowNumbers() -> Set<Int> {
    autoreleasepool {
        let myPID = getpid()
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        guard let raw = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var ids: Set<Int> = []
        for info in raw {
            guard (info[kCGWindowOwnerPID as String] as? Int32) == myPID,
                  (info[kCGWindowLayer as String] as? Int) == statusLevel,
                  let wid = info[kCGWindowNumber as String] as? Int
            else { continue }
            ids.insert(wid)
        }
        return ids
    }
}

/// Currently ordered-in (visible) AppKit window numbers owned by this process.
func visibleWindowNumbers() -> Set<Int> {
    autoreleasepool {
        Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
    }
}

func makeSilentPill(logs: UnsafeMutablePointer<[String]>? = nil) -> Pill {
    let pill = Pill()
    pill.opacity = 0
    if let logs {
        pill.onLog = { logs.pointee.append($0) }
    }
    return pill
}

/// Run a test case inside its own autoreleasepool, then assert every AppKit and
/// WindowServer window it created is destroyed once the pool drains.
func runCase(_ name: String, line: Int = #line, _ body: () -> Void) {
    autoreleasepool(invoking: body)
    let cleaned = waitUntil(1.5) { myPillWindowNumbers().isEmpty && NSApp.windows.isEmpty }
    check(cleaned, "\(name): leaked windows after teardown (NS=\(NSApp.windows.map(\.windowNumber)), CG=\(myPillWindowNumbers()))", line: line)
    print("ok   \(name)")
}

func runTests() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    guard NSScreen.main != nil else {
        print("skip pill space tests: no display attached")
        return
    }

    // 1. Fresh panel on every show() and clean disposal of the old WindowServer window.
    runCase("fresh panel on every show and old window destroyed") {
        var logs: [String] = []
        let pill = makeSilentPill(logs: &logs)
        defer { pill.teardown() }

        let firstID = step { () -> Int in
            pill.update(phase: "recording", partial: "", liveTranscript: false)
            return pill.panelNumber
        }
        check(firstID > 0, "first show assigns a real windowNumber")
        check(pill.isPanelVisible && visibleWindowNumbers() == [firstID], "only first panel is ordered in")
        check(waitUntil(0.5) { myPillWindowNumbers().contains(firstID) },
              "first window \(firstID) exists in WindowServer")
        check(logs.contains(where: { $0.contains("pill shown:") && $0.contains("wid \(firstID)") }),
              "shown log records windowNumber")

        step { pill.update(phase: "idle", partial: "", liveTranscript: false) }
        check(waitUntil(1.0) { visibleWindowNumbers().isEmpty && !myPillWindowNumbers().contains(firstID) },
              "hide() completion orders out and destroys window \(firstID), got NS=\(visibleWindowNumbers()) CG=\(myPillWindowNumbers())")

        let secondID = step { () -> Int in
            pill.update(phase: "recording", partial: "", liveTranscript: false)
            return pill.panelNumber
        }
        check(secondID > 0 && secondID != firstID, "second show creates a fresh panel (\(firstID) -> \(secondID))")
        check(visibleWindowNumbers() == [secondID], "only second panel \(secondID) is visible, got \(visibleWindowNumbers())")
        check(waitUntil(0.5) { myPillWindowNumbers() == [secondID] },
              "exactly one layer-25 window exists after second show, got \(myPillWindowNumbers())")
    }

    // 2. Mid-dictation Space loss heals immediately on activeSpaceDidChangeNotification,
    //    including back-to-back Space swipes within the failure cooldown window.
    runCase("activeSpaceDidChangeNotification heals single and back-to-back Space switches immediately") {
        var logs: [String] = []
        let pill = makeSilentPill(logs: &logs)
        defer { pill.teardown() }

        let id1 = step { () -> Int in
            pill.update(phase: "recording", partial: "", liveTranscript: false)
            return pill.panelNumber
        }
        pill.isPanelOnActiveSpace = { $0.windowNumber != id1 }

        step { NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil) }
        let healed1 = waitUntil(0.15) { pill.panelNumber != id1 && pill.isPanelVisible }
        let id2 = pill.panelNumber
        check(healed1, "activeSpaceDidChangeNotification rebuilds an off-space panel immediately")
        check(id2 > 0 && id2 != id1, "replacement panel has a new windowNumber")
        check(visibleWindowNumbers() == [id2], "only replacement panel \(id2) is visible, got \(visibleWindowNumbers())")

        // Immediate second swipe to another Space (within 1 s) also heals without waiting for cooldown.
        pill.isPanelOnActiveSpace = { $0.windowNumber != id2 }
        step { NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil) }
        let healed2 = waitUntil(0.15) { pill.panelNumber != id2 && pill.isPanelVisible }
        let id3 = pill.panelNumber
        check(healed2 && id3 != id2, "back-to-back Space swipe heals immediately without waiting for cooldown")
        check(visibleWindowNumbers() == [id3], "only third panel \(id3) is visible, got \(visibleWindowNumbers())")
        check(logs.filter { $0.contains("pill rebuilt: was off the active space") }.count == 2,
              "both rebuilds logged")
    }

    // 3. Mid-dictation silent Space loss heals via follow() timer without any Space notification.
    runCase("follow() timer heals silent Space loss without a notification") {
        var logs: [String] = []
        let pill = makeSilentPill(logs: &logs)
        defer { pill.teardown() }

        let oldID = step { () -> Int in
            pill.update(phase: "recording", partial: "", liveTranscript: false)
            return pill.panelNumber
        }
        pill.isPanelOnActiveSpace = { $0.windowNumber != oldID }

        let healed = waitUntil(1.5) { pill.panelNumber != oldID && pill.isPanelVisible }
        let newID = pill.panelNumber
        check(healed, "follow() timer heals off-space panel within 1.5 s without a notification")
        check(visibleWindowNumbers() == [newID], "only rebuilt panel \(newID) is visible, got \(visibleWindowNumbers())")
        check(logs.filter { $0.contains("pill rebuilt: was off the active space") }.count == 1,
              "rebuilt logged once on follow() recovery")
    }

    // 4. Cancelled and status phases also recover on Space loss and preserve ignoresMouseEvents.
    runCase("cancelled and status phases heal and preserve ignoresMouseEvents") {
        var logs: [String] = []
        let pill = makeSilentPill(logs: &logs)
        defer { pill.teardown() }

        // 4a: cancelled phase (Undo button clickable -> ignoresMouseEvents == false)
        let cancelledOld = step { () -> Int in
            pill.update(phase: "recording", partial: "", liveTranscript: false)
            pill.update(phase: "cancelled", partial: "", liveTranscript: false)
            return pill.panelNumber
        }
        check(!pill.panelIgnoresMouseEvents, "cancelled phase accepts clicks for Undo")
        pill.isPanelOnActiveSpace = { $0.windowNumber != cancelledOld }
        step { NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil) }
        check(waitUntil(0.15) { pill.panelNumber != cancelledOld && pill.isPanelVisible },
              "cancelled pill heals when off active space")
        check(!pill.panelIgnoresMouseEvents, "rebuilt cancelled pill keeps ignoresMouseEvents == false")

        // 4b: status phase (non-interactive -> ignoresMouseEvents == true)
        pill.isPanelOnActiveSpace = { _ in true }
        let statusOld = step { () -> Int in
            pill.update(phase: "idle", partial: "", liveTranscript: false, lifecycle: ("Loading…", .spinner))
            return pill.panelNumber
        }
        check(pill.panelIgnoresMouseEvents, "status phase ignores mouse events")
        pill.isPanelOnActiveSpace = { $0.windowNumber != statusOld }
        step { NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil) }
        check(waitUntil(0.15) { pill.panelNumber != statusOld && pill.isPanelVisible },
              "status pill heals when off active space")
        check(pill.panelIgnoresMouseEvents, "rebuilt status pill keeps ignoresMouseEvents == true")
    }

    // 5. Rebuild cooldown stops spin loops on an unjoinable Space, and show() resets it.
    runCase("rebuild cooldown stops spin loops and resets on fresh show") {
        let pill = makeSilentPill()
        defer { pill.teardown() }

        var clock: TimeInterval = 100
        pill.now = { clock }
        pill.isPanelOnActiveSpace = { _ in false }

        let id0 = step { () -> Int in
            pill.update(phase: "recording", partial: "", liveTranscript: false)
            return pill.panelNumber
        }

        check(step { pill.keepOnActiveSpace() }, "first off-space check rebuilds")
        let id1 = pill.panelNumber
        check(id1 != id0, "first rebuild produced a new window")

        check(!step { pill.keepOnActiveSpace() }, "immediate repeat on unjoinable Space is throttled")
        check(pill.panelNumber == id1, "window unchanged while throttled")

        clock = 100 + Pill.rebuildCooldown - 0.01
        check(!step { pill.keepOnActiveSpace() }, "just before cooldown still throttled")

        clock = 100 + Pill.rebuildCooldown
        check(step { pill.keepOnActiveSpace() }, "at cooldown boundary rebuild runs again")
        let id2 = pill.panelNumber
        check(id2 != id1, "second rebuild produced a new window")

        // New show() resets the cooldown even if clock has barely advanced.
        step { pill.update(phase: "idle", partial: "", liveTranscript: false) }
        clock += 0.05
        let id3 = step { () -> Int in
            pill.update(phase: "recording", partial: "", liveTranscript: false)
            return pill.panelNumber
        }
        check(step { pill.keepOnActiveSpace() }, "fresh show() resets cooldown")
        check(pill.panelNumber != id3, "rebuild ran right after fresh show()")
    }

    // 6. Hide/show fade race safety (spans 0.15 s hide completion) and zero window leak over 25 cycles.
    runCase("rapid hide/show races stay visible and 25 cycles leak zero windows") {
        let pill = makeSilentPill()
        defer { pill.teardown() }

        // Rapid show -> hide -> show across gaps bracketing the 0.15 s fade-out completion.
        for gap in [0.0, 0.02, 0.06, 0.12, 0.16, 0.22] {
            step { pill.update(phase: "recording", partial: "", liveTranscript: false) }
            step { pill.update(phase: "idle", partial: "", liveTranscript: false) }
            if gap > 0 { spin(gap) }
            let activeID = step { () -> Int in
                pill.update(phase: "recording", partial: "", liveTranscript: false)
                return pill.panelNumber
            }
            spin(0.22)  // let any older hide() completion fire
            check(pill.isPanelVisible && pill.panelNumber == activeID,
                  "active panel \(activeID) survived older hide completion (gap=\(gap)s)")
            check(visibleWindowNumbers() == [activeID],
                  "only active panel \(activeID) is visible after gap=\(gap)s, got \(visibleWindowNumbers())")
        }

        // 25 show/hide cycles leave zero leaked WindowServer windows once hidden.
        for _ in 0..<25 {
            step { pill.update(phase: "recording", partial: "", liveTranscript: false) }
            step { pill.update(phase: "idle", partial: "", liveTranscript: false) }
        }
        check(waitUntil(1.5) { visibleWindowNumbers().isEmpty && myPillWindowNumbers().isEmpty },
              "all layer-25 windows cleaned up after 25 show/hide cycles, left NS=\(visibleWindowNumbers()) CG=\(myPillWindowNumbers())")
    }
}

@main
struct PillSpaceTestRunner {
    static func main() {
        runTests()
        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
        print("all 6 pill space cases passed")
    }
}
