import AppKit
import Carbon.HIToolbox
import Foundation
import SQLite3

// Tests for RecentDictationsStore, RecentDictationsAnchor, RecentDictationsPaster,
// RecentDictationsView and RecentDictationsController (v2t/native/RecentDictationsMenu.swift, #225).
// Built and run by tests/native/run.zsh against the real Pill slice + RecentDictationsMenu.swift.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

final class FakePasteboard: RecentPasteboardClient {
    private(set) var changeCount: Int = 1
    var items: [[(NSPasteboard.PasteboardType, Data)]] = []

    var stringValue: String? {
        for item in items {
            if let pair = item.first(where: { $0.0 == .string }) {
                return String(data: pair.1, encoding: .utf8)
            }
        }
        return nil
    }

    func snapshotItems() -> [[(NSPasteboard.PasteboardType, Data)]] { items }

    func clearContents() {
        items = []
        changeCount += 1
    }

    @discardableResult
    func setString(_ string: String) -> Bool {
        items = [[(.string, Data(string.utf8))]]
        changeCount += 1
        return true
    }

    func restoreItems(_ restored: [[(NSPasteboard.PasteboardType, Data)]]) {
        items = restored
        changeCount += 1
    }
}

func spinMainLoop(_ seconds: TimeInterval) {
    let deadline = Date(timeIntervalSinceNow: seconds)
    while Date() < deadline {
        CFRunLoopRunInMode(.defaultMode, 0.01, false)
    }
}

