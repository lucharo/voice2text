import AppKit
import SQLite3
import SwiftUI

// The Voice2Text window: Models, History and Agents, and the first-run onboarding.
// It only displays what the engine's CLI reports and calls back into the menu app
// (Voice2TextMenu) for every change, so the menu and the window share one path.

/// One row of a model picker, as `v2t config --json` sends it (see v2t/models.py).
struct ModelRow: Identifiable, Equatable {
    let id: String
    let name: String
    let recommended: Bool
    let sizeGB: Double?
    let downloaded: Bool?
    let available: Bool
    let current: Bool
    /// The model that runs when the feature is on (cleanup: even while it is off).
    let chosen: Bool
    let note: String
    let downloadDir: String?
    let pairs: [String]

    init(_ row: [String: Any]) {
        let label = row["label"] as? String ?? "?"
        id = row["id"] as? String ?? label
        recommended = label.hasSuffix(" (default)")
        name = recommended ? String(label.dropLast(" (default)".count)) : label
        sizeGB = row["size_gb"] as? Double
        downloaded = row["downloaded"] as? Bool
        available = row["available"] as? Bool == true
        current = row["current"] as? Bool == true
        chosen = row["chosen"] as? Bool == true
        note = row["note"] as? String ?? ""
        downloadDir = row["download_dir"] as? String
        pairs = (row["set"] as? [[String]] ?? []).flatMap { $0 }
    }

    var size: String { sizeGB.map { String(format: "%.2g GB", $0) } ?? "" }
    var pickable: Bool { available && !pairs.isEmpty }
}

/// One past dictation, read from history.sqlite.
struct HistoryEntry: Identifiable, Equatable {
    let id: Int64
    let date: Date?
    let seconds: Double?
    let raw: String
    let clean: String
    /// From the end of the recording to the transcript, and the cleanup's own time (none when it did not run).
    var speechSeconds: Double? = nil
    var cleanupSeconds: Double? = nil
    /// The app the text went to, as the engine names it.
    var app = ""
}

/// `v2t agents --json`.
struct AgentsStatus: Equatable {
    struct Harness: Identifiable, Equatable {
        let id: String
        let name: String
        let present: Bool
        let instructions: String
        let skillStates: [String]
        let linePresent: Bool

        var skillsState: String {
            if skillStates.allSatisfy({ $0 == "installed" }) { return "installed" }
            if skillStates.contains("outdated") || skillStates.contains("installed") { return "outdated" }
            return "missing"
        }
    }

    let line: String
    let skills: [String]
    let harnesses: [Harness]

    init?(_ json: [String: Any]?) {
        guard let json, let rows = json["harnesses"] as? [[String: Any]] else { return nil }
        line = json["line"] as? String ?? ""
        skills = json["skills"] as? [String] ?? []
        harnesses = rows.map { row in
            Harness(
                id: row["id"] as? String ?? "?", name: row["name"] as? String ?? "?",
                present: row["present"] as? Bool == true, instructions: row["instructions"] as? String ?? "",
                skillStates: (row["skills"] as? [[String: Any]] ?? []).map { $0["state"] as? String ?? "missing" },
                linePresent: row["line_present"] as? Bool == true)
        }
    }
}

enum WindowSection: String, CaseIterable, Identifiable {
    case general, models, dictionary, history, agents
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: "General"
        case .models: "Models"
        case .dictionary: "Dictionary"
        case .history: "History"
        case .agents: "Agents"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .models: "cpu"
        case .dictionary: "character.book.closed"
        case .history: "clock.arrow.circlepath"
        case .agents: "terminal"
        }
    }
}

enum OnboardingStep: Int, CaseIterable {
    case permissions, speechAndCleanup, tryIt
    var number: Int { rawValue + 1 }
    var title: String {
        switch self {
        case .permissions: "Permissions"
        case .speechAndCleanup: "Speech & cleanup"
        case .tryIt: "Try it"
        }
    }
}

/// How cleanup runs across apps: dynamic by frontmost app (recommended), off, or every app.
enum CleanupMode: String, CaseIterable, Identifiable {
    case perApp, off, always
    var id: String { rawValue }
    var label: String {
        switch self {
        case .perApp: "By app"
        case .off: "Off"
        case .always: "Every app"
        }
    }

    var configPairs: [String] {
        switch self {
        case .perApp: ["cleanup.enabled", "true", "cleanup.per_app", "true"]
        case .off: ["cleanup.enabled", "false"]
        case .always: ["cleanup.enabled", "true", "cleanup.per_app", "false"]
        }
    }
}

/// What the window shows. The menu app keeps it current (`Voice2TextMenu.syncAppState`)
/// and sets the actions, each of which goes through the same code as the menu's rows.
final class AppState: ObservableObject {
    @Published var phase = "off"
    @Published var speech: [ModelRow] = []
    @Published var cleanup: [ModelRow] = []
    @Published var cleanupEnabled = true
    @Published var cleanupPerApp = true
    /// cleanup.engine and cleanup.model, kept while cleanup is off.
    @Published var cleanupEngine = ""
    @Published var cleanupModel = ""
    /// The short name of a cleanup model set by hand that no row offers, while cleanup is off.
    @Published var cleanupCustom = ""
    @Published var hotkey = "fn"
    /// fn is the hotkey and macOS's "Press 🌐 key to" still opens emoji or switches input.
    @Published var globeKeyConflict = false
    @Published var microphone = false
    @Published var accessibility = false
    @Published var engineInstalled = true
    @Published var installingEngine = false
    @Published var engineInstallStatus = ""
    @Published var engineInstallError: String?
    @Published var startAtLogin = false
    /// The pill's placement (`Pill.style`'s raw value), the input the engine records from, and live words.
    @Published var pillStyle = "caret"
    @Published var inputDevice = ""
    @Published var microphones = MicrophoneChoice()
    @Published var liveWords = false
    /// The wake phrase (wake.enabled, wake.phrase, wake.silence_s). Nothing shows it listening beyond macOS's
    /// orange microphone dot (Luis, 19 Dec 2026).
    @Published var wakeEnabled = false
    @Published var wakePhrase = "dictate"
    @Published var wakeSilence = 3
    /// No microphone of the Mac's own to listen through (a Mac mini).
    @Published var wakeUnavailable = false
    /// A double-tap's (or Undo's) recording, which the next tap of the key stops.
    @Published var handsFree = false
    /// The dictionary's iCloud sync, as the menu's Dictionary submenu shows it.
    @Published var dictionarySyncAvailable = false
    @Published var dictionarySyncOn = false
    @Published var dictionarySyncLine = ""
    /// dictionary.txt, which the Dictionary page edits; nil until the menu app attaches it.
    var dictionary: PersonalDictionary?
    /// Bytes in the recommended model's download folder while it downloads.
    @Published var downloadedBytes: Int64?
    @Published var section = WindowSection.general
    @Published var onboarding: OnboardingStep?
    @Published var agents: AgentsStatus?
    @Published var agentsBusy = false
    /// Set when the last agents command failed, until the next one succeeds.
    @Published var agentsFailed = false

