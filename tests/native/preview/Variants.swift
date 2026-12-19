import AppKit
import SQLite3
import SwiftUI

// PROTOTYPE (throwaway): three looks for the Mac window and three for the dictation pill, built on the real
// AppState and a copy of real history, so Luis can pick one by letter. Only the winner is rebuilt properly in
// v2t/native; this file and the switcher go to a prototype branch.
//
// Window   A  Sidebar, regrouped: General first, models as one card each, History as cards
//          B  Home first: the key, a try field, today's numbers and the last dictation; one Settings page
//          C  Compact panel: no sidebar, one narrow column of rows that open pages, like iPhone Settings
// Pill     A  Bubble, refined: the dark bubble that points at the caret, with a dot, the time inside, and a done state
//          B  Strip: the iPhone keyboard's recording strip, with time, microphone, waveform, cancel and done
//          C  Quiet: a small pill in the system's light or dark, waveform only, a check when done

// MARK: - Data

/// One past dictation with the timings the iPhone's history shows.
struct PreviewEntry: Identifiable {
    let id: Int64
    let date: Date?
    let audio: Double?
    let speech: Double?
    let cleanup: Double?
    let raw: String
    let clean: String
    let app: String
    let device: String

    var text: String { clean.isEmpty ? raw : clean }
    var words: Int { text.split(whereSeparator: \.isWhitespace).count }
}

final class PreviewData {
    let entries: [PreviewEntry]
    let dictionaryCount: Int
    let device: String
    let liveWords: Bool
    let total: Int

    init(history: URL, dictionary: URL) {
        var rows: [PreviewEntry] = []
        var db: OpaquePointer?
        if sqlite3_open_v2(history.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
            let query = "SELECT id, ts, audio_s, stt_s, cleanup_s, COALESCE(raw,''), COALESCE(clean,''), COALESCE(app,''), COALESCE(device,'')"
                + " FROM transcriptions WHERE COALESCE(raw,'') != '' OR COALESCE(clean,'') != '' ORDER BY id DESC"
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
                func text(_ c: Int32) -> String { sqlite3_column_text(statement, c).map { String(cString: $0) } ?? "" }
                func number(_ c: Int32) -> Double? { sqlite3_column_type(statement, c) == SQLITE_NULL ? nil : sqlite3_column_double(statement, c) }
                while sqlite3_step(statement) == SQLITE_ROW {
                    if rows.count >= 400 { continue }
                    rows.append(PreviewEntry(id: sqlite3_column_int64(statement, 0), date: Self.parse(text(1)), audio: number(2),
                                             speech: number(3), cleanup: number(4), raw: text(5), clean: text(6),
                                             app: text(7), device: text(8)))
                }
            }
            sqlite3_finalize(statement)
        }
        sqlite3_close(db)
        var count = 0
        var db2: OpaquePointer?
        if sqlite3_open_v2(history.path, &db2, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db2, "SELECT count(*) FROM transcriptions WHERE COALESCE(raw,'') != '' OR COALESCE(clean,'') != ''", -1, &statement, nil) == SQLITE_OK,
               sqlite3_step(statement) == SQLITE_ROW { count = Int(sqlite3_column_int64(statement, 0)) }
            sqlite3_finalize(statement)
        }
        sqlite3_close(db2)
        total = count
        entries = rows
        let lines = (try? String(contentsOf: dictionary, encoding: .utf8))?.split(separator: "\n") ?? []
        dictionaryCount = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("#") }.count
        device = rows.first(where: { !$0.device.isEmpty })?.device ?? "MacBook Pro Microphone"
        liveWords = UserDefaults(suiteName: "com.lucharo.voice2text")?.bool(forKey: "showLiveTranscript") ?? true
    }

    var week: [PreviewEntry] { entries.filter { ($0.date ?? .distantPast) > Date().addingTimeInterval(-7 * 86400) } }

    private static func parse(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) ?? ISO8601DateFormatter().date(from: text + "Z")
    }
}