func runTests() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()

    // 1. Read-only history.sqlite loading: newest 10, clean-with-raw-fallback, skips empty rows, read-only permissions.
    do {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("v2t-recent-test-\(UUID().uuidString)")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("missing.sqlite")
        check(RecentDictationsStore.load(historyURL: missing).isEmpty, "missing DB returns empty")
        check(!fm.fileExists(atPath: missing.path), "read-only load never creates missing DB file")

        let dbURL = dir.appendingPathComponent("history.sqlite")
        var db: OpaquePointer?
        check(sqlite3_open(dbURL.path, &db) == SQLITE_OK, "create temp sqlite")
        let schema = """
            CREATE TABLE transcriptions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts TEXT,
                raw TEXT,
                clean TEXT
            );
            """
        check(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK, "create schema")
        for i in 1...12 {
            let sql = "INSERT INTO transcriptions (ts, raw, clean) VALUES ('2026-12-13T10:\(String(format: "%02d", i)):00Z', 'raw \(i)', 'clean \(i)');"
            check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "insert row \(i)")
        }
        // Row 13: empty clean, falls back to raw.
        check(sqlite3_exec(db, "INSERT INTO transcriptions (ts, raw, clean) VALUES ('2026-12-13T10:13:00Z', 'raw fallback 13', '');", nil, nil, nil) == SQLITE_OK, "insert fallback")
        // Row 14: blank/whitespace row, skipped.
        check(sqlite3_exec(db, "INSERT INTO transcriptions (ts, raw, clean) VALUES ('2026-12-13T10:14:00Z', '   ', NULL);", nil, nil, nil) == SQLITE_OK, "insert blank")
        // Row 15: NULL clean, non-empty raw.
        check(sqlite3_exec(db, "INSERT INTO transcriptions (ts, raw, clean) VALUES ('2026-12-13T10:15:00.500Z', 'raw only 15', NULL);", nil, nil, nil) == SQLITE_OK, "insert raw only")
        sqlite3_close(db)

        // Mark DB strictly read-only to prove SQLITE_OPEN_READONLY never attempts writes.
        try! fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: dbURL.path)
        let loaded = RecentDictationsStore.load(historyURL: dbURL)
        check(loaded.count == 10, "default limit loads 10 entries, got \(loaded.count)")
        check(loaded[0].text == "raw only 15" && loaded[0].date != nil, "newest row uses raw fallback + fractional ISO date, got \(loaded[0])")
        check(loaded[1].text == "raw fallback 13", "second row uses raw when clean is empty, got \(loaded[1])")
        check(loaded[2].text == "clean 12", "third row skips blank row 14 and picks clean 12, got \(loaded[2])")
        check(loaded.last?.text == "clean 5", "10th row is clean 5, got \(loaded.last?.text ?? "nil")")
        print("ok   RecentDictationsStore reads newest 10 read-only with clean/raw fallback")
    }

    // 2. Relative date formatting matches iOS HistoryPanel.when (#278).
    do {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = ISO8601DateFormatter().date(from: "2026-12-13T15:30:00Z")!
        check(RecentDictationsStore.formatWhen(now.addingTimeInterval(-15), now: now, calendar: cal) == "now", "< 60s -> now")
        check(RecentDictationsStore.formatWhen(now.addingTimeInterval(-240), now: now, calendar: cal) == "4 min", "4 min")
        check(RecentDictationsStore.formatWhen(now.addingTimeInterval(-25 * 3600), now: now, calendar: cal) == "Yesterday", "Yesterday")
        let sameDay = RecentDictationsStore.formatWhen(now.addingTimeInterval(-2 * 3600), now: now, calendar: cal)
        check(!sameDay.isEmpty && sameDay != "now" && sameDay != "Yesterday", "same-day short time, got \(sameDay)")
        let fourDaysAgo = RecentDictationsStore.formatWhen(now.addingTimeInterval(-4 * 86400), now: now, calendar: cal)
        check(!fourDaysAgo.isEmpty && fourDaysAgo != "Yesterday", "weekday within 6 days, got \(fourDaysAgo)")
        let older = RecentDictationsStore.formatWhen(now.addingTimeInterval(-20 * 86400), now: now, calendar: cal)
        check(older.contains("23") || older.contains("Nov"), "older date includes day/month, got \(older)")
        check(RecentDictationsStore.preview("hello\n   world\tthere") == "hello world there", "preview collapses whitespace")
        print("ok   RecentDictationsStore date formatting and preview match iPhone wording")
    }

    // 3. Caret-anchored placement reuses Pill.Focus rules, flips above near bottom, and respects multi-monitor.
    do {
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = NSRect(x: 1440, y: 0, width: 1440, height: 900)
        let menuSize = NSSize(width: 372, height: 240)

        // Room below caret -> opens below caret.
        let midCaret = Pill.Focus(caret: NSRect(x: 300, y: 500, width: 2, height: 18))
        let below = RecentDictationsAnchor.origin(
            for: menuSize, focus: midCaret, mouse: NSPoint(x: 100, y: 100),
            screens: [primary], fallbackScreen: primary)
        check(below.y == 500 - RecentDictationsAnchor.caretGap - menuSize.height,
              "opens below caret when room exists, got \(below)")
        check(below.x == 300 - 12, "aligns near caret.minX, got \(below)")

        // Caret near bottom edge -> flips cleanly above caret.
        let lowCaret = Pill.Focus(caret: NSRect(x: 300, y: 80, width: 2, height: 18))
        let above = RecentDictationsAnchor.origin(
            for: menuSize, focus: lowCaret, mouse: NSPoint(x: 100, y: 100),
            screens: [primary], fallbackScreen: primary)
        check(above.y == 80 + 18 + RecentDictationsAnchor.caretGap,
              "flips above caret near bottom edge, got \(above)")

        // Caret near right edge -> clamped inside screen.
        let rightCaret = Pill.Focus(caret: NSRect(x: 1380, y: 500, width: 2, height: 18))
        let clamped = RecentDictationsAnchor.origin(
            for: menuSize, focus: rightCaret, mouse: .zero,
            screens: [primary], fallbackScreen: primary)
        check(clamped.x + menuSize.width <= primary.maxX - RecentDictationsAnchor.margin,
              "clamped inside right edge, got \(clamped)")

        // Empty compact editable field -> anchors beside box start (like Pill.place).
        let emptyBox = Pill.Focus(caret: nil, box: NSRect(x: 200, y: 400, width: 400, height: 40), atStart: true, editable: true)
        let fromBox = RecentDictationsAnchor.origin(
            for: menuSize, focus: emptyBox, mouse: NSPoint(x: 1000, y: 700),
            screens: [primary], fallbackScreen: primary)
        check(abs(fromBox.x - (200 + 16 - 12)) < 1, "anchors at empty editable field start, got \(fromBox)")

        // Multi-monitor -> picks secondary screen when caret is there.
        let secondCaret = Pill.Focus(caret: NSRect(x: 1600, y: 500, width: 2, height: 18))
        let onSecond = RecentDictationsAnchor.origin(
            for: menuSize, focus: secondCaret, mouse: NSPoint(x: 100, y: 100),
            screens: [primary, secondary], fallbackScreen: primary)
        check(onSecond.x >= secondary.minX, "opens on secondary display containing caret, got \(onSecond)")
        print("ok   RecentDictationsAnchor places below/above caret, empty editable boxes, and multi-monitor")
    }

    // 4. Paster: save/restore multi-type clipboard, respect external overwrites, back-to-back pastes, copy mode, no-AX fallback.
    do {
        let pb = FakePasteboard()
        let rtfType = NSPasteboard.PasteboardType.rtf
        pb.items = [[(.string, Data("original clip".utf8)), (rtfType, Data("{\\rtf1 hi}".utf8))]]
        var cmdVCount = 0
        var scheduled: [(delay: TimeInterval, cancelled: Bool, work: () -> Void)] = []
        var axTrusted = true

        let paster = RecentDictationsPaster(
            pasteboard: pb,
            canPostPaste: { axTrusted },
            postCommandV: { cmdVCount += 1 },
            scheduleRestore: { delay, work in
                let idx = scheduled.count
                scheduled.append((delay, false, work))
                return { scheduled[idx].cancelled = true }
            }
        )

        // Normal paste saves multi-type clipboard, posts Cmd+V, restores after 2.0 s.
        paster.paste("first dictation")
        check(cmdVCount == 1 && pb.stringValue == "first dictation", "paste writes text and posts Cmd+V")
        check(scheduled.count == 1 && scheduled[0].delay == RecentDictationsPaster.clipboardRestoreDelay,
              "restore scheduled at CLIPBOARD_RESTORE_S (2.0 s)")
        scheduled[0].work()
        check(pb.stringValue == "original clip" && pb.items[0].count == 2,
              "restore brings back all original pasteboard representations")

        // Back-to-back pastes before restore timer fires still restore the user's ORIGINAL clipboard.
        paster.paste("second dictation")
        paster.paste("third dictation")
        check(cmdVCount == 3 && pb.stringValue == "third dictation", "second and third pastes run")
        check(scheduled[1].cancelled, "first pending restore timer cancelled when second paste starts")
        scheduled[2].work()
        check(pb.stringValue == "original clip",
              "back-to-back pastes restore original clipboard, not intermediate dictation, got \(pb.stringValue ?? "nil")")

        // External clipboard write before timer fires -> restore keeps the user's new clipboard.
        paster.paste("fourth dictation")
        pb.setString("user copied something else")
        scheduled[3].work()
        check(pb.stringValue == "user copied something else",
              "restore skips when clipboard changed externally")

        // Copy mode cancels any pending paste restore and keeps copied text on clipboard.
        paster.paste("fifth dictation")
        let countBeforeCopy = cmdVCount
        paster.copy("copied only")
        check(cmdVCount == countBeforeCopy, "copy never posts Cmd+V")
        check(scheduled[4].cancelled && pb.stringValue == "copied only",
              "copy cancels pending restore and writes text directly")

        // Without Accessibility, paste falls back to copying instead of posting a no-op Cmd+V.
        axTrusted = false
        let countBeforeFallback = cmdVCount
        paster.paste("fallback copy")
        check(cmdVCount == countBeforeFallback && pb.stringValue == "fallback copy",
              "without Accessibility, paste falls back to copy")
        print("ok   RecentDictationsPaster preserves clipboard, handles back-to-back/copy/no-AX cleanly")
    }

    // 5. View + Controller keyboard/mouse/Option-copy/VoiceOver/non-blocking open lifecycle.
    do {
        let pb = FakePasteboard()
        pb.setString("saved")
        var cmdVCount = 0
        var restoreWorks: [() -> Void] = []
        let paster = RecentDictationsPaster(
            pasteboard: pb,
            canPostPaste: { true },
            postCommandV: { cmdVCount += 1 },
            scheduleRestore: { _, work in
                restoreWorks.append(work)
                return {}
            }
        )

        let entries = [
            RecentDictation(id: 3, date: Date().addingTimeInterval(-30), text: "Ship the Mac app release today"),
            RecentDictation(id: 2, date: Date().addingTimeInterval(-300), text: "Check the Bluetooth headset audio levels"),
            RecentDictation(id: 1, date: Date().addingTimeInterval(-90_000), text: "Remember to update the changelog"),
        ]

        // Empty state view wording.
        let emptyView = RecentDictationsView(entries: [])
        var emptyTexts: [String] = []
        func collectLabels(_ v: NSView, into out: inout [String]) {
            if let tf = v as? NSTextField, !tf.isHidden { out.append(tf.stringValue) }
            v.subviews.forEach { collectLabels($0, into: &out) }
        }
        collectLabels(emptyView, into: &emptyTexts)
        check(emptyTexts.contains("Recent dictations") && emptyTexts.contains("No dictations yet"),
              "empty view matches iOS wording, got \(emptyTexts)")

        let controller = RecentDictationsController(
            historyURL: { URL(fileURLWithPath: "/nonexistent/history.sqlite") },
            readCaretAnchor: { _ in /* intentionally hung for timeout test below */ },
            paster: paster
        )
        controller.opacity = 0
        controller.anchorTimeout = 0.04
        defer { controller.teardown() }

        // Present 3 entries (no live monitors so tests never steal focus or touch global taps).
        let view = controller.present(entries: entries, focus: nil, mouse: NSPoint(x: 400, y: 400), installLiveMonitors: false)
        check(controller.isOpen && view.selectedIndex == 0, "panel opens with row 0 selected")

        // Arrow navigation wraps cleanly.
        check(controller.handleKey(keyCode: UInt16(kVK_DownArrow), modifiers: []), "Down arrow handled")
        check(view.selectedIndex == 1, "Down arrow moves to row 1")
        check(controller.handleKey(keyCode: UInt16(kVK_UpArrow), modifiers: []), "Up arrow handled")
        check(view.selectedIndex == 0, "Up arrow moves back to row 0")
        check(controller.handleKey(keyCode: UInt16(kVK_UpArrow), modifiers: []), "Up arrow wraps")
        check(view.selectedIndex == 2, "Up arrow wraps from 0 to last row")

        // Option modifier live-updates footer wording and chip.
        view.setOptionHeld(true)
        var optTexts: [String] = []
        collectLabels(view, into: &optTexts)
        check(optTexts.contains(where: { $0.contains("to copy") }) && optTexts.contains("Copy ⌥↩"),
              "Option held updates footer and action chip to Copy, got \(optTexts)")

        // Modifier-guarded isMenuKey never swallows Cmd+1 or out-of-range digits.
        check(!RecentDictationsController.isMenuKey(keyCode: UInt16(kVK_ANSI_1), modifiers: .command, entryCount: 3),
              "Cmd+1 is not swallowed")
        check(!RecentDictationsController.isMenuKey(keyCode: UInt16(kVK_ANSI_9), modifiers: [], entryCount: 3),
              "out-of-range digit 9 is not swallowed when only 3 entries exist")
        check(RecentDictationsController.isMenuKey(keyCode: UInt16(kVK_ANSI_2), modifiers: .option, entryCount: 3),
              "Option+2 is recognized as copy shortcut for entry 2")

        // Option+Return copies row 2 and closes without posting Cmd+V.
        check(controller.handleKey(keyCode: UInt16(kVK_Return), modifiers: .option), "Option+Return handled")
        check(!controller.isOpen, "picking closes panel")
        check(cmdVCount == 0 && pb.stringValue == "Remember to update the changelog",
              "Option+Return copies without pasting, got \(pb.stringValue ?? "nil")")

        // Present again and test Return pastes row 0 via Cmd+V.
        _ = controller.present(entries: entries, focus: nil, mouse: NSPoint(x: 400, y: 400), installLiveMonitors: false)
        check(controller.handleKey(keyCode: UInt16(kVK_Return), modifiers: []), "Return handled")
        spinMainLoop(0.06)
        check(!controller.isOpen && cmdVCount == 1 && pb.stringValue == "Ship the Mac app release today",
              "Return pastes selected row via Cmd+V, cmdV=\(cmdVCount) clip=\(pb.stringValue ?? "nil")")

        // Present again and test VoiceOver accessibilityPerformPress() on row 1.
        let v2 = controller.present(entries: entries, focus: nil, mouse: NSPoint(x: 400, y: 400), installLiveMonitors: false)
        check(v2.rowViews[1].isAccessibilityElement() && v2.rowViews[1].accessibilityRole() == .button,
              "row exposes accessible button")
        check(v2.rowViews[1].accessibilityPerformPress(), "accessibilityPerformPress succeeds")
        spinMainLoop(0.06)
        check(cmdVCount == 2 && pb.stringValue == "Check the Bluetooth headset audio levels",
              "VoiceOver press pastes row 1")

        // Present again and test Escape closes without modifying clipboard.
        let clipBeforeEsc = pb.stringValue
        _ = controller.present(entries: entries, focus: nil, mouse: NSPoint(x: 400, y: 400), installLiveMonitors: false)
        check(controller.handleKey(keyCode: UInt16(kVK_Escape), modifiers: []), "Escape handled")
        check(!controller.isOpen && pb.stringValue == clipBeforeEsc, "Escape closes cleanly")

        // Non-blocking open() behind a hung readCaretAnchor still opens after anchorTimeout.
        let t0 = ProcessInfo.processInfo.systemUptime
        controller.open()
        check(ProcessInfo.processInfo.systemUptime - t0 < 0.02, "open() returns immediately without blocking")
        spinMainLoop(0.08)
        check(controller.isOpen, "hung readCaretAnchor falls back cleanly after anchorTimeout")
        controller.teardown()
        check(!controller.isOpen, "teardown closes panel cleanly")
        print("ok   RecentDictationsView and controller handle keyboard, Option-copy, VoiceOver, and non-blocking open")
    }
}

@main
struct RecentDictationsTestRunner {
    static func main() {
        runTests()
        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
        print("all recent dictations tests passed")
    }
}