    var historyFile = URL(fileURLWithPath: "/dev/null")
    var choose: ([String]) -> Void = { _ in }
    /// Writes the literal shortcut through the engine; returns its error, or nil on success.
    var saveHotkey: (String) -> String? = { _ in "Could not save the shortcut." }
    /// While Settings records a shortcut, the engine's hotkey starts nothing, so the keys reach the recorder.
    var pauseHotkey: (Bool) -> Void = { _ in }
    var start: () -> Void = {}
    var installEngine: () -> Void = {}
    var setStartAtLogin: (Bool) -> Void = { _ in }
    var openLog: () -> Void = {}
    var requestMicrophone: () -> Void = {}
    var requestAccessibility: () -> Void = {}
    var openKeyboardSettings: () -> Void = {}
    var choosePill: (String) -> Void = { _ in }
    /// Saves one of `microphones.options`; blank follows the Mac's default input.
    func chooseMicrophone(_ id: String) { choose(["audio.device", id]) }
    var openSoundSettings: () -> Void = {}
    var openDictionaryFile: () -> Void = {}
    var setDictionarySync: (Bool) -> Void = { _ in }
    var finishOnboarding: () -> Void = {}
    /// Imports a legacy transcriptions.jsonl into history.sqlite (through `v2t history`),
    /// then calls back; calls back at once when there is nothing to import.
    var importLegacyHistory: (@escaping () -> Void) -> Void = { $0() }
    /// Runs `v2t agents <arguments> --json` in the background; nil when it failed.
    var agentsCommand: ([String], @escaping ([String: Any]?) -> Void) -> Void = { _, done in done(nil) }

    var recommendedSpeech: ModelRow? { speech.first(where: \.recommended) ?? speech.first }
    var recommendedCleanup: ModelRow? { cleanup.first(where: \.recommended) ?? cleanup.first { $0.id != "off" } }
    /// The cleanup model that runs when the switch is on: the one config.toml names, which
    /// turning cleanup off keeps (the picker marks only Off as current then).
    var chosenCleanup: ModelRow? {
        // a row's pairs: cleanup.enabled, true, cleanup.engine, <engine>, cleanup.model, <model>
        // the engine marks it, resolving an empty model to the engine's default (#215)
        cleanup.first(where: \.chosen)
            // an engine older than 0.6.1 marks none
            ?? cleanup.first { $0.pairs.count == 6 && $0.pairs[3] == cleanupEngine && $0.pairs[5] == cleanupModel }
            // a model set by hand that no row offers: its short name, with no size
            ?? (cleanupCustom.isEmpty ? nil : ModelRow(["id": "custom", "label": cleanupCustom]))
            ?? cleanup.first { $0.current && $0.id != "off" } ?? recommendedCleanup
    }
    /// The chosen cleanup model for the window's text: "Qwen3.5 0.8B (0.65 GB, downloaded once)",
    /// or just the name when there is no size to give.
    func chosenCleanupPhrase(_ sizeNote: String = "") -> String {
        let name = chosenCleanup?.name ?? "a small local model"
        guard let size = chosenCleanup?.size, !size.isEmpty else { return name }
        return "\(name) (\(size)\(sizeNote))"
    }

    /// Cleanup on or off, changing only `cleanup.enabled`, so a chosen engine and model stay.
    var cleanupSwitch: Binding<Bool> {
        Binding(get: { self.cleanupEnabled }, set: { self.choose(["cleanup.enabled", $0 ? "true" : "false"]) })
    }
    var cleanupMode: CleanupMode {
        if !cleanupEnabled { return .off }
        return cleanupPerApp ? .perApp : .always
    }
    var cleanupModeBinding: Binding<CleanupMode> {
        Binding(
            get: { self.cleanupMode },
            set: { mode in self.choose(mode.configPairs) }
        )
    }
    var liveWordsSwitch: Binding<Bool> {
        Binding(get: { self.liveWords }, set: { self.choose(["transcription.live_transcript", $0 ? "true" : "false"]) })
    }
    var wakeSwitch: Binding<Bool> {
        Binding(get: { self.wakeEnabled }, set: { self.choose(["wake.enabled", $0 ? "true" : "false"]) })
    }
    /// The placements the menu's Pill submenu offers (`PillStyle`), in words.
    static let pillStyles = [("caret", "Near the text cursor"), ("bottom", "Bottom of the screen"), ("off", "Off")]
    var startAtLoginSwitch: Binding<Bool> {
        Binding(get: { self.startAtLogin }, set: { self.setStartAtLogin($0) })
    }
    /// The built-in choices (the engine also accepts custom combinations).
    static let hotkeys = [
        ("fn", "fn (Globe)"), ("cmd_r", "Right Command"), ("cmd_l", "Left Command"),
        ("alt_r", "Right Option"), ("alt_l", "Left Option"), ("ctrl_r", "Right Control"), ("ctrl_l", "Left Control"),
    ]

    var hotkeyName: String { Self.hotkeyLabel(hotkey) }
    var hotkeyKeyCap: String { Self.hotkeyLabel(hotkey, compact: true) }
    var isCustomHotkey: Bool { !Self.hotkeys.contains { $0.0 == hotkey } }