enum Fmt {
    static func seconds(_ value: Double?) -> String {
        guard let value else { return "–" }
        if value < 10 { return String(format: "%.1f s", value) }
        if value < 60 { return "\(Int(value.rounded())) s" }
        return "\(Int(value / 60)) min \(Int(value) % 60) s"
    }

    static func when(_ date: Date?) -> String {
        guard let date else { return "" }
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    static func number(_ value: Int) -> String { value.formatted(.number) }
}

// MARK: - Shared pieces for the window options

/// The iPhone history's numbers: words, speech time, cleanup time, recording length; each a symbol and a value.
struct StatsLine: View {
    let entry: PreviewEntry

    var body: some View {
        HStack(spacing: 14) {
            stat("text.alignleft", "\(entry.words) words", help: "Words")
            stat("waveform", Fmt.seconds(entry.speech), help: "Speech to text")
            if let cleanup = entry.cleanup, cleanup > 0 { stat("sparkles", Fmt.seconds(cleanup), help: "Cleanup") }
            stat("mic", Fmt.seconds(entry.audio), help: "Recording")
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
    }
}

struct OptionHistoryCard: View {
    let entry: PreviewEntry
    var lines = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(entry.text)
                .lineLimit(lines)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                StatsLine(entry: entry)
                Spacer(minLength: 8)
                Text(entry.app.isEmpty ? Fmt.when(entry.date) : "\(Fmt.when(entry.date)) · \(entry.app)")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Button {} label: { Label("Heard", systemImage: "chevron.right").labelStyle(TrailingIconLabel()) }
                    .buttonStyle(.link).font(.callout)
                Button {} label: { Label("Copy", systemImage: "doc.on.doc") }
                    .buttonStyle(.link).font(.callout)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.08)))
    }
}

struct TrailingIconLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.title; configuration.icon.imageScale(.small) }
    }
}

/// Today and earlier, newest first, each day under its own heading.
struct OptionHistoryCards: View {
    let data: PreviewData
    var limit = 6

    var body: some View {
        let shown = Array(data.entries.prefix(limit))
        let days = Dictionary(grouping: shown) { Calendar.current.startOfDay(for: $0.date ?? .distantPast) }
        VStack(alignment: .leading, spacing: 10) {
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                Text(Calendar.current.isDateInToday(day) ? "Today" : Calendar.current.isDateInYesterday(day) ? "Yesterday"
                     : day.formatted(date: .complete, time: .omitted))
                    .font(.headline)
                    .padding(.top, 4)
                ForEach(days[day] ?? []) { OptionHistoryCard(entry: $0) }
            }
        }
    }
}

struct SearchField: View {
    var prompt = "Search your dictations"

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            Text(prompt).foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
    }
}

/// One model as a single line with its state in words and a Change menu, instead of a list of every model.
struct ModelCardRow: View {
    let row: ModelRow?
    let others: [ModelRow]
    var placeholder = "Off"

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row?.name ?? placeholder).font(.body.weight(.medium))
                if let row {
                    Label(row.downloaded == true ? "On this Mac · \(row.size)" : row.size.isEmpty ? "Ready" : "\(row.size) to download",
                          systemImage: row.downloaded == false ? "arrow.down.circle" : "checkmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu("Change") {
                ForEach(others) { Text($0.size.isEmpty ? $0.name : "\($0.name) · \($0.size)") }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

struct TryField: View {
    let hotkey: String
    var height: CGFloat = 72

    var body: some View {
        Text("Click here, hold \(hotkey) and speak…")
            .foregroundStyle(.tertiary)
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.12)))
    }
}

/// Ready, in words with a symbol: never a colour alone.
struct ReadyLine: View {
    @ObservedObject var state: AppState

