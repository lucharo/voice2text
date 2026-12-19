import AppKit
import SwiftUI

// The window's settings that used to live only in the menu bar's submenus (key, microphone, pill, live words,
// start at login), and the dictionary as a page, the way the iPhone app shows it. Every change goes through the
// menu app's own code (AppState's actions), so the menu and the window stay one path.

/// Dictation: the key, hands-free, the microphone, the pill, live words, and a field to try it.
struct DictationSettingsSection: View {
    @ObservedObject var state: AppState
    @State private var tryText = ""

    var body: some View {
        Section {
            Picker("Key", selection: Binding(get: { state.hotkey }, set: { state.choose(["hotkey.key", $0]) })) {
                ForEach(AppState.hotkeys, id: \.0) { Text($0.1).tag($0.0) }
            }
            LabeledContent("Hands-free") {
                Text("Double-tap \(state.hotkeyName), tap again to stop").foregroundStyle(.secondary)
            }
            LabeledContent("Microphone") {
                HStack(spacing: 8) {
                    Text(state.inputDevice.isEmpty ? "System default" : state.inputDevice)
                        .foregroundStyle(.secondary).lineLimit(1)
                    Button("Sound Settings…") { state.openSoundSettings() }
                }
            }
            Picker("Pill", selection: Binding(get: { state.pillStyle }, set: { state.choosePill($0) })) {
                ForEach(AppState.pillStyles, id: \.0) { Text($0.1).tag($0.0) }
            }
            Toggle("Show words while speaking", isOn: state.liveWordsSwitch)
            WakePhraseRows(state: state)
            if state.globeKeyConflict {
                HStack(spacing: 8) {
                    Label("Set Keyboard → \"Press 🌐 key to\" to Do Nothing, or fn opens emoji too.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                    Spacer()
                    Button("Open Settings") { state.openKeyboardSettings() }
                }
            }
        } header: {
            Text("Dictation")
        }
        Section {
            TextField("Try it", text: $tryText, prompt: Text("Click here, hold \(state.hotkeyName) and speak…"), axis: .vertical)
                .labelsHidden()
                .lineLimit(3...5)
                .textFieldStyle(.plain)
        } header: {
            Text("Try it")
        }
        Section {
            Toggle("Start at login", isOn: state.startAtLoginSwitch)
        }
    }
}

/// Say a phrase to start a hands-free dictation: the switch, the phrase, and what listening means.
struct WakePhraseRows: View {
    @ObservedObject var state: AppState
    @State private var phrase = ""

    var body: some View {
        Toggle(isOn: state.wakeSwitch) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Start with a phrase")
                Text(state.wakeUnavailable
                     ? "Needs the Mac's own microphone, which this Mac does not have."
                     : "Listens through the Mac's own microphone, on this Mac only; macOS shows its orange dot. "
                        + "Ends after \(state.wakeSilence) s of silence, or \(state.hotkeyName).")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if state.wakeEnabled {
            LabeledContent("Phrase") {
                TextField("Phrase", text: $phrase, prompt: Text(state.wakePhrase))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                    .help("Up to 4 words, said in one breath")
                    .onSubmit {
                        let words = phrase.trimmingCharacters(in: .whitespaces)
                        if !words.isEmpty && words != state.wakePhrase { state.choose(["wake.phrase", words.lowercased()]) }
                    }
            }
            .onAppear { phrase = state.wakePhrase }
            .onChange(of: state.wakePhrase) { phrase = $0 }
        }
    }
}

/// The dictionary as two lists, as on the iPhone: words to spell exactly, and replacements.
struct DictionarySection: View {
    @ObservedObject var state: AppState
    @ObservedObject var dictionary: PersonalDictionary
    @State private var term = ""
    @State private var heard = ""
    @State private var written = ""
    @State private var error: String?
    /// The entry just added, said under its field: the lists are alphabetical, so it may land out of view.
    @State private var addedTerm: String?
    @State private var addedPair: String?