    /// Display only: the config command, not the UI, parses and validates shortcuts.
    static func hotkeyLabel(_ key: String, compact: Bool = false) -> String {
        if let (_, name) = hotkeys.first(where: { $0.0 == key }) {
            if key == "fn" { return "fn" }
            guard compact else { return name }
            return name.replacingOccurrences(of: "Command", with: "⌘")
                .replacingOccurrences(of: "Option", with: "⌥").replacingOccurrences(of: "Control", with: "⌃")
        }
        guard key.contains("+") else { return key }
        return key.split(separator: "+").map { token -> String in
            switch token {
            case "ctrl": compact ? "⌃" : "Control"
            case "alt": compact ? "⌥" : "Option"
            case "shift": compact ? "⇧" : "Shift"
            case "cmd": compact ? "⌘" : "Command"
            case "left": compact ? "←" : "Left Arrow"
            case "right": compact ? "→" : "Right Arrow"
            case "up": compact ? "↑" : "Up Arrow"
            case "down": compact ? "↓" : "Down Arrow"
            case "space": "Space"
            case "tab": compact ? "⇥" : "Tab"
            case "return": compact ? "↩" : "Return"
            case "delete": compact ? "⌫" : "Delete"
            default: token.uppercased()
            }
        }.joined(separator: compact ? "" : " + ")
    }

    func refreshAgents() {
        runAgents([])
    }

    /// One command at a time, the buttons disabled meanwhile: a second Install still running
    /// after a Remove would put the skills back.
    func runAgents(_ arguments: [String]) {
        guard !agentsBusy else { return }
        agentsBusy = true
        agentsCommand(arguments) { [weak self] json in
            guard let self else { return }
            if let status = AgentsStatus(json) {
                self.agents = status
                self.agentsFailed = false
                self.agentsBusy = false
            } else if arguments.isEmpty {
                self.agentsFailed = true
                self.agentsBusy = false
            } else {
                // a change may have half happened: show what is on disk now, still busy until then
                self.agentsFailed = true
                self.agentsCommand([]) {
                    if let s = AgentsStatus($0) { self.agents = s }
                    self.agentsBusy = false
                }
            }
        }
    }

    /// Newest first; `search` matches the raw or the cleaned text, as a literal substring
    /// ignoring case for any letter (café finds CAFÉ), as `v2t history TERM` does.
    func history(search: String, limit: Int = 300) -> [HistoryEntry] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(historyFile.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return [] }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        let term = search.trimmingCharacters(in: .whitespaces)
        // a history written by an older engine may lack the newer columns: read those as empty
        var columns = Set<String>()
        var info: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(transcriptions)", -1, &info, nil) == SQLITE_OK {
            while sqlite3_step(info) == SQLITE_ROW {
                if let name = sqlite3_column_text(info, 1) { columns.insert(String(cString: name)) }
            }
        }
        sqlite3_finalize(info)
        func column(_ name: String) -> String { columns.contains(name) ? name : "NULL" }
        // SQLite's LIKE folds ASCII case only, so a search reads every row and matches here
        let query = "SELECT id, ts, audio_s, COALESCE(raw, ''), COALESCE(clean, ''), \(column("stt_s")), \(column("cleanup_s")),"
            + " COALESCE(\(column("app")), '') FROM transcriptions"
            + " WHERE (COALESCE(raw, '') != '' OR COALESCE(clean, '') != '') ORDER BY id DESC"
            + (term.isEmpty ? " LIMIT \(limit)" : "")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }
        var entries: [HistoryEntry] = []
        while entries.count < limit, sqlite3_step(statement) == SQLITE_ROW {
            let raw = text(3), clean = text(4)
            if !term.isEmpty && raw.range(of: term, options: .caseInsensitive) == nil
                && clean.range(of: term, options: .caseInsensitive) == nil { continue }
            func number(_ column: Int32) -> Double? {
                sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column)
            }
            entries.append(HistoryEntry(id: sqlite3_column_int64(statement, 0), date: Self.parse(text(1)),
                                        seconds: number(2), raw: raw, clean: clean,
                                        speechSeconds: number(5), cleanupSeconds: number(6), app: text(7)))
        }
        return entries
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func parse(_ text: String) -> Date? {
        isoFractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
            ?? ISO8601DateFormatter().date(from: text + "Z")
    }
}

/// The window itself: an ordinary titled window hosting SwiftUI, so the app stays a
/// menu-bar (accessory) app with no Dock icon.
final class AppWindow: NSObject, NSWindowDelegate {
    let state: AppState
    private var window: NSWindow?

    init(state: AppState) {
        self.state = state
    }

    var isVisible: Bool { window?.isVisible == true }

    /// `activate` brings the app forward, for a click in the menu; a window opened at
    /// launch or from the command line (`--window`) opens behind whatever has the focus.
    func show(_ section: WindowSection? = nil, activate: Bool) {
        if let section { state.section = section }
        let window = self.window ?? makeWindow()
        self.window = window
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else if !window.isVisible {
            window.orderBack(nil)
        }
    }

    func resizeForMain() {
        guard let window else { return }
        window.styleMask.insert(.resizable)
        window.titleVisibility = .visible
        window.contentMinSize = NSSize(width: 560, height: 420)
        var frame = window.frame
        let target = NSSize(width: max(frame.width, 720), height: max(frame.height, 520))
        frame.origin.x -= (target.width - frame.width) / 2
        frame.origin.y -= (target.height - frame.height) / 2
        frame.size = target
        window.setFrame(frame, display: true, animate: true)
        window.setFrameAutosaveName("Voice2Text.window")
    }

    private func makeWindow() -> NSWindow {
        let onboarding = state.onboarding != nil
        let size = onboarding ? NSSize(width: 480, height: 540) : NSSize(width: 720, height: 520)
        let style: NSWindow.StyleMask = onboarding
            ? [.titled, .closable, .miniaturizable, .fullSizeContentView]
            : [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: style,
            backing: .buffered, defer: false)
        window.title = "Voice2Text"
        // the title bar names the page (NavigationSplitView's title), as System Settings does; onboarding has none
        window.titleVisibility = onboarding ? .hidden : .visible
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentMinSize = onboarding ? NSSize(width: 480, height: 540) : NSSize(width: 560, height: 420)
        window.contentView = NSHostingView(rootView: AppRoot(state: state))
        window.center()
        if !onboarding { window.setFrameAutosaveName("Voice2Text.window") }
        window.delegate = self
        return window
    }
}

