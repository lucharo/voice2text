import CoreAudio
import Foundation
import SQLite3

/// Reads the Mac's current input device (CoreAudio default input, falling back to the
/// newest dictation in `history.sqlite`) and formats near-silent warnings from
/// `run/status.json` for the menu bar (#26).
enum InputAudio {
    static let soundInputSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!

    /// CoreAudio's live default input device name right now, or nil when no input device
    /// is available or CoreAudio refuses the query.
    static func defaultInputDeviceName() -> String? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(
            deviceID, &nameAddress, 0, nil, &nameSize, &name
        ) == noErr,
              let value = name?.takeRetainedValue() as String?
        else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The `device` recorded for the newest dictation in `history.sqlite`, or nil.
    static func lastHistoryDevice(historyURL: URL) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(historyURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        var stmt: OpaquePointer?
        let query = "SELECT device FROM transcriptions WHERE device IS NOT NULL AND device != '' ORDER BY id DESC LIMIT 1"
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        let trimmed = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Current input device name: live CoreAudio default first, falling back to the last
    /// recorded history row so an active headset is visible before the next dictation.
    static func currentInputDevice(
        historyURL: URL,
        liveDefault: () -> String? = defaultInputDeviceName
    ) -> String? {
        if let live = liveDefault()?.trimmingCharacters(in: .whitespacesAndNewlines), !live.isEmpty {
            return live
        }
        return lastHistoryDevice(historyURL: historyURL)
    }

    /// Cleans the engine's near-silent `warning` string for the menu row: trims the
    /// redundant "Check System Settings → Sound → Input." tail because the row itself
    /// opens Sound › Input when clicked.
    static func formatWarning(_ raw: String, inputDevice: String?) -> (message: String, detail: String)? {
        var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        for suffix in [
            "Check System Settings → Sound → Input.",
            "Check System Settings -> Sound -> Input.",
            "Check System Settings → Sound → Input",
            "Check System Settings -> Sound -> Input",
        ] {
            if body.hasSuffix(suffix) {
                body = String(body.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        if body.hasSuffix(".") {
            body = String(body.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !body.isEmpty else { return nil }
        let detail: String
        if let device = inputDevice?.trimmingCharacters(in: .whitespacesAndNewlines), !device.isEmpty {
            detail = "Input: \(device) · Open Sound Settings"
        } else {
            detail = "Click to open Sound › Input Settings"
        }
        return (body, detail)
    }
}
