import AppKit
import Foundation
import SQLite3

// Tests for InputAudio (v2t/native/InputAudio.swift, #26).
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
}

@main
struct InputAudioTestRunner {
    static func main() {
        runTests()
        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
        print("all input audio tests passed")
    }
}