// MARK: - Shared pieces

/// A state shown with a symbol and a word, never colour alone.
struct StatusLabel: View {
    let text: String
    let symbol: String
    var tint: Color = .secondary

    var body: some View {
        Label(text, systemImage: symbol)
            .labelStyle(.titleAndIcon)
            .foregroundStyle(tint)
            .font(.callout)
    }
}

struct ModelStatus: View {
    let row: ModelRow

    var body: some View {
        if !row.available && row.note.hasPrefix("needs voice2text") {
            StatusLabel(text: "Needs " + row.note.dropFirst("needs ".count), symbol: "puzzlepiece.extension")
        } else if !row.available {
            StatusLabel(text: row.note.isEmpty ? "Not available" : row.note.prefix(1).uppercased() + row.note.dropFirst(),
                        symbol: "exclamationmark.circle")
        } else if row.downloaded == true {
            StatusLabel(text: "Downloaded · \(row.size)", symbol: "checkmark.circle")
        } else if row.downloaded == false {
            StatusLabel(text: "\(row.size) to download", symbol: "arrow.down.circle")
        } else if !row.note.isEmpty {
            // Ollama on another Mac, or Apple's model, which macOS holds (#129)
            StatusLabel(text: row.note.prefix(1).uppercased() + row.note.dropFirst(),
                        symbol: row.id == "apple" ? "laptopcomputer" : "network")
        }
    }
}

/// Why the recommended speech model, and where the comparison lives.
struct RecommendationNote: View {
    /// The recommended model's name when another one is in use: the measurement is that model's, not this one's.
    var recommended: String? = nil

    /// Says whose measurement it is when the model in use is another one.
    static func text(recommended: String?) -> String {
        recommended.map { "Recommended: \($0), the fewest mistakes for its speed (5% of words wrong on 208 real dictations)." }
            ?? "Fewest mistakes for its speed: 5% of words wrong on 208 real dictations, offline."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(Self.text(recommended: recommended))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Link("Compare", destination: URL(string: "https://v2t.luischav.es/images/models.svg")!)
            }
            .font(.callout)
        }
    }
}

// MARK: - Sections

/// One model as one line: its name, its state in words, and a Change menu holding every other choice, instead of
/// a list of every model with a Use button each.
struct ModelLine: View {
    @ObservedObject var state: AppState
    let row: ModelRow
    let others: [ModelRow]

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.name).fontWeight(.medium)
                    if row.recommended { Text("Recommended").font(.caption).foregroundStyle(.secondary) }
                }
                ModelStatus(row: row)
            }
            Spacer(minLength: 8)
            if !others.isEmpty {
                Menu("Change") {
                    ForEach(others) { other in
                        Button(Self.choice(other)) { state.choose(other.pairs) }
                            .disabled(!other.pickable)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(.vertical, 2)
    }

    /// "Parakeet v3 · MLX · 2.5 GB to download", "Qwen3.5 0.8B · on this Mac (recommended)".
    static func choice(_ row: ModelRow) -> String {
        var parts = [row.name]
        if !row.available {
            parts.append(row.note.isEmpty ? "not available" : row.note)
        } else if row.downloaded == true {
            parts.append("on this Mac")
        } else if row.downloaded == false, !row.size.isEmpty {
            parts.append("\(row.size) to download")
        } else if !row.note.isEmpty {
            parts.append(row.note)
        }
        return parts.joined(separator: " · ") + (row.recommended ? " (recommended)" : "")
    }
}

struct ModelsSection: View {
    @ObservedObject var state: AppState

    var body: some View {
        Section {
            if let current = state.speech.first(where: \.current) ?? state.recommendedSpeech {
                ModelLine(state: state, row: current, others: state.speech.filter { $0.id != current.id })
                RecommendationNote(recommended: current.recommended ? nil : state.recommendedSpeech?.name)
            } else if !state.engineInstalled {
                EngineInstallSection(state: state)
            } else {
                Text("Reading models…")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Speech")
        }
        CleanupSection(state: state)
    }
}

struct CleanupSection: View {
    @ObservedObject var state: AppState

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Clean up text")
                    Spacer()
                    Picker("Cleanup mode", selection: state.cleanupModeBinding) {
                        ForEach(CleanupMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                }
                Text(cleanupSummary(for: state))
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            CleanupExample()
            if state.cleanupEnabled, let chosen = state.chosenCleanup {
                ModelLine(state: state, row: chosen,
                          others: state.cleanup.filter { $0.id != "off" && $0.id != chosen.id })
            }
        } header: {
            Text("Cleanup")
        }
    }
}

private func cleanupSummary(for state: AppState) -> String {
    switch state.cleanupMode {
    case .perApp:
        return "Recommended: cleans up email, chat and browsers; skips terminals and code editors for speed. Uses \(state.chosenCleanupPhrase(", downloaded once"))."
    case .off:
        return "Fastest: pastes your words as heard, plus your dictionary's replacements. No extra download."
    case .always:
        return "Cleans up every app, including terminals and code editors. Uses \(state.chosenCleanupPhrase(", downloaded once"))."
    }
}

struct HistorySection: View {
    @ObservedObject var state: AppState
    @State private var search = ""
    @State private var entries: [HistoryEntry] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search your dictations", text: $search).textFieldStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
            .padding(.horizontal, 16).padding(.vertical, 10)
            if entries.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "clock").font(.title).foregroundStyle(.secondary)
                    Text(search.isEmpty ? "Your dictations show here." : "No dictation matches.")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10, pinnedViews: []) {
                        ForEach(HistoryDay.group(entries)) { day in
                            Text(day.title).font(.headline).padding(.top, 6)
                            ForEach(day.entries) { HistoryCard(entry: $0) }
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 16)
                }
            }
        }
        .onAppear { state.importLegacyHistory { reload() } }
        .onChange(of: search) { _ in reload() }
        // after a dictation, and after a stop (the engine finishes and saves the one in hand first)
        .onChange(of: state.phase) { phase in
            if phase == "idle" || phase == "off" { state.importLegacyHistory { reload() } }
        }
    }

    private func reload() { entries = state.history(search: search) }
}

