import AppKit
import Carbon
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
            LabeledContent("Key") { DictationKeyPicker(state: state) }
            LabeledContent("Hands-free") {
                Text("Double-tap \(state.hotkeyName), tap again to stop").foregroundStyle(.secondary)
            }
            let micSelection = InputAudio.pickerSelection(selected: state.selectedInputDevice, devices: state.inputDevices)
            let micMissing = InputAudio.isSelectedMissing(selected: state.selectedInputDevice, devices: state.inputDevices)
            let defaultMicName = state.inputDevices.first(where: \.isDefault)?.name ?? state.inputDevice
            Picker("Microphone", selection: Binding(
                get: { micSelection },
                set: { state.choose(["audio.device", $0]) }
            )) {
                Text(InputAudio.systemDefaultLabel(defaultName: defaultMicName)).tag("")
                if !state.inputDevices.isEmpty {
                    Divider()
                    ForEach(state.inputDevices) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                if micMissing {
                    Divider()
                    Text("\(micSelection) (disconnected)").tag(micSelection)
                }
            }
            if micMissing {
                HStack(spacing: 8) {
                    Label(
                        "Selected microphone is disconnected. Using \(defaultMicName.isEmpty ? "system default" : defaultMicName) until it reconnects.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button("Sound Settings…") { state.openSoundSettings() }
                }
            } else {
                LabeledContent("Input settings") {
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

/// The same preset picker and custom editor in General and in onboarding.
struct DictationKeyPicker: View {
    @ObservedObject var state: AppState
    @State private var editing = false

    var body: some View {
        HStack(spacing: 8) {
            Picker("Dictation key", selection: Binding(get: { state.hotkey }, set: { state.choose(["hotkey.key", $0]) })) {
                ForEach(AppState.hotkeys, id: \.0) { Text($0.1).tag($0.0) }
                if state.isCustomHotkey {
                    Text(state.hotkeyKeyCap).accessibilityLabel(state.hotkeyName).tag(state.hotkey)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .accessibilityValue(state.hotkeyName)
            Button("Custom Shortcut…") { editing = true }
        }
        .sheet(isPresented: $editing) { CustomShortcutEditor(state: state) }
    }
}

private struct CustomShortcutEditor: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @FocusState private var fieldFocused: Bool
    @State private var text: String
    @State private var error: String?
    @State private var recorder: Any?

    init(state: AppState) {
        self.state = state
        _text = State(initialValue: state.isCustomHotkey ? state.hotkey : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Custom Dictation Shortcut").font(.headline)
            Text("A bound combination overrides app shortcuts.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Custom dictation shortcut", text: $text, prompt: Text("cmd + u or ctrl + m"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .accessibilityHint("Type the shortcut as text, for example control plus M.")
            HStack {
                Button(recorder == nil ? "Record shortcut" : "Stop recording") {
                    if recorder == nil { startRecording() } else { stopRecording() }
                }
                Text(recorder == nil ? "Type or record a shortcut." : "Press a shortcut. Esc stops recording.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(recorder != nil || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 365)
        .onAppear { fieldFocused = true }
        .onChange(of: text) { _ in error = nil }
        .onChange(of: fieldFocused) { if !$0 { stopRecording() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stopRecording() }
        .onDisappear(perform: stopRecording)
    }

    private func save() {
        if let message = state.saveHotkey(text) { showError(message) }
        else { dismiss() }
    }

    private func showError(_ message: String) {
        error = message
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private func startRecording() {
        guard let window = NSApplication.shared.keyWindow else { return }
        fieldFocused = true
        error = nil
        state.pauseHotkey(true)
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            guard fieldFocused, let window, event.window === window, window.isKeyWindow else { return event }
            if event.isARepeat { return nil }
            stopRecording()
            if event.keyCode == UInt16(kVK_Escape) { return nil }
            if let shortcut = ShortcutRecording.text(keyCode: event.keyCode, flags: event.modifierFlags) {
                text = shortcut  // Fill the field, but wait for an explicit Save.
            } else {
                showError("This key couldn’t be recorded. Try another key or type the shortcut instead.")
            }
            return nil
        }
    }

    private func stopRecording() {
        guard let recorder else { return }
        NSEvent.removeMonitor(recorder)
        self.recorder = nil
        state.pauseHotkey(false)
    }
}

/// Translate a local keyboard event to the engine's physical ANSI key names. Not a validator.
enum ShortcutRecording {
    private static let keys: [UInt16: String] = {
        var keys: [UInt16: String] = [
            49: "space", 48: "tab", 36: "return", 51: "delete", 123: "left", 124: "right", 125: "down", 126: "up",
        ]
        let letters: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
        let digits: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        let functions: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (code, key) in zip(letters, "abcdefghijklmnopqrstuvwxyz") { keys[code] = String(key) }
        for (code, key) in zip(digits, "0123456789") { keys[code] = String(key) }
        for (index, code) in functions.enumerated() { keys[code] = "f\(index + 1)" }
        return keys
    }()

    static func text(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> String? {
        guard let key = keys[keyCode] else { return nil }
        let names: [(NSEvent.ModifierFlags, String)] = [(.control, "ctrl"), (.option, "alt"), (.shift, "shift"), (.command, "cmd")]
        return (names.compactMap { flags.contains($0.0) ? $0.1 : nil } + [key]).joined(separator: "+")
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