    var body: some View {
        Label("Ready · \(state.recommendedSpeech?.name ?? "speech") on this Mac", systemImage: "checkmark.circle.fill")
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

private func cleanupLine(_ state: AppState) -> String {
    switch state.cleanupMode {
    case .perApp: "Tidies email, chat and browsers. Leaves terminals and code editors as heard."
    case .off: "Pastes your words as heard, with your dictionary's fixes."
    case .always: "Tidies every app, terminals and code editors included."
    }
}

// MARK: - Window A: sidebar, regrouped

enum PageA: String, CaseIterable, Identifiable {
    case general, models, dictionary, history, agents
    var id: String { rawValue }
    var title: String { rawValue == "general" ? "General" : rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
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

struct WindowA: View {
    @ObservedObject var state: AppState
    let data: PreviewData
    let page: PageA

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(PageA.allCases, selection: .constant(page)) { Label($0.title, systemImage: $0.symbol).tag($0) }
                // the engine's state as a small card: one line, never wrapping
                HStack(spacing: 8) {
                    Image(systemName: "waveform").foregroundStyle(.secondary)
                    Text("Ready").font(.callout.weight(.medium))
                    Spacer()
                    Text(state.hotkeyName)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.3)))
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
                .padding(10)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 180)
        } detail: {
            switch page {
            case .general: general
            case .models: models
            case .history: history
            default: Text(page.title)
            }
        }
        .navigationTitle(page.title)
    }

    private var general: some View {
        Form {
            Section("Dictation") {
                LabeledContent("Key") {
                    Menu("\(state.hotkeyName == "fn" ? "fn (Globe)" : state.hotkeyName)") {}.fixedSize()
                }
                LabeledContent("Hands-free") { Text("Double-tap \(state.hotkeyName), tap again to stop").foregroundStyle(.secondary) }
                LabeledContent("Microphone") { Menu(data.device) {}.fixedSize() }
                LabeledContent("Pill") { Menu("Near the text cursor") {}.fixedSize() }
                Toggle("Show words while speaking", isOn: .constant(data.liveWords))
            }
            Section("Try it") { TryField(hotkey: state.hotkeyName) }
            Section { Toggle("Start at login", isOn: .constant(state.startAtLogin)) }
        }
        .formStyle(.grouped)
    }

    private var models: some View {
        Form {
            Section {
                ModelCardRow(row: state.recommendedSpeech, others: state.speech.filter { !$0.current })
                HStack(spacing: 4) {
                    Text("Fewest mistakes for its speed, offline on the Neural Engine.").foregroundStyle(.secondary)
                    Link("Compare", destination: URL(string: "https://v2t.luischav.es/images/models.svg")!)
                }
                .font(.callout)
            } header: { Text("Speech") }
            Section {
                Picker("Tidy text", selection: .constant(state.cleanupMode)) {
                    ForEach(CleanupMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(cleanupLine(state)).font(.callout).foregroundStyle(.secondary)
                CleanupExample()
                ModelCardRow(row: state.chosenCleanup, others: state.cleanup.filter { !$0.chosen && $0.id != "off" })
            } header: { Text("Cleanup") }
        }
        .formStyle(.grouped)
    }

    private var history: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SearchField()
                    Text("\(Fmt.number(data.total)) dictations").font(.callout).foregroundStyle(.secondary)
                }
                OptionHistoryCards(data: data, limit: 5)
            }
            .padding(.horizontal, 20).padding(.bottom, 20).padding(.top, 4)
        }
    }
}

// MARK: - Window B: home first

enum PageB: String, CaseIterable, Identifiable {
    case home, history, dictionary, settings, agents
    var id: String { rawValue }
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var symbol: String {
        switch self {
        case .home: "house"
        case .history: "clock.arrow.circlepath"
        case .dictionary: "character.book.closed"
        case .settings: "gearshape"
        case .agents: "terminal"
        }
    }
}

struct WindowB: View {
    @ObservedObject var state: AppState
    let data: PreviewData
    let page: PageB