/// The dictations of one day, newest first, under "Today", "Yesterday" or the date.
struct HistoryDay: Identifiable {
    let id: Date
    let entries: [HistoryEntry]

    var title: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(id) { return "Today" }
        if calendar.isDateInYesterday(id) { return "Yesterday" }
        return id == .distantPast ? "Undated" : id.formatted(date: .complete, time: .omitted)
    }

    static func group(_ entries: [HistoryEntry]) -> [HistoryDay] {
        var days: [HistoryDay] = []
        for entry in entries {  // already newest first
            let day = entry.date.map { Calendar.current.startOfDay(for: $0) } ?? .distantPast
            if days.last?.id == day {
                days[days.count - 1] = HistoryDay(id: day, entries: days[days.count - 1].entries + [entry])
            } else {
                days.append(HistoryDay(id: day, entries: [entry]))
            }
        }
        return days
    }
}

/// The iPhone history's numbers for one dictation: words, speech time, cleanup time (only when it ran) and the
/// recording's length, each a symbol and a value.
struct HistoryStats: View {
    let entry: HistoryEntry
    let words: Int

    var body: some View {
        HStack(spacing: 14) {
            stat("text.alignleft", "\(words) word\(words == 1 ? "" : "s")", help: "Words")
            if let speech = entry.speechSeconds { stat("waveform", Self.seconds(speech), help: "Speech to text, after you let go") }
            if let cleanup = entry.cleanupSeconds, cleanup > 0 { stat("sparkles", Self.seconds(cleanup), help: "Cleanup") }
            if let audio = entry.seconds { stat("mic", Self.seconds(audio), help: "Recording") }
        }
        .font(.callout.monospacedDigit())
    }

    private func stat(_ symbol: String, _ value: String, help: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(value)
        }
        .fixedSize()
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(help): \(value)")
    }

    /// 0.1 s, 13 s, 1 min 49 s.
    static func seconds(_ value: Double) -> String {
        if value < 10 { return String(format: "%.1f s", value) }
        if value < 60 { return "\(Int(value.rounded())) s" }
        return "\(Int(value / 60)) min \(Int(value) % 60) s"
    }
}

/// One dictation as a card: the text, then its numbers, when and where it went, what was heard, and Copy.
struct HistoryCard: View {
    let entry: HistoryEntry
    @State private var heard = false
    @State private var copied = false

    private var text: String { entry.clean.isEmpty ? entry.raw : entry.clean }
    /// The words before cleanup, when cleanup changed them.
    private var raw: String? { !entry.clean.isEmpty && !entry.raw.isEmpty && entry.raw != entry.clean ? entry.raw : nil }

    private var when: String {
        guard let date = entry.date else { return "" }
        return Calendar.current.isDateInToday(date) || Calendar.current.isDateInYesterday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(text)
                .lineLimit(heard ? nil : 4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if heard, let raw {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Heard").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(raw).foregroundStyle(.secondary).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 14) { stats; Spacer(minLength: 8); actions }
                VStack(alignment: .leading, spacing: 8) { stats; HStack { Spacer(minLength: 0); actions } }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.08)))
    }

    private var stats: some View {
        HistoryStats(entry: entry, words: text.split(whereSeparator: \.isWhitespace).count)
    }

    private var actions: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            // the one part that gives way in a narrow window: a long app name truncates, the buttons stay whole
            Text(entry.app.isEmpty ? when : "\(when) · \(entry.app)")
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                .layoutPriority(-1)
            if raw != nil {
                Button { heard.toggle() } label: {
                    HStack(spacing: 3) {
                        Text("Heard")
                        Image(systemName: heard ? "chevron.down" : "chevron.right").imageScale(.small)
                    }
                }
                .buttonStyle(.link)
                .help("The words before cleanup")
                .fixedSize()
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.link)
            .fixedSize()
        }
        .font(.callout)
    }
}

struct AgentsSection: View {
    @ObservedObject var state: AppState

    var body: some View {
        Group {
            Section {
                Text("Give your coding agents the v2t skills (transcribe files, grow your dictionary) and one line telling them you dictate. Nothing is written until you click.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let line = state.agents?.line {
                    // folded: the line is long, and what matters first is each agent's state below
                    DisclosureGroup("The line it adds") {
                        Text(line)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
                    }
                }
            }
            if let agents = state.agents {
                ForEach(agents.harnesses) { harness in
                    Section {
                        HarnessRows(state: state, harness: harness, skills: agents.skills)
                    } header: {
                        Text(harness.name)
                    }
                }
            } else {
                Section { Text(state.agentsBusy ? "Checking…" : "Could not check the agents: is v2t up to date?").foregroundStyle(.secondary) }
            }
            if state.agentsFailed && state.agents != nil {
                Section {
                    StatusLabel(text: "That didn't work. Check the file or folder can be written, or run v2t agents in a terminal to see why.",
                                symbol: "exclamationmark.triangle", tint: .primary)
                }
            }
        }
        .onAppear { state.refreshAgents() }
    }
}

struct HarnessRows: View {
    @ObservedObject var state: AppState
    let harness: AgentsStatus.Harness
    let skills: [String]

    var body: some View {
        if !harness.present {
            StatusLabel(text: "Not found on this Mac", symbol: "minus.circle")
        }
        HStack {
            switch harness.skillsState {
            case "installed": StatusLabel(text: "Skills installed", symbol: "checkmark.circle")
            case "outdated": StatusLabel(text: "Skills need an update", symbol: "arrow.triangle.2.circlepath")
            default: StatusLabel(text: "Skills not installed", symbol: "circle.dashed")
            }
            Spacer()
            switch harness.skillsState {
            case "installed": Button("Remove") { state.runAgents(["remove", "skills", harness.id]) }
            case "outdated": Button("Update") { state.runAgents(["install", "skills", harness.id]) }
            default: Button("Install") { state.runAgents(["install", "skills", harness.id]) }
            }
        }
        .help(skills.joined(separator: ", "))
        .disabled(state.agentsBusy || !harness.present)
        HStack {
            let file = (harness.instructions as NSString).lastPathComponent
            StatusLabel(text: harness.linePresent ? "Line in \(file)" : "Line not in \(file)",
                        symbol: harness.linePresent ? "checkmark.circle" : "circle.dashed")
            Spacer()
            Button(harness.linePresent ? "Remove line" : "Add line") {
                state.runAgents([harness.linePresent ? "remove" : "install", "line", harness.id])
            }
        }
        .help((harness.instructions as NSString).abbreviatingWithTildeInPath)
        .disabled(state.agentsBusy || !harness.present)
    }
}

