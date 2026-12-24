import CoreAudio
import Foundation
import SQLite3

/// One live CoreAudio input device for the microphone picker.
struct InputDeviceInfo: Equatable {
    let uid: String
    let name: String
    let isDefault: Bool
}

/// The microphone v2t records with: those connected, the one chosen, and what to call each. The window's picker and
/// the menu both show it; a choice is saved through `AppState.chooseMicrophone`.
struct MicrophoneChoice: Equatable {
    /// In Core Audio's order: of two with one name, a saved name means the first, as in the engine.
    var devices: [InputDeviceInfo] = [] { didSet { noteName() } }
    /// `audio.device`: a device's UID, or a name written by hand; blank follows the Mac's default input. nil when the
    /// engine has no such setting (one older than the app), so there is nothing to pick.
    var saved: String? { didSet { noteName() } }
    /// What the chosen one was called when it was last connected: its UID says nothing to anyone.
    var lastNames: [String: String] = [:]

    private var wanted: String { (saved ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The chosen microphone, if it is connected: the exact UID, else the name in any case, as the engine matches it.
    var device: InputDeviceInfo? {
        guard !wanted.isEmpty else { return nil }
        return devices.first { $0.uid == wanted }
            ?? devices.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
    }

    var isMissing: Bool { !wanted.isEmpty && device == nil }

    /// The row that is picked: blank for the Mac's default input.
    var selection: String { device?.uid ?? wanted }

    /// Every row to offer, as what to save and what to call it: the default input first, then by name.
    var options: [(id: String, title: String)] {
        var rows: [(id: String, title: String)] = [("", defaultName.map { "System default (\($0))" } ?? "System default")]
        let sorted = devices.sorted { one, other in
            if one.isDefault != other.isDefault { return one.isDefault }
            return title(of: one).localizedCaseInsensitiveCompare(title(of: other)) == .orderedAscending
        }
        rows += sorted.map { ($0.uid, title(of: $0)) }
        if isMissing { rows.append((selection, "\(missingName) (not connected)")) }
        return rows
    }

    var defaultName: String? { devices.first(where: \.isDefault)?.name }
    var missingName: String { lastNames[wanted] ?? "Chosen microphone" }

    /// Two microphones of one model share a name, so the second is "Desk Mic 2".
    private func title(of device: InputDeviceInfo) -> String {
        let twins = devices.filter { $0.name == device.name }.map(\.uid).sorted()
        guard let place = twins.firstIndex(of: device.uid), place > 0 else { return device.name }
        return "\(device.name) \(place + 1)"
    }

    private mutating func noteName() {
        if let device, lastNames != [wanted: device.name] { lastNames = [wanted: device.name] }
    }
}

/// Reads the Mac's input devices (CoreAudio, falling back to the newest dictation
/// in `history.sqlite`), monitors hot-plug/default changes, and formats near-silent
/// warnings from `run/status.json` for the menu bar (#26).
enum InputAudio {
    static let soundInputSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              let text = value?.takeRetainedValue() as String?
        else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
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
        return deviceID
    }

    /// Whether it can record; nil when CoreAudio does not say.
    private static func hasInputChannels(_ deviceID: AudioDeviceID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr else { return status == kAudioHardwareUnknownPropertyError ? false : nil }
        guard dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { return false }
        let byteCount = Int(dataSize)
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, raw) == noErr else {
            return nil
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    /// CoreAudio's live default input device name right now, or nil when no input device
    /// is available or CoreAudio refuses the query.
    static func defaultInputDeviceName() -> String? {
        guard let deviceID = defaultInputDeviceID() else { return nil }
        return stringProperty(deviceID, selector: kAudioDevicePropertyDeviceNameCFString)
    }

    /// Live CoreAudio input devices, in its order, and whether those are all: one that is connected may not say what
    /// it is for a moment. nil when CoreAudio does not say which there are.
    static func inputDevices() -> (list: [InputDeviceInfo], isWhole: Bool)? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        ) == noErr else {
            return nil
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs
        ) == noErr else {
            return nil
        }
        let defaultID = defaultInputDeviceID()
        var isWhole = true
        let list: [InputDeviceInfo] = deviceIDs.compactMap { id in
            let canRecord = hasInputChannels(id)
            guard id != kAudioObjectUnknown, canRecord != false else { return nil }
            guard canRecord == true,
                  let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, selector: kAudioDevicePropertyDeviceNameCFString)
            else {
                isWhole = false
                return nil
            }
            return InputDeviceInfo(uid: uid, name: name, isDefault: id == defaultID)
        }
        return (list, isWhole)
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

/// Watches CoreAudio for input device connect/disconnect and default-input changes.
/// Both the callbacks and the reads run on a queue of their own: CoreAudio can take a while to answer just when a
/// headset connects, and the main thread would wait with it.
final class InputDeviceMonitor {
    /// The input devices, on the main queue: once at the start, then at each change.
    var onChange: (([InputDeviceInfo]) -> Void)?
    private let read: () -> (list: [InputDeviceInfo], isWhole: Bool)?
    private let retryAfter: Double
    private let queue = DispatchQueue(label: "com.lucharo.voice2text.input-devices")
    private var handler: AudioObjectPropertyListenerBlock?
    private var registered = false
    /// The next look at a list that is not whole. Touched on `queue` only.
    private var retry: DispatchWorkItem?

    init(read: @escaping () -> (list: [InputDeviceInfo], isWhole: Bool)? = InputAudio.inputDevices, retryAfter: Double = 1) {
        (self.read, self.retryAfter) = (read, retryAfter)
    }

    deinit {
        stop()
    }

    func start() {
        guard !registered else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.report() }
        handler = block
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, block
            )
        }
        registered = true
        queue.async { [weak self] in self?.report() }
    }

    /// On `queue`. While CoreAudio does not say, the list there was stays, and it is asked again, less and less often.
    /// A list that is not whole is handed over only after a while: a device that never says what it is would hold back
    /// the others.
    private func report(waiting: Double? = nil) {
        retry?.cancel()
        let wait = waiting ?? retryAfter, devices = read()
        if let devices, devices.isWhole || wait > 2 * retryAfter {
            DispatchQueue.main.async { [weak self] in self?.onChange?(devices.list) }
        }
        guard devices?.isWhole != true else { return }
        let longer = min(2 * wait, 10 * retryAfter)
        let next = DispatchWorkItem { [weak self] in self?.report(waiting: longer) }
        retry = next
        queue.asyncAfter(deadline: .now() + wait, execute: next)
    }

    func stop() {
        guard registered, let block = handler else { return }
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, block
            )
        }
        handler = nil
        registered = false
    }
}