    var body: some View {
        NavigationSplitView {
            List(PageB.allCases, selection: .constant(page)) { Label($0.title, systemImage: $0.symbol).tag($0) }
                .navigationSplitViewColumnWidth(min: 160, ideal: 170)
        } detail: {
            switch page {
            case .home: home
            case .settings: settings
            default: Text(page.title)
            }
        }
        .navigationTitle(page.title)
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 16) {
                    KeyCap(name: state.hotkeyName)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Hold \(state.hotkeyName) and speak").font(.title2.bold())
                        Text("Let go to paste. Double-tap for hands-free, esc to cancel.").foregroundStyle(.secondary)
                        ReadyLine(state: state)
                    }
                }
                TryField(hotkey: state.hotkeyName, height: 64)
                let today = data.week
                Text("This week").font(.headline)
                HStack(spacing: 10) {
                    tile("\(today.count)", "dictations", "text.bubble")
                    tile(Fmt.number(today.reduce(0) { $0 + $1.words }), "words", "text.alignleft")
                    tile("\(Int((today.compactMap(\.audio).reduce(0, +) / 60).rounded())) min", "spoken", "mic")
                    tile(Fmt.seconds(today.compactMap(\.speech).sorted().dropFirst(today.count / 2).first), "typical wait", "timer")
                }
                Text("Last dictation").font(.headline)
                if let last = data.entries.first { OptionHistoryCard(entry: last, lines: 4) }
            }
            .padding(.horizontal, 24).padding(.bottom, 24).padding(.top, 4)
        }
    }

    private func tile(_ value: String, _ label: String, _ symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold).monospacedDigit())
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.08)))
    }

    private var settings: some View {
        Form {
            Section("Dictation") {
                LabeledContent("Key") { Menu("fn (Globe)") {}.fixedSize() }
                LabeledContent("Microphone") { Menu(data.device) {}.fixedSize() }
                LabeledContent("Pill") { Menu("Near the text cursor") {}.fixedSize() }
            }
            Section("Speech") {
                ModelCardRow(row: state.recommendedSpeech, others: state.speech.filter { !$0.current })
            }
            Section("Cleanup") {
                Picker("Tidy text", selection: .constant(state.cleanupMode)) {
                    ForEach(CleanupMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(cleanupLine(state)).font(.callout).foregroundStyle(.secondary)
                ModelCardRow(row: state.chosenCleanup, others: state.cleanup.filter { !$0.chosen && $0.id != "off" })
            }
            Section { Toggle("Start at login", isOn: .constant(state.startAtLogin)) }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Window C: compact panel

struct WindowC: View {
    @ObservedObject var state: AppState
    let data: PreviewData
    let history: Bool

    var body: some View {
        if history { historyPage } else { root }
    }

    private var root: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: "/Applications/Voice2Text.app"))
                        .resizable().frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Voice2Text").font(.title3.bold())
                        Label("Ready · hold \(state.hotkeyName) to dictate", systemImage: "checkmark.circle.fill")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("On", isOn: .constant(true)).labelsHidden().toggleStyle(.switch)
                }
                .padding(.vertical, 4)
            }
            Section {
                row("keyboard", "Dictation key", state.hotkeyName)
                row("text.bubble", "Pill", "Near the cursor")
                row("mic", "Microphone", data.device)
            }
            Section {
                row("waveform", "Speech", state.recommendedSpeech?.name ?? "")
                row("sparkles", "Cleanup", state.cleanupMode.label)
                row("character.book.closed", "Dictionary", "\(Fmt.number(data.dictionaryCount)) entries")
            }
            Section {
                row("clock.arrow.circlepath", "History", "\(data.week.count) this week")
                row("terminal", "Coding agents", "")
                Toggle(isOn: .constant(state.startAtLogin)) { Label("Start at login", systemImage: "power") }
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ symbol: String, _ title: String, _ value: String) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            Text(value).foregroundStyle(.secondary).lineLimit(1)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
    }

    private var historyPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").foregroundStyle(.secondary)
                    Text("History").font(.title3.bold())
                    Spacer()
                }
                SearchField(prompt: "Search")
                ForEach(data.entries.prefix(4)) { CompactHistoryCard(entry: $0) }
            }
            .padding(16)
        }
    }
}

/// History for a narrow column: the numbers wrap under the text.
struct CompactHistoryCard: View {
    let entry: PreviewEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(entry.text).lineLimit(3)
            StatsLine(entry: entry)
            HStack {
                Text(Fmt.when(entry.date)).foregroundStyle(.secondary)
                Spacer()
                Button {} label: { Label("Copy", systemImage: "doc.on.doc") }.buttonStyle(.link)
            }
            .font(.callout)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.08)))
    }
}