/// History and the forms each in their own scroll: History is a list with its own search bar.
struct SectionContent: View {
    @ObservedObject var state: AppState
    let section: WindowSection

    var body: some View {
        switch section {
        case .general: Form { DictationSettingsSection(state: state) }.formStyle(.grouped)
        case .models: Form { ModelsSection(state: state) }.formStyle(.grouped)
        case .dictionary:
            if let dictionary = state.dictionary {
                Form { DictionarySection(state: state, dictionary: dictionary) }.formStyle(.grouped)
            } else {
                Text("The dictionary is not available.").foregroundStyle(.secondary)
            }
        case .history: HistorySection(state: state)
        case .agents: Form { AgentsSection(state: state) }.formStyle(.grouped)
        }
    }
}

// MARK: - Root

struct AppRoot: View {
    @ObservedObject var state: AppState

    var body: some View {
        Group {
            if let step = state.onboarding {
                OnboardingView(state: state, step: step)
                    .frame(width: 480, height: 540)
            } else {
                SidebarLook(state: state)
                    .frame(minWidth: 560, minHeight: 420)
            }
        }
    }
}

/// Sections in a sidebar, like System Settings; the engine's state at its foot.
struct SidebarLook: View {
    @ObservedObject var state: AppState

    var body: some View {
        NavigationSplitView {
            List(WindowSection.allCases, selection: Binding(get: { state.section }, set: { if let s = $0 { state.section = s } })) {
                Label($0.title, systemImage: $0.symbol).tag($0)
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170)
            StatusFooter(state: state).padding(10)
        } detail: {
            SectionContent(state: state, section: state.section)
                .navigationTitle(state.section.title)
        }
    }
}

/// The engine's state at the sidebar's foot, on one line that never wraps: a symbol and a word, the dictation key
/// beside Ready, and the longer story in the tooltip.
struct StatusFooter: View {
    @ObservedObject var state: AppState

    private var line: (symbol: String, text: String, help: String) {
        switch state.phase {
        case "idle", "cancelled": ("waveform", "Ready", "Hold \(state.hotkeyName) to dictate; double-tap for hands-free")
        case "recording" where state.handsFree: ("waveform.circle", "Recording…", "Tap \(state.hotkeyName) to stop; esc cancels")
        case "recording": ("waveform.circle", "Recording…", "Let go of \(state.hotkeyName) to paste; esc cancels")
        case "transcribing": ("ellipsis.circle", "Transcribing…", "Turning speech into text")
        case "cleaning": ("ellipsis.circle", "Cleaning up…", "Tidying the text")
        case "delivering": ("ellipsis.circle", "Pasting…", "Pasting where you were typing")
        case "starting", "permissions", "loading-stt", "loading-cleanup": ("hourglass", "Starting…", "Loading the models")
        case "error", "permission-error", "no-engine", "awaiting-accessibility":
            ("exclamationmark.triangle", "Needs attention", "Open the menu bar icon to see what is wrong")
        default: ("waveform.slash", "Off", "Turn Voice2Text on from its menu bar icon")
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: line.symbol).foregroundStyle(.secondary)
            Text(line.text).font(.callout.weight(.medium)).lineLimit(1)
            Spacer(minLength: 4)
            if state.phase == "idle" || state.phase == "cancelled" {
                Text(state.hotkeyKeyCap)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(Color.primary.opacity(0.3)))
                    .accessibilityLabel("Dictation key \(state.hotkeyName)")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        .help(line.help)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Onboarding

/// Spacing scale (4, 8, 12, 16, 20, 24, 32) shared across onboarding views.
private enum OnboardingSpace {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
    static let hero: CGFloat = 32
}

/// Advances automatically once permissions are granted, and starts the engine when entering step 2.
struct OnboardingFlow {
    let state: AppState

    /// Whether a launch should open onboarding:
    /// - Already finished (`done == true`): never reopen, even if defaults left no `config.toml` or history yet.
    /// - Quit mid-setup (`started == true && !done`): resume onboarding.
    /// - Fresh install (`!hasConfigOrHistory`): open onboarding.
    /// - Upgrading existing user (`hasConfigOrHistory && !started`): skip onboarding.
    static func shouldBegin(hasConfigOrHistory: Bool, started: Bool, done: Bool) -> Bool {
        if done { return false }
        return !hasConfigOrHistory || started
    }

    func next(after step: OnboardingStep) {
        guard let following = OnboardingStep(rawValue: step.rawValue + 1) else {
            state.finishOnboarding()
            return
        }
        state.onboarding = following
        // Starting asks for any permission still missing, so a skipped step waits for the menu's Start.
        if following == .speechAndCleanup && state.microphone && state.accessibility { state.start() }
    }

    func canContinue(_ step: OnboardingStep) -> Bool {
        switch step {
        case .permissions:
            return state.microphone && state.accessibility
        case .speechAndCleanup:
            return state.engineInstalled || !state.installingEngine
        case .tryIt:
            return true
        }
    }

    /// The label of the single bottom primary button on each step.
    func primaryActionTitle(_ step: OnboardingStep) -> String {
        switch step {
        case .permissions:
            if !state.microphone { return "Allow Microphone" }
            if !state.accessibility { return "Open Accessibility Settings" }
            return "Continue"
        case .speechAndCleanup:
            if !state.engineInstalled && state.engineInstallError != nil { return "Try Again" }
            if !state.engineInstalled && !state.installingEngine { return "Install Engine" }
            return "Continue"
        case .tryIt:
            return "Done"
        }
    }

    func performPrimaryAction(_ step: OnboardingStep) {
        switch step {
        case .permissions:
            if !state.microphone {
                state.requestMicrophone()
            } else if !state.accessibility {
                state.requestAccessibility()
            } else {
                next(after: step)
            }
        case .speechAndCleanup:
            if !state.engineInstalled && !state.installingEngine {
                state.installEngine()
            } else {
                next(after: step)
            }
        case .tryIt:
            next(after: step)
        }
    }
}

private extension View {
    @ViewBuilder
    func capsuleButtonShape() -> some View {
        if #available(macOS 14.0, *) {
            buttonBorderShape(.capsule)
        } else {
            self
        }
    }
}

/// Installs the `v2t` engine (and `uv` if needed) right inside the app, with progress and retry.
struct EngineInstallSection: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: OnboardingSpace.md) {
            if state.installingEngine {
                ProgressView {
                    Text(state.engineInstallStatus.isEmpty ? "Installing Voice2Text…" : state.engineInstallStatus)
                        .font(.subheadline)
                }
                Text("One-time local setup so speech runs offline on this Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if let error = state.engineInstallError {
                StatusLabel(text: error, symbol: "exclamationmark.triangle", tint: .primary)
                HStack(spacing: OnboardingSpace.sm) {
                    Button("Try Again") { state.installEngine() }
                        .buttonStyle(.borderedProminent)
                        .capsuleButtonShape()
                    Button("Open Log") { state.openLog() }
                        .buttonStyle(.bordered)
                        .capsuleButtonShape()
                }
            } else {
                Text("Voice2Text installs its local speech engine once so dictation stays on this Mac.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Install Engine") { state.installEngine() }
                    .buttonStyle(.borderedProminent)
                    .capsuleButtonShape()
            }
        }
    }
}

