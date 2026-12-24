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

    // 4. The microphone picker: what it offers, which row is picked, and a chosen one that is not connected.
    do {
        let builtIn = InputDeviceInfo(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isDefault: true)
        let desk = InputDeviceInfo(uid: "USB-1", name: "Desk Mic", isDefault: false)
        func rows(_ choice: MicrophoneChoice) -> [String] { choice.options.map { "\($0.id)=\($0.title)" } }
        let connected = ["=System default (MacBook Pro Microphone)", "BuiltInMicrophoneDevice=MacBook Pro Microphone", "USB-1=Desk Mic"]

        var choice = MicrophoneChoice(devices: [builtIn, desk], saved: "")
        check(rows(choice) == connected && choice.selection == "" && !choice.isMissing, "blank picks the default input, got \(rows(choice))")
        for saved in ["USB-1", " desk mic "] {
            choice.saved = saved
            check(rows(choice) == connected && choice.selection == "USB-1" && choice.device == desk && !choice.isMissing,
                  "\(saved) picks the connected microphone, got \(choice.selection)")
        }

        choice.saved = "USB-1"
        choice.devices = [builtIn]
        check(rows(choice) == Array(connected.dropLast()) + ["USB-1=Desk Mic (not connected)"] && choice.selection == "USB-1" && choice.isMissing,
              "unplugged, it stays picked under its own name, got \(rows(choice))")
        let reopened = MicrophoneChoice(devices: [builtIn], saved: "USB-1", lastNames: choice.lastNames)
        check(reopened.missingName == "Desk Mic", "its name outlives the app, got \(reopened.missingName)")
        choice.saved = "00-11-22-33-44-55:input"
        check(rows(choice).last == "00-11-22-33-44-55:input=Chosen microphone (not connected)", "an ID is never shown, got \(rows(choice))")

        let twins = MicrophoneChoice(devices: [desk, InputDeviceInfo(uid: "USB-9", name: "Desk Mic", isDefault: true)], saved: "Desk Mic")
        check(rows(twins) == ["=System default (Desk Mic)", "USB-9=Desk Mic 2", "USB-1=Desk Mic"], "two with one name are told apart, got \(rows(twins))")
        check(twins.selection == "USB-1", "a name two share means Core Audio's first, as in the engine, got \(twins.selection)")
        let three = MicrophoneChoice(devices: [desk, InputDeviceInfo(uid: "BT-1", name: "AirPods", isDefault: false), builtIn], saved: "")
        check(three.options.map(\.id) == ["", "BuiltInMicrophoneDevice", "BT-1", "USB-1"], "the default comes first, then by name, got \(rows(three))")
        check(rows(MicrophoneChoice(devices: [], saved: "")) == ["=System default"], "no microphone at all")
        print("ok   MicrophoneChoice offers the connected microphones and keeps a missing one by name")
    }

    // 5. The monitor hands over the devices at its start, without waiting for a change.
    do {
        let monitor = InputDeviceMonitor()
        var heard: [[InputDeviceInfo]] = []
        monitor.onChange = { heard.append($0) }
        monitor.start()
        let deadline = Date().addingTimeInterval(20)
        while heard.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        monitor.stop()
        check(heard.first == InputAudio.inputDevices()?.list, "the monitor's first list is the Mac's")
        print("ok   InputDeviceMonitor reads the microphones off the main thread")
    }

    // 6. While CoreAudio does not say which there are, or what one of them is, nothing is handed over, and it is asked
    // again. A device that does not say what it is for long does not hold back the others, and is there once it does.
    do {
        let builtIn = InputDeviceInfo(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", isDefault: true)
        let desk = InputDeviceInfo(uid: "USB-1", name: "Desk Mic", isDefault: false)
        let part = (list: [builtIn], isWhole: false), whole = (list: [builtIn, desk], isWhole: true)
        func heard(_ answers: [(list: [InputDeviceInfo], isWhole: Bool)?]) -> [[InputDeviceInfo]] {
            var left = answers, heard: [[InputDeviceInfo]] = []
            let monitor = InputDeviceMonitor(read: { left.count > 1 ? left.removeFirst() : left[0] }, retryAfter: 0.01)
            monitor.onChange = { heard.append($0) }
            monitor.start()
            let deadline = Date().addingTimeInterval(20)
            while heard.last != whole.list, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            monitor.stop()
            return heard
        }
        check(heard([nil, nil, nil, nil, nil, whole]) == [whole.list], "it waits for CoreAudio to say which there are")
        check(heard([part, part, whole]) == [whole.list], "it waits for one that does not say what it is yet")
        check(heard([part, part, part, part, whole]) == [part.list, part.list, whole.list], "one that does not for long does not hold back the others")
        print("ok   InputDeviceMonitor asks again when CoreAudio does not answer")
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
