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
            TextField("Click here, hold \(state.hotkeyName) and speak…", text: $tryText, axis: .vertical)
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

/// The dictionary as two lists, as on the iPhone: words to spell exactly, and replacements.
struct DictionarySection: View {
    @ObservedObject var state: AppState
    @ObservedObject var dictionary: PersonalDictionary
    @State private var term = ""
    @State private var heard = ""
    @State private var written = ""
    @State private var error: String?

    var body: some View {
        let entries = dictionary.entries
        Section {
            HStack(spacing: 8) {
                TextField("Add a name, product or word", text: $term)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addTerm)
                Button("Add", action: addTerm).disabled(term.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ForEach(entries.terms, id: \.self) { word in
                EntryRow(text: word) { remove(word) }
            }
        } header: {
            Text("Spell exactly · \(entries.terms.count)")
        } footer: {
            Text("Cleanup spells these as written, and they win over what the speech model heard.")
                .font(.callout).foregroundStyle(.secondary)
        }
        Section {
            HStack(spacing: 8) {
                TextField("Heard", text: $heard).textFieldStyle(.roundedBorder)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                TextField("Written", text: $written).textFieldStyle(.roundedBorder).onSubmit(addReplacement)
                Button("Add", action: addReplacement)
                    .disabled(heard.trimmingCharacters(in: .whitespaces).isEmpty || written.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ForEach(entries.replacements, id: \.heard) { pair in
                EntryRow(text: "\(pair.heard)  →  \(pair.written)") { remove("\(pair.heard) => \(pair.written)") }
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
        // a sync or an edit in a text editor changed the file
        .onChange(of: state.dictionarySyncLine) { _ in dictionary.reload() }
    }

    private func addTerm() {
        attempt { try dictionary.addTerm(term); term = "" }
    }

    private func addReplacement() {
        attempt { try dictionary.addReplacement(heard: heard, written: written); heard = ""; written = "" }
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