/// What cleanup does, on one sentence: raw above, cleaned below.
struct CleanupExample: View {
    var body: some View {
        VStack(alignment: .leading, spacing: OnboardingSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: OnboardingSpace.sm) {
                Text("Raw")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading)
                Text("so um ship it on friday and and tell alice")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: OnboardingSpace.sm) {
                Text("Clean")
                    .font(.caption.weight(.semibold))
                    .frame(width: 48, alignment: .leading)
                Text("Ship it on Friday and tell Alice.")
                    .font(.footnote)
            }
        }
        .padding(OnboardingSpace.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
        .accessibilityElement(children: .combine)
    }
}

/// The dictation key drawn as a tactile keycap.
struct KeyCap: View {
    let name: String
    let accessibleName: String

    var body: some View {
        HStack(spacing: OnboardingSpace.xs) {
            Text(name)
                .font(.title3.weight(.semibold))
            if name == "fn" {
                Image(systemName: "globe")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, OnboardingSpace.lg)
        .frame(minWidth: 72, minHeight: 48)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 0, x: 0, y: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Dictation key: \(accessibleName)")
    }
}

private struct OnboardingCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: OnboardingSpace.md) {
            content()
        }
        .padding(OnboardingSpace.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }
}

private struct OnboardingPermissionRow: View {
    let symbol: String
    let title: String
    let detail: String
    let granted: Bool
    let isNext: Bool

    var body: some View {
        HStack(spacing: OnboardingSpace.md) {
            Image(systemName: granted ? "checkmark.circle.fill" : symbol)
                .font(.title3)
                .foregroundStyle(granted || isNext ? Color.primary : Color.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: OnboardingSpace.sm)
            Text(granted ? "Allowed" : isNext ? "Next" : "Waiting")
                .font(.footnote.weight(.medium))
                .foregroundStyle(granted ? Color.secondary : isNext ? Color.accentColor : Color.secondary)
        }
        .padding(.horizontal, OnboardingSpace.lg)
        .padding(.vertical, OnboardingSpace.md)
    }
}

private struct OnboardingSpeechCard: View {
    @ObservedObject var state: AppState