// MARK: - Pill options

/// Recorded loudness, 0...1 per bar, newest last: the same envelope for every option.
let speechLevels: [CGFloat] = (0..<40).map { i in
    let t = Double(i)
    return CGFloat(min(1, max(0.08, abs(sin(t / 2.3)) * (0.45 + 0.55 * abs(sin(t / 7.1))))))
}

enum PillMoment: String, CaseIterable {
    case recording, handsFree, words, transcribing, cleaning, done
}

/// Rounded bars, filled and centred, the iPhone's 3 pt bars.
struct Bars: View {
    let levels: [CGFloat]
    var height: CGFloat = 16
    var color: Color

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule().fill(color).frame(width: 3, height: max(3, levels[i] * height))
            }
        }
        .frame(height: height)
    }
}

/// The system's small spinner, drawn (ImageRenderer draws no AppKit controls).
struct Spinner: View {
    var color: Color

    var body: some View {
        ZStack {
            ForEach(0..<8) { i in
                Capsule().fill(color.opacity(0.25 + 0.75 * Double(i) / 7))
                    .frame(width: 2, height: 4.5)
                    .offset(y: -5)
                    .rotationEffect(.degrees(Double(i) * 45))
            }
        }
        .frame(width: 16, height: 16)
    }
}

struct RecordingDot: View {
    var body: some View { Circle().fill(Color(nsColor: .systemRed)).frame(width: 8, height: 8) }
}

/// A Messages-style tail under the bubble's left end, pointing at the caret.
struct BubbleTail: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + 16, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.minX + 4, y: rect.maxY), control: CGPoint(x: rect.minX + 14, y: rect.maxY - 2))
        p.addQuadCurve(to: CGPoint(x: rect.minX + 26, y: rect.minY), control: CGPoint(x: rect.minX + 18, y: rect.maxY - 6))
        p.closeSubpath()
        return p
    }
}

/// A: the current dark bubble, with a red dot and the time inside it, states named in words, and a done state.
struct PillA: View {
    let moment: PillMoment
    let hotkey: String
    private let ink = Color.white

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) { content }
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(ink)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(Capsule().fill(Color(white: 0.07).opacity(0.94)))
                .overlay(Capsule().stroke(Color.white.opacity(0.14)))
            BubbleTail().fill(Color(white: 0.07).opacity(0.94)).frame(width: 40, height: 9).padding(.leading, 6)
        }
    }

    @ViewBuilder private var content: some View {
        switch moment {
        case .recording:
            RecordingDot()
            Bars(levels: Array(speechLevels.suffix(18)), color: ink)
            Text("0:14").foregroundStyle(ink.opacity(0.7))
        case .handsFree:
            RecordingDot()
            Bars(levels: Array(speechLevels.suffix(14)), color: ink)
            Text("0:14").foregroundStyle(ink.opacity(0.7))
            Text("\(hotkey) to stop").font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(ink.opacity(0.16)))
        case .words:
            RecordingDot()
            Bars(levels: Array(speechLevels.suffix(8)), color: ink)
            Text("…the Mac polish first and then").lineLimit(1)
            Text("0:14").foregroundStyle(ink.opacity(0.7))
        case .transcribing:
            Spinner(color: ink)
            Text("Transcribing")
        case .cleaning:
            Image(systemName: "sparkles")
            Text("Tidying 0.4 s")
        case .done:
            Image(systemName: "checkmark")
            Text("Pasted · 41 words")
        }
    }
}