    var body: some View {
        let entries = dictionary.entries
        Section {
            HStack(spacing: 8) {
                TextField("Word", text: $term, prompt: Text("Add a name, product or word"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addTerm)
                Button("Add", action: addTerm).disabled(term.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let addedTerm {
                Label("Added \(addedTerm)", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(entries.terms.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }, id: \.self) { word in
                EntryRow(text: word) { remove(word) }
            }
        } header: {
            Text("Spell exactly · \(entries.terms.count)")
        } footer: {
            Text("Names and words the speech model gets wrong: cleanup spells them like this.")
                .font(.callout).foregroundStyle(.secondary)
        }
        Section {
            HStack(spacing: 8) {
                TextField("Heard", text: $heard, prompt: Text("Heard")).labelsHidden().textFieldStyle(.roundedBorder)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                TextField("Written", text: $written, prompt: Text("Written")).labelsHidden().textFieldStyle(.roundedBorder)
                    .onSubmit(addReplacement)
                Button("Add", action: addReplacement)
                    .disabled(heard.trimmingCharacters(in: .whitespaces).isEmpty || written.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let addedPair {
                Label("Added \(addedPair)", systemImage: "checkmark").font(.callout).foregroundStyle(.secondary)
            }
            // each with the line as stored, which remove needs: "teh=>the" and "teh => the" are both valid
            ForEach(Self.replacements(dictionary), id: \.line) { entry in
                EntryRow(text: "\(entry.heard)  →  \(entry.written)") { remove(entry.line) }
            }
        } header: {
            Text("Replace · \(entries.replacements.count)")
        } footer: {
            Text("Whole words, any case, after cleanup.").font(.callout).foregroundStyle(.secondary)
        }
        Section {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout)
            }
            if state.dictionarySyncAvailable {
                Toggle("Sync with iCloud", isOn: Binding(get: { state.dictionarySyncOn }, set: { state.setDictionarySync($0) }))
            }
            HStack {
                Text(state.dictionarySyncLine).foregroundStyle(.secondary)
                Spacer()
                Button("Open as Text") { state.openDictionaryFile() }
            }
        }
        .onAppear { dictionary.reload() }
        // an edit in a text editor, `v2t dictionary add` or a sync changed the file: re-read it while the page shows
        // (reload compares the text, so an unchanged file redraws nothing)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in dictionary.reload() }
    }

    /// The replacements as `entries` lists them (the first of two with one heard side), with each stored line,
    /// alphabetical by what is heard.
    static func replacements(_ dictionary: PersonalDictionary) -> [(line: String, heard: String, written: String)] {
        var seen = Set<String>()
        var out: [(line: String, heard: String, written: String)] = []
        for item in dictionary.items where seen.insert(item.key).inserted {
            if case .replacement(let heard, let written) = item.kind { out.append((item.line, heard, written)) }
        }
        return out.sorted { $0.heard.localizedCaseInsensitiveCompare($1.heard) == .orderedAscending }
    }

    private func addTerm() {
        let word = term.trimmingCharacters(in: .whitespaces)
        attempt { try dictionary.addTerm(word); term = ""; addedTerm = word }
    }

    private func addReplacement() {
        let pair = "\(heard.trimmingCharacters(in: .whitespaces)) → \(written.trimmingCharacters(in: .whitespaces))"
        attempt { try dictionary.addReplacement(heard: heard, written: written); heard = ""; written = ""; addedPair = pair }
    }

    /// `line` as stored: a term, or `heard => written`.
    private func remove(_ line: String) {
        attempt { try dictionary.remove(line) }
    }

    private func attempt(_ body: () throws -> Void) {
        do {
            try body()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// One dictionary entry, with a remove button that shows on hover (and always to VoiceOver).
private struct EntryRow: View {
    let text: String
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack {
            Text(text).textSelection(.enabled)
            Spacer()
            Button(action: remove) { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .help("Remove")
                .accessibilityLabel("Remove \(text)")
                .opacity(hovering ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