    var body: some View {
        OnboardingCard {
            if !state.engineInstalled {
                HStack(spacing: OnboardingSpace.sm) {
                    Label("Setting up Voice2Text", systemImage: "cpu")
                        .font(.headline)
                    Spacer()
                }
                if state.installingEngine {
                    ProgressView()
                        .progressViewStyle(.linear)
                    Text(state.engineInstallStatus.isEmpty ? "Installing local speech engine…" : state.engineInstallStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if let error = state.engineInstallError {
                    StatusLabel(text: error, symbol: "exclamationmark.triangle", tint: .primary)
                    Button("Open Log") { state.openLog() }
                        .buttonStyle(.link)
                        .font(.footnote)
                } else {
                    Text("Installs once so dictation runs offline on this Mac.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if let model = state.recommendedSpeech {
                HStack(spacing: OnboardingSpace.sm) {
                    Label(model.name, systemImage: "waveform")
                        .font(.headline)
                    Spacer()
                    Text("Recommended")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, OnboardingSpace.sm)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                speechStatus(model: model)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                Text("Checking local models…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            if !state.engineInstalled && !state.installingEngine && state.engineInstallError == nil {
                state.installEngine()
            }
        }
    }

    @ViewBuilder
    private func speechStatus(model: ModelRow) -> some View {
        switch state.phase {
        case "error", "no-engine", "permission-error":
            StatusLabel(
                text: state.phase == "permission-error"
                    ? "Allow Microphone and Accessibility, then start Voice2Text in the menu."
                    : "Could not start the engine. Open Log in the menu to inspect.",
                symbol: "exclamationmark.triangle",
                tint: .primary
            )
        case "idle", "recording", "transcribing", "cleaning", "delivering", "cancelled", "loading-cleanup":
            StatusLabel(
                text: model.downloaded == true ? "Ready on this Mac · runs offline" : "Downloaded and ready",
                symbol: "checkmark.circle.fill",
                tint: .primary
            )
        case _ where model.downloaded == true:
            StatusLabel(
                text: "On this Mac · loading…",
                symbol: "checkmark.circle",
                tint: .primary
            )
        case "starting", "permissions", "loading-stt":
            if let bytes = state.downloadedBytes, let total = model.sizeGB, model.downloaded == false {
                let fraction = min(0.99, Double(bytes) / (total * 1e9))
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                Text(String(format: "Downloading %.2f of %.2f GB · runs offline on Apple Silicon", Double(bytes) / 1e9, total))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                Text(model.downloaded == false ? "Downloading \(model.size) once · runs offline" : "Loading…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        default:
            StatusLabel(text: "Starts once permissions are granted", symbol: "hourglass")
        }
    }
}

private struct OnboardingCleanupCard: View {
    @ObservedObject var state: AppState

    var body: some View {
        OnboardingCard {
            HStack(alignment: .center, spacing: OnboardingSpace.sm) {
                Text("Clean up text")
                    .font(.headline)
                Spacer(minLength: OnboardingSpace.sm)
                Picker("Cleanup mode", selection: state.cleanupModeBinding) {
                    ForEach(CleanupMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!state.engineInstalled)
            }

            Text(cleanupSummary(for: state))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            CleanupExample()
                .opacity(state.cleanupEnabled ? 1.0 : 0.55)
        }
    }
}

/// Compact 3-step Apple-style setup card: Permissions -> Speech & cleanup -> Try it.
struct OnboardingView: View {
    @ObservedObject var state: AppState
    let step: OnboardingStep
    @State private var tryText = ""

    private var flow: OnboardingFlow { OnboardingFlow(state: state) }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar: 3-step pill indicator + Step X of 3 + quiet Skip on steps 1–2
            HStack(spacing: OnboardingSpace.sm) {
                HStack(spacing: OnboardingSpace.sm) {
                    ForEach(OnboardingStep.allCases, id: \.self) { item in
                        Capsule()
                            .fill(item.rawValue <= step.rawValue ? Color.primary : Color.primary.opacity(0.16))
                            .frame(width: item == step ? 24 : 8, height: 5)
                    }
                }
                Spacer()
                Text("Step \(step.number) of \(OnboardingStep.allCases.count)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if step != .tryIt {
                    Button("Skip") { flow.next(after: step) }
                        .buttonStyle(.plain)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.leading, OnboardingSpace.sm)
                }
            }
            .padding(.top, OnboardingSpace.hero + OnboardingSpace.sm)
            .padding(.horizontal, OnboardingSpace.xxl)

            Spacer(minLength: OnboardingSpace.lg)

            VStack(alignment: .center, spacing: OnboardingSpace.lg) {
                switch step {
                case .permissions:
                    permissionsBody
                case .speechAndCleanup:
                    speechAndCleanupBody
                case .tryIt:
                    tryItBody
                }
            }
            .padding(.horizontal, OnboardingSpace.xxl)

            Spacer(minLength: OnboardingSpace.lg)

            // Single full-width primary capsule CTA
            Button {
                flow.performPrimaryAction(step)
            } label: {
                Text(flow.primaryActionTitle(step))
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
            }
            .buttonStyle(.borderedProminent)
            .capsuleButtonShape()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(step == .speechAndCleanup && !state.engineInstalled && state.installingEngine)
            .padding(.horizontal, OnboardingSpace.xxl)
            .padding(.bottom, OnboardingSpace.xxl)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea(edges: .top)
        .onChange(of: state.microphone && state.accessibility) { granted in
            if granted && step == .permissions { flow.next(after: step) }
        }
        .onAppear {
            if step == .permissions && state.microphone && state.accessibility { flow.next(after: step) }
        }
        .onChange(of: state.engineInstalled) { installed in
            if installed && step == .speechAndCleanup && state.microphone && state.accessibility { state.start() }
        }
    }

    @ViewBuilder
    private var permissionsBody: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .frame(width: 60, height: 60)
        VStack(spacing: OnboardingSpace.xs) {
            Text("Allow Voice2Text")
                .font(.title2.bold())
            Text("Two macOS permissions so it can hear your hotkey and paste where you're typing. Everything stays offline.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        VStack(spacing: 0) {
            OnboardingPermissionRow(
                symbol: "mic.fill",
                title: "Microphone",
                detail: "Active only while you hold \(state.hotkeyName)",
                granted: state.microphone,
                isNext: !state.microphone
            )
            Divider().padding(.leading, 48)
            OnboardingPermissionRow(
                symbol: "accessibility",
                title: "Accessibility",
                detail: "Hears \(state.hotkeyName) and pastes at your cursor",
                granted: state.accessibility,
                isNext: state.microphone && !state.accessibility
            )
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    @ViewBuilder
    private var speechAndCleanupBody: some View {
        VStack(spacing: OnboardingSpace.xs) {
            Text(!state.engineInstalled ? "Installing Voice2Text" : "Speech & cleanup")
                .font(.title2.bold())
            Text("Downloaded once to this Mac so dictation works offline.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        OnboardingSpeechCard(state: state)
        OnboardingCleanupCard(state: state)
    }

    @ViewBuilder
    private var tryItBody: some View {
        KeyCap(name: state.hotkeyKeyCap, accessibleName: state.hotkeyName)
        VStack(spacing: OnboardingSpace.xs) {
            Text("Try dictating")
                .font(.title2.bold())
            Text("Hold \(state.hotkeyName), speak, let go. Double-tap for hands-free.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        if state.globeKeyConflict {
            HStack(spacing: OnboardingSpace.sm) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.footnote)
                Text("Set Keyboard → \"Press 🌐 key to\" to Do Nothing.")
                    .font(.footnote)
                Spacer()
                Button("Open Settings") { state.openKeyboardSettings() }
                    .buttonStyle(.link)
                    .font(.footnote.weight(.medium))
            }
            .padding(.horizontal, OnboardingSpace.md)
            .padding(.vertical, OnboardingSpace.sm)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        }
        VStack(alignment: .leading, spacing: OnboardingSpace.md) {
            TextField("Click here, hold \(state.hotkeyName) and speak…", text: $tryText, axis: .vertical)
                .lineLimit(3...4)
                .textFieldStyle(.plain)
                .padding(OnboardingSpace.md)
                .frame(maxWidth: .infinity, minHeight: 82, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.12), lineWidth: 1))

            HStack(alignment: .center) {
                DictationKeyPicker(state: state)
                    .font(.subheadline)
                Spacer()
                Toggle("Start at login", isOn: state.startAtLoginSwitch)
                    .toggleStyle(.checkbox)
                    .font(.subheadline)
            }
        }
    }
}