/// B: the iPhone keyboard's recording strip: time over the microphone, the waveform, then cancel and done.
struct PillB: View {
    let moment: PillMoment
    let hotkey: String
    let device: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 14) { content }
            .padding(.leading, 16).padding(.trailing, 8)
            .frame(height: 52)
            .frame(minWidth: 300)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(scheme == .dark ? Color(white: 0.17) : Color(white: 0.985)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    @ViewBuilder private var content: some View {
        switch moment {
        case .recording, .handsFree, .words:
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) { RecordingDot(); Text("0:14").font(.system(size: 15, weight: .medium).monospacedDigit()) }
                Label(device, systemImage: "mic.fill").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if moment == .words {
                Text("…the Mac polish first and then").foregroundStyle(.secondary).lineLimit(1)
            } else {
                Bars(levels: Array(speechLevels.suffix(22)), height: 18, color: .primary)
            }
            Spacer(minLength: 0)
            round("xmark", "esc", filled: false)
            round("checkmark", moment == .handsFree ? hotkey : "let go", filled: true)
        case .transcribing, .cleaning:
            Spinner(color: .primary)
            Text(moment == .transcribing ? "Transcribing 0.1 s" : "Cleaning up 0.4 s").font(.system(size: 14, weight: .medium).monospacedDigit())
            Spacer(minLength: 0)
            round("xmark", "esc", filled: false)
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.title3)
            Text("Done in 0.4 s").font(.system(size: 14, weight: .medium).monospacedDigit())
            Spacer(minLength: 0)
            Text("41 words").font(.callout).foregroundStyle(.secondary).padding(.trailing, 8)
        }
    }

    private func round(_ symbol: String, _ key: String, filled: Bool) -> some View {
        VStack(spacing: 1) {
            Image(systemName: symbol).font(.system(size: 12, weight: .bold))
                .frame(width: 30, height: 30)
                .foregroundStyle(filled ? Color.white : Color.primary)
                .background(Circle().fill(filled ? Color.accentColor : Color.primary.opacity(0.08)))
            Text(key).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
        }
    }
}

/// C: a small pill in the system's light or dark: only the waveform while you speak, a check when done.
struct PillC: View {
    let moment: PillMoment
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 8) { content }
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Capsule().fill(scheme == .dark ? Color(white: 0.2) : Color.white))
            .overlay(Capsule().stroke(Color.primary.opacity(0.14)))
            .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
    }

    @ViewBuilder private var content: some View {
        switch moment {
        case .recording, .words:
            RecordingDot()
            Bars(levels: Array(speechLevels.suffix(12)), height: 14, color: .primary)
        case .handsFree:
            RecordingDot()
            Bars(levels: Array(speechLevels.suffix(12)), height: 14, color: .primary)
            Image(systemName: "lock.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
        case .transcribing, .cleaning:
            HStack(spacing: 4) {
                ForEach(0..<3) { i in Circle().fill(Color.primary.opacity(i == 1 ? 0.8 : 0.35)).frame(width: 5, height: 5) }
            }
            .frame(width: 40)
        case .done:
            Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                .frame(width: 40)
        }
    }
}

/// One option's pills, one moment per line, each named on the left: what the picture in the question shows.
struct PillSheet: View {
    let option: String
    let hotkey: String
    let device: String
    /// For "now": today's pill (PillView) drawn per moment; a missing moment shows that nothing is drawn.
    var now: [PillMoment: NSImage] = [:]
    @Environment(\.colorScheme) private var scheme

    private let moments: [(PillMoment, String)] = [
        (.recording, "Holding \u{2009}fn"), (.handsFree, "Hands-free"), (.words, "Words while speaking"),
        (.transcribing, "Transcribing"), (.cleaning, "Cleaning up"), (.done, "Done"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(moments, id: \.0) { moment, name in
                HStack(alignment: .center, spacing: 20) {
                    Text(name).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 150, alignment: .trailing)
                    pill(moment)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(28)
        .frame(width: 720, alignment: .leading)
        .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.93))
    }

    @ViewBuilder private func pill(_ moment: PillMoment) -> some View {
        switch option {
        case "now":
            if let image = now[moment] {
                Image(nsImage: image)
            } else {
                Text(moment == .done ? "Nothing: the pill hides" : "Same as holding fn").font(.system(size: 13)).italic().foregroundStyle(.secondary)
            }
        case "A": PillA(moment: moment, hotkey: hotkey)
        case "B": PillB(moment: moment, hotkey: hotkey, device: device)
        default: PillC(moment: moment)
        }
    }
}
