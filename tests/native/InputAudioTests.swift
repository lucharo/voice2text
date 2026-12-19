import AppKit
import Foundation
import SQLite3

// Tests for InputAudio and MenuWarningView (v2t/native/InputAudio.swift, v2t/native/MenuViews.swift, #26).
// Built and run by tests/native/run.zsh.

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

func makeHistoryDB(at url: URL, rows: [(Int, String?)]) {
    var db: OpaquePointer?
    precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let create = "CREATE TABLE transcriptions (id INTEGER PRIMARY KEY, clean TEXT, device TEXT)"
    precondition(sqlite3_exec(db, create, nil, nil, nil) == SQLITE_OK)
    for (id, device) in rows {
        var stmt: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, "INSERT INTO transcriptions (id, clean, device) VALUES (?, 'hello', ?)", -1, &stmt, nil) == SQLITE_OK)
        sqlite3_bind_int(stmt, 1, Int32(id))
        if let device {
            sqlite3_bind_text(stmt, 2, (device as NSString).utf8String, -1, nil)
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        precondition(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)
    }
}

final class ClickTarget: NSObject {
    var clicks = 0
    @objc func tapped() { clicks += 1 }
}

func runTests() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("v2t-input-audio-tests-\(getpid())")
    try? fm.removeItem(at: root)
    try! fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. Live CoreAudio default input wins over history.sqlite; nil/empty falls back to newest non-empty history device.
    do {
        let dbURL = root.appendingPathComponent("history.sqlite")
        makeHistoryDB(at: dbURL, rows: [
            (1, "Old USB Mic"),
            (2, "WH-1000XM5 Hands-Free"),
            (3, nil),
            (4, ""),
        ])
        check(InputAudio.lastHistoryDevice(historyURL: dbURL) == "WH-1000XM5 Hands-Free",
              "lastHistoryDevice skips NULL and empty rows to return newest non-empty device")
        check(InputAudio.currentInputDevice(historyURL: dbURL, liveDefault: { "MacBook Pro Microphone" }) == "MacBook Pro Microphone",
              "live CoreAudio default wins over history row")
        check(InputAudio.currentInputDevice(historyURL: dbURL, liveDefault: { nil }) == "WH-1000XM5 Hands-Free",
              "nil live default falls back to newest history device")
        check(InputAudio.currentInputDevice(historyURL: dbURL, liveDefault: { "   " }) == "WH-1000XM5 Hands-Free",
              "blank live default falls back to newest history device")

        let missing = root.appendingPathComponent("missing.sqlite")
        check(InputAudio.currentInputDevice(historyURL: missing, liveDefault: { nil }) == nil,
              "missing history + nil live default returns nil cleanly")
        print("ok   InputAudio resolves live default input with history.sqlite fallback")
    }

    // 2. formatWarning strips redundant System Settings tail, preserves device/level, and handles empty/custom warnings.
    do {
        check(InputAudio.formatWarning("", inputDevice: "MacBook Pro Microphone") == nil, "empty warning returns nil")
        check(InputAudio.formatWarning("   \n ", inputDevice: nil) == nil, "whitespace warning returns nil")

        let raw = "Near-silent audio from LABLABLA: speech-level sound in 0% of 62s (peak 1.00). Check System Settings → Sound → Input."
        let formatted = InputAudio.formatWarning(raw, inputDevice: "LABLABLA")
        check(formatted?.message == "Near-silent audio from LABLABLA: speech-level sound in 0% of 62s (peak 1.00)",
              "stripped redundant settings suffix cleanly, got \(String(describing: formatted?.message))")
        check(formatted?.detail == "Input: LABLABLA · Open Sound Settings",
              "detail shows current input device and click hint, got \(String(describing: formatted?.detail))")

        let noDevice = InputAudio.formatWarning("Near-silent audio: speech-level sound in 0% of 10s (peak 0.01).", inputDevice: nil)
        check(noDevice?.message == "Near-silent audio: speech-level sound in 0% of 10s (peak 0.01)", "strips trailing period")
        check(noDevice?.detail == "Click to open Sound › Input Settings", "fallback detail when device unknown")

        check(InputAudio.soundInputSettingsURL.absoluteString == "x-apple.systempreferences:com.apple.Sound-Settings.extension",
              "Sound Input settings URL matches macOS Sound extension")
        print("ok   InputAudio formats near-silent warnings and targets Sound Input settings URL")
    }

    // 3. MenuWarningView carries a non-colour ⚠︎ symbol and text, sizes to fit wrapped lines, and invokes its action.
    do {
        final class SpyMenu: NSMenu {
            var cancels = 0
            override func cancelTracking() {
                cancels += 1
                super.cancelTracking()
            }
        }
        let target = ClickTarget()
        let view = MenuWarningView(
            message: "Near-silent audio from LABLABLA: speech-level sound in 0% of 62s (peak 1.00)",
            detail: "Input: LABLABLA · Open Sound Settings",
            target: target,
            action: #selector(ClickTarget.tapped)
        )
        let menu = SpyMenu()
        let item = NSMenuItem()
        item.view = view
        menu.addItem(item)

        check(view.frame.height >= 54, "warning view sizes vertically for wrapped text, got \(view.frame.height)")
        var labels: [String] = []
        func collect(_ v: NSView) {
            if let tf = v as? NSTextField { labels.append(tf.stringValue) }
            v.subviews.forEach(collect)
        }
        collect(view)
        check(labels.contains(where: { $0.contains("⚠︎") && $0.contains("Near-silent audio") }),
              "warning view includes ⚠︎ symbol and plain words (not colour alone), got \(labels)")
        check(labels.contains(where: { $0.contains("Input: LABLABLA") }),
              "warning view includes input device secondary text, got \(labels)")
        check(view.isAccessibilityElement() && view.accessibilityRole() == .button,
              "warning view exposes an accessible button element")

        // Accessibility press activates target once and closes the enclosing menu.
        check(view.accessibilityPerformPress(), "accessibilityPerformPress returns true")
        let a11yDeadline = Date(timeIntervalSinceNow: 0.5)
        while target.clicks < 1 && Date() < a11yDeadline {
            CFRunLoopRunInMode(.defaultMode, 0.02, false)
        }
        check(target.clicks == 1, "accessibilityPerformPress invokes target once, got \(target.clicks)")
        check(menu.cancels == 1, "accessibilityPerformPress closes enclosing menu, got \(menu.cancels)")

        // Pointer activation also invokes target once and closes the enclosing menu.
        view.triggerClickForTesting()
        let deadline = Date(timeIntervalSinceNow: 0.5)
        while target.clicks < 2 && Date() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.02, false)
        }
        check(target.clicks == 2, "clicking MenuWarningView invokes its target action, got \(target.clicks)")
        check(menu.cancels == 2, "clicking MenuWarningView closes enclosing menu, got \(menu.cancels)")
        print("ok   MenuWarningView renders ⚠︎ + wrapped text + device detail and supports pointer + VoiceOver press")
    }

    // 4. Device selection helpers match UID or CLI name, surface disconnected picks, and format default labels.
    do {
        let devices = [
            InputDeviceInfo(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isDefault: true),
            InputDeviceInfo(uid: "USB-MIC-1", name: "Blue Yeti", isDefault: false),
        ]
        check(InputAudio.pickerSelection(selected: "", devices: devices) == "",
              "blank selection maps to System default")
        check(InputAudio.pickerSelection(selected: "USB-MIC-1", devices: devices) == "USB-MIC-1",
              "exact UID matches connected device")
        check(InputAudio.pickerSelection(selected: "blue yeti", devices: devices) == "USB-MIC-1",
              "case-insensitive CLI name resolves to live UID")
        check(InputAudio.pickerSelection(selected: "Missing Headset", devices: devices) == "Missing Headset",
              "disconnected mic keeps its configured value visible")
        check(!InputAudio.isSelectedMissing(selected: "", devices: devices),
              "blank selection is never missing")
        check(!InputAudio.isSelectedMissing(selected: "USB-MIC-1", devices: devices),
              "connected device is not missing")
        check(InputAudio.isSelectedMissing(selected: "Missing Headset", devices: devices),
              "unconnected configured mic is flagged missing")
        check(InputAudio.effectiveInputName(selected: "USB-MIC-1", devices: devices, fallbackName: "Other") == "Blue Yeti",
              "effectiveInputName uses matched device name")
        check(InputAudio.effectiveInputName(selected: "Missing Headset", devices: devices, fallbackName: "Other") == "MacBook Pro Microphone",
              "effectiveInputName falls back to live default when selected mic is missing")
        check(InputAudio.systemDefaultLabel(defaultName: "MacBook Pro Microphone") == "System default (MacBook Pro Microphone)",
              "systemDefaultLabel includes active default name")
        check(InputAudio.systemDefaultLabel(defaultName: "   ") == "System default",
              "systemDefaultLabel omits parentheses when default name is blank")
        // Smoke check live CoreAudio enumeration without requiring any specific hardware.
        _ = InputAudio.inputDevices()
        print("ok   InputAudio resolves configured microphones, disconnected states, and default labels")
    }
}

@main
struct InputAudioTestRunner {
    static func main() {
        runTests()
        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
        print("all input audio and warning tests passed")
    }
}
