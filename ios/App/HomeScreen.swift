import AVFAudio
import SwiftUI
import V2TKeyboardCore

/// Try is the field to dictate or type into, with any step left above it. Notes, History and Dictionary
/// are a tap away; Settings holds what most people change, then rows for
/// Permissions, Advanced (everything rarely changed) and About.
struct HomeTabs: View {
  @Environment(NoteCapture.self) private var notes
  @Environment(\.scenePhase) private var scenePhase
  let keyboardSeen: Date?
  @Binding var tryText: String
  let build: DebuggingVisibility.Build
  /// Opens onboarding again from the keyboard row, for a step left undone.
  let setUp: () -> Void
  private enum Page { case tryIt, notes, history, dictionary, settings }
  @State private var selectedTab = Page.tryIt
  /// A new one brings Notes back to its list, from a note left open.
  @State private var notesVisit = 0

  var body: some View {
    TabView(selection: $selectedTab) {
      // Luis: the mic, with the keyboard it dictates into, as one icon
      Tab("Try", image: "MicKeyboard", value: Page.tryIt) { NavigationStack { TryPage(keyboardSeen: keyboardSeen, tryText: $tryText, setUp: setUp) } }
      Tab("Notes", systemImage: "note.text", value: Page.notes) { NavigationStack { NotesView() }.id(notesVisit) }
      Tab("History", systemImage: "clock", value: Page.history) { NavigationStack { HistoryView() } }
      Tab("Dictionary", systemImage: "character.book.closed", value: Page.dictionary) { NavigationStack { DictionaryView() } }
      Tab("Settings", systemImage: "gearshape", value: Page.settings) { NavigationStack { SettingsPage(keyboardSeen: keyboardSeen, build: build) } }
    }
    .onChange(of: notes.showNotes, initial: true) { _, show in
      guard show else { return }
      selectedTab = .notes
      notes.showNotes = false
    }
    // the recording screen closes on the list, where the note lands; one recorded with v2t shut leaves the tab alone
    .onChange(of: notes.showsRecorder && scenePhase == .active, initial: true) { _, seen in
      guard seen else { return }
      selectedTab = .notes
      notesVisit += 1
    }
    .onOpenURL { url in
      if url.scheme == "v2t", url.host == "notes" { selectedTab = .notes }
    }
    .modifier(NoteSetupLinkModifier())
  }
}

/// The first tab: the better-model notice and any setup step left, then a roomy field to try the keyboard in.
struct TryPage: View {
  @EnvironmentObject var dictation: DictationService
  let keyboardSeen: Date?
  @Binding var tryText: String
  let setUp: () -> Void

  var body: some View {
    ScrollView {
      VStack(spacing: 16) {
        if dictation.betterModel != nil { card { UpgradeNotice() } }
        if keyboardSeen == nil { card { KeyboardStatusRow(setUp: setUp) } }
        card { SpeechStatusRow() }
        TryField(text: $tryText, lines: 8...20).font(.title3)
          .padding(16)
          .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
      }
      .padding(16)
      // a readable column on an iPad; no effect at iPhone widths
      .frame(maxWidth: 720)
      .frame(maxWidth: .infinity)
    }
    .scrollDismissesKeyboard(.interactively)
    .background(Color(.systemGroupedBackground))
    .navigationTitle("v2t")
  }

  private func card(@ViewBuilder _ content: () -> some View) -> some View {
    content().padding(16)
      .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
  }
}

/// The Settings tab: dictation and keyboard settings, then Permissions, Advanced and About.
struct SettingsPage: View {
  let keyboardSeen: Date?
  let build: DebuggingVisibility.Build

  var body: some View {
    if let v = Settings.shared.settingsPrototype { SettingsPrototype(variant: v, keyboardSeen: keyboardSeen, build: build) } else { current }
  }

  private var current: some View {
    List {
      Section("Dictation") {
        MicReadyToggle()
        CleanupToggle()
        LanguagePicker()
      }
      Section("Keyboard") {
        LayoutRows()
        PersonalLearningRows()
      }
      Section("Notes") {
        if ActionButton.isOnThisDevice { ActionButtonRow() }
        NoteWebhookRow()
      }
      Section {
        let permissions = PermissionsPage.summary(keyboardSeen: keyboardSeen, microphone: AVAudioApplication.shared.recordPermission)
        NavigationLink { PermissionsPage(keyboardSeen: keyboardSeen) } label: {
          LabeledContent("Permissions", value: permissions)
        }
        .accessibilityLabel("Permissions").accessibilityValue(permissions)
        .accessibilityIdentifier("v2t.permissions.open")
        NavigationLink { AdvancedPage(build: build) } label: { Text("Advanced") }
          .accessibilityIdentifier("v2t.advanced.open")
        NavigationLink { AboutView() } label: { LabeledContent("About", value: HomeView.shortVersion) }
          .accessibilityIdentifier("v2t.about.open")
      } footer: {
        Text(HomeView.versionLine(build: build)).accessibilityIdentifier("v2t.version")
      }
    }
    .navigationTitle("Settings")
    // a readable column on an iPad, as Settings keeps its rows; no effect at iPhone widths
    .frame(maxWidth: 720)
    .frame(maxWidth: .infinity)
    .background(Color(.systemGroupedBackground))
  }
}

/// The keyboard step left from onboarding, with the button that finishes it. Gone once the keyboard has opened
/// with Full Access.
struct KeyboardStatusRow: View {
  let setUp: () -> Void
  var body: some View {
    StatusRowLayout(symbol: "keyboard") {
      Text("Add the keyboard").font(.headline)
      Text("Turn on v2t and Full Access in Settings.").font(.subheadline).foregroundStyle(.secondary)
    } action: {
      Button("Set up", action: setUp).buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        .accessibilityIdentifier("v2t.setUp")
    }
  }
}

/// A status row: an icon, the words, and the row's button beside them. At the accessibility text sizes the icon goes
/// and the button sits under the words, so no word breaks in the middle.
struct StatusRowLayout<Words: View, Action: View>: View {
  @Environment(\.dynamicTypeSize) private var typeSize
  let symbol: String
  let symbolFont: Font
  let words: Words
  let action: Action

  init(symbol: String, symbolFont: Font = .title2, @ViewBuilder words: () -> Words, @ViewBuilder action: () -> Action) {
    self.symbol = symbol
    self.symbolFont = symbolFont
    self.words = words()
    self.action = action()
  }

  var body: some View {
    if typeSize.isAccessibilitySize {
      VStack(alignment: .leading, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) { words }
        action
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      HStack(spacing: 12) {
        Image(systemName: symbol).font(symbolFont).foregroundStyle(Color.accentColor).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) { words }
          .frame(maxWidth: .infinity, alignment: .leading)
        action
      }
    }
  }
}

/// Speech: ready, or the download (or load) under way, with the button for the step left.
struct SpeechStatusRow: View {
  @EnvironmentObject var dictation: DictationService

  var body: some View {
    let device = dictation.recommendation.deviceName
    StatusRowLayout(symbol: icon) {
      Text(title).font(.headline)
      detail(device).font(.subheadline).foregroundStyle(.secondary)
    } action: {
      action
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("v2t.speech")
  }

  private var ready: Bool { dictation.engineState == .ready || dictation.engineState == .notDownloaded && dictation.modelOnDevice }

  private var title: String {
    if dictation.recommendation.tier == .notSupported { return "Dictation isn't supported yet" }
    if ready { return "Speech is ready" }
    switch dictation.engineState {
    case .downloading, .loading: return "Getting speech ready"
    case .failed: return "Speech didn't load"
    default: return "Download speech"
    }
  }

  private var icon: String {
    if dictation.recommendation.tier == .notSupported { return "mic.slash" }
    if ready { return "checkmark.circle.fill" }
    return dictation.engineState.isFailed ? "exclamationmark.triangle" : "arrow.down.circle"
  }

  @ViewBuilder private func detail(_ device: String) -> some View {
    if dictation.recommendation.tier == .notSupported {
      Text("The keyboard still works for typing. \(dictation.recommendation.notSupportedReason)")
    } else if ready {
      Text("Speech stays on this \(device), offline.")
    } else {
      switch dictation.engineState {
      case .downloading(let p): ProgressView(value: p) { Text("Downloading \(Int(p * 100))%") }
      case .loading: Text("Preparing it for this \(device)…")
      case .failed(let e): Text(e)
      default: Text("\(dictation.recommendation.downloadMB) MB, once. Then it works offline.")
      }
    }
  }

  @ViewBuilder private var action: some View {
    if dictation.recommendation.tier == .notSupported || ready || dictation.engineState.isPreparing {
      EmptyView()
    } else if dictation.engineState.isFailed {
      Button("Try again") { Task { await dictation.prepareModel() } }.buttonStyle(.bordered).buttonBorderShape(.capsule)
    } else {
      Button { Task { await dictation.prepareModel() } } label: { Label("Download", systemImage: "arrow.down") }
        .labelStyle(.titleAndIcon).fixedSize()
        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        .accessibilityLabel("Download, \(dictation.recommendation.downloadMB) MB")
        .accessibilityIdentifier("v2t.model.download")
    }
  }
}

/// A newer, better speech model is out: one line and one tap. The old model keeps dictating until the new one is
/// ready (`DictationService.switchToBetterModel`).
struct UpgradeNotice: View {
  @EnvironmentObject var dictation: DictationService
  var body: some View {
    StatusRowLayout(symbol: "sparkles", symbolFont: .title3) {
      Text("A better speech model is out").font(.subheadline.weight(.semibold))
      switch dictation.switchState {
      case .downloading(let p)?: ProgressView(value: p) { Text("Downloading \(Int(p * 100))%").font(.footnote) }
      case .loading?: Text("Preparing it…").font(.footnote).foregroundStyle(.secondary)
      case .failed(let e)?: Text(e).font(.footnote).foregroundStyle(.secondary)
      default:
        Text("Fewer mistakes · \(dictation.betterModel?.downloadMB ?? 0) MB").font(.footnote).foregroundStyle(.secondary)
      }
    } action: {
      if dictation.switchState == nil || dictation.switchState?.isFailed == true {
        Button(dictation.switchState == nil ? "Switch" : "Try again") { Task { await dictation.switchToBetterModel() } }
          .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
          .accessibilityIdentifier("v2t.upgrade.switch")
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("v2t.upgrade")
  }
}

/// A field to try the keyboard in; opening the v2t keyboard here also tells v2t it is set up.
struct TryField: View {
  @Binding var text: String
  var lines: ClosedRange<Int> = 1...6
  var body: some View {
    TextField("Type, swipe or dictate here", text: $text, axis: .vertical)
      .lineLimit(lines)
      // UI tests try the keyboard in a numbers-and-punctuation field (V2T_TRY_KEYBOARD=numbers) whose app
      // rewrites the text after each change, as a field that formats its input does: it adds a "#"
      .keyboardType(ProcessInfo.processInfo.environment["V2T_TRY_KEYBOARD"] == "numbers" ? .numbersAndPunctuation : .default)
      .onChange(of: text) {
        // after the edit's own update, which a change made inside it would be lost to
        if ProcessInfo.processInfo.environment["V2T_TRY_KEYBOARD"] == "numbers", !text.isEmpty, !text.hasSuffix("#") {
          DispatchQueue.main.async { text += "#" }
        }
      }
      .accessibilityIdentifier("v2t.try")
  }
}

/// The microphone session the keyboard records through, with when it ends; off where the keyboard dictates itself.
struct MicReadyToggle: View {
  @EnvironmentObject var dictation: DictationService
  @AppStorage("warmMinutes", store: Settings.shared.defaults) private var warmMinutes = Settings.defaultWarmMinutes
  @AppStorage(Settings.keyboardRecordsItselfKey, store: Settings.shared.defaults) private var keyboardRecordsItself = false
  var body: some View {
    Toggle(isOn: Binding(get: { dictation.state != .needsApp }, set: { $0 ? dictation.warmUp() : dictation.coolDown() })) {
      Text("Keep the mic ready")
      Text(subtitle)
      if let mic = dictation.microphone, dictation.state != .needsApp { MicrophoneLabel(mic: mic) }
    }
    .accessibilityIdentifier("v2t.warm")
  }

  var subtitle: String {
    guard dictation.state != .needsApp else {
      return dictation.speech == .nemotron && keyboardRecordsItself
        ? "Off: the keyboard tries to dictate in place." : "Off: the keyboard's mic opens v2t once to turn it on."
    }
    if warmMinutes < 0 { return "On: turns off after each recording." }
    if let until = dictation.warmUntil { return "On until \(until.formatted(date: .omitted, time: .shortened)). The orange dot shows while it's on." }
    return "On until you turn it off. The orange dot shows while it's on."
  }
}

/// Cleanup on or off, naming the model that cleans (Apple Intelligence, or the one downloaded in Advanced, #343);
/// greyed out, with why, where neither can run.
struct CleanupToggle: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var localCleanup: LocalCleanupService
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  var body: some View {
    let rec = dictation.recommendation
    let kind = localCleanup.cleanup(for: rec)
    Toggle(isOn: $cleanup) {
      Text("Tidy punctuation")
      switch kind {
      case .appleIntelligence: Text("Apple Intelligence, on this \(rec.deviceName)")
      case .localModel: Text("\(Recommendation.localCleanupName), on this \(rec.deviceName)")
      case .dictionaryOnly: Text(rec.cleanupUnavailable + (rec.tier == .notSupported ? "" : " Advanced has a model to download instead."))
      }
    }
    .disabled(kind == .dictionaryOnly)
    .accessibilityIdentifier("v2t.cleanup")
  }
}

struct LanguagePicker: View {
  @State private var language = Settings.shared.speechLanguage
  var body: some View {
    Picker("Speech language", selection: $language) {
      Text("English").tag("en")
      Text("Español").tag("es")
      Text("Detect").tag("auto")
    }
    .onChange(of: language) { Settings.shared.speechLanguage = language }
  }
}

/// The keyboard's layout and whether it suggests in both languages.
struct LayoutRows: View {
  @State private var layout = Settings.shared.layoutLanguage
  @State private var bilingual = Settings.shared.suggestionLanguages.count > 1
  var body: some View {
    Picker("Layout", selection: $layout) {
      Text("English").tag(KeyboardLanguage.english)
      Text("Español").tag(KeyboardLanguage.spanish)
    }
    .onChange(of: layout) { Settings.shared.layoutLanguage = layout; save() }
    Toggle("Suggest in both languages", isOn: $bilingual)
      .onChange(of: bilingual) { save() }
  }
  private func save() {
    Settings.shared.suggestionLanguages = bilingual ? [layout, layout == .english ? .spanish : .english] : [layout]
  }
}

/// On-device personal next-word and autocorrect learning switch and reset (#191).
struct PersonalLearningRows: View {
  @EnvironmentObject var dictation: DictationService
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage(Settings.personalLearningKey, store: Settings.shared.defaults) private var enabled = true
  @State private var stats = PersonalLanguageStore.stats()
  @State private var confirmReset = false
  @State private var resetError: String?

  private var statsSummary: String {
    if stats.isEmpty { return "Nothing learned yet." }
    let words = stats.uniqueWords == 1 ? "1 word" : "\(stats.uniqueWords) words"
    let pairs = stats.uniquePairs == 1 ? "1 pair" : "\(stats.uniquePairs) pairs"
    return "\(words) · \(pairs) kept on this \(dictation.recommendation.deviceName)."
  }

  var body: some View {
    Toggle(isOn: $enabled) {
      Text("Learn from typing")
      Text("Adapts next-word suggestions and autocorrect on this \(dictation.recommendation.deviceName) using word counts only. Never reads passwords or card fields.")
    }
    .onChange(of: enabled) { PersonalLanguageStore.notifyChanged() }
    .accessibilityIdentifier("v2t.personalLearning")

    VStack(alignment: .leading, spacing: 4) {
      Button("Reset learned suggestions", role: .destructive) { confirmReset = true }
        .disabled(stats.isEmpty)
        .accessibilityIdentifier("v2t.personalLearning.reset")
        .confirmationDialog("Reset learned suggestions?", isPresented: $confirmReset, titleVisibility: .visible) {
          Button("Reset", role: .destructive) {
            if PersonalLanguageStore.clear() {
              resetError = nil
              stats = PersonalLanguageStore.stats()
            } else {
              resetError = "Couldn't reset learned suggestions. Try again."
            }
          }
        } message: {
          Text("Deletes all learned word and next-word counts on this \(dictation.recommendation.deviceName). Your dictionary is not affected.")
        }
      Text(statsSummary)
        .font(.footnote).foregroundStyle(.secondary)
        .accessibilityIdentifier("v2t.personalLearning.stats")
      if let resetError {
        Text(resetError)
          .font(.footnote).foregroundStyle(.red)
          .accessibilityIdentifier("v2t.personalLearning.error")
      }
    }
    .onAppear { stats = PersonalLanguageStore.stats() }
    .onChange(of: scenePhase) { _, phase in if phase == .active { stats = PersonalLanguageStore.stats() } }
  }
}

/// What iOS lets the keyboard and the app do, asked for during onboarding and kept here afterwards.
struct PermissionsPage: View {
  @EnvironmentObject var dictation: DictationService
  @Environment(NoteCapture.self) private var notes
  let keyboardSeen: Date?

  /// The home screen row's value: "Needs you" while the keyboard has not opened with Full Access or the microphone
  /// was refused; "All on" once both are on; "Keyboard on" while the microphone waits for the first dictation.
  static func summary(keyboardSeen: Date?, microphone: AVAudioApplication.recordPermission) -> String {
    if keyboardSeen == nil || microphone == .denied { return "Needs you" }
    return microphone == .granted ? "All on" : "Keyboard on"
  }
  var body: some View {
    List {
      Section {
        PermissionRow(title: "v2t keyboard", detail: "Settings › Keyboards › v2t", on: keyboardSeen != nil)
        PermissionRow(title: "Full Access", detail: "Lets the keyboard ask v2t to dictate", on: keyboardSeen != nil)
        PermissionRow(title: "Microphone", detail: "Asked the first time you dictate",
                      on: AVAudioApplication.shared.recordPermission == .granted)
      } footer: {
        VStack(alignment: .leading, spacing: 6) {
          Text(keyboardSeen == nil
            ? "iOS tells v2t the keyboard is on only once it opens: switch to it in Try it with the globe key."
            : notes.webhook?.isSending == true
              ? "Saved notes go to the address you chose. Nothing else you type or say leaves this \(dictation.recommendation.deviceName)."
              : "Nothing you type or say leaves this \(dictation.recommendation.deviceName).")
          Text("To hide Apple's own mic button below the keyboard, turn off Enable Dictation in Settings › General › Keyboard.")
            .accessibilityIdentifier("v2t.permissions.dictationTip")
        }
      }
      Section {
        Button("Open Settings") {
          if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
      }
    }
    .navigationTitle("Permissions")
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct PermissionRow: View {
  let title: String, detail: String, on: Bool
  var body: some View {
    LabeledContent {
      Label(on ? "On" : "Off", systemImage: on ? "checkmark.circle.fill" : "circle").labelStyle(.titleAndIcon)
    } label: {
      Text(title)
      Text(detail)
    }
  }
}

/// Everything most people never change, on one page.
struct AdvancedPage: View {
  @EnvironmentObject var dictation: DictationService
  @AppStorage(Settings.keyboardRecordsItselfKey, store: Settings.shared.defaults) private var keyboardRecordsItself = false
  let build: DebuggingVisibility.Build
  var body: some View {
    List {
      Section("Microphone") {
        WarmLengthRow()
        MicrophoneRow()
        if dictation.speech == .nemotron {
          Toggle(isOn: $keyboardRecordsItself) {
            Text("Dictate in the keyboard")
            Text("When Keep the mic ready is off, try to record without opening v2t. Locking the screen or leaving the app ends the recording.")
          }
          .accessibilityIdentifier("v2t.keyboardRecordsItself")
        }
      }
      SkinToneSection()
      Section("Speech model") { ModelCard() }
      if dictation.recommendation.tier != .notSupported { CleanupModelSection() }
      Section("Storage") { StorageRows() }
      if build.showsDebugging { KeyboardLogSection() }
    }
    .navigationTitle("Advanced")
    .navigationBarTitleDisplayMode(.inline)
  }
}

/// The model in use and cleanup, why this device gets them, and the tests behind the choice.
struct ModelCard: View {
  /// The FAQ answer on the iPhone models we measured and why this one ships.
  static let evaluation = URL(string: "https://v2t.luischav.es/faq/#what-would-v2t-on-an-iphone-use")!
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var localCleanup: LocalCleanupService
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  var body: some View {
    let rec = dictation.recommendation
    let kind = localCleanup.cleanup(for: rec)
    VStack(alignment: .leading, spacing: 4) {
      Label(dictation.speech.displayName, systemImage: "waveform").font(.subheadline.weight(.semibold))
      Label(kind != .dictionaryOnly && !cleanup ? "Cleanup: off" : rec.cleanupName(kind), systemImage: "sparkles").font(.subheadline)
      Text(rec.reason(for: kind)).font(.footnote).foregroundStyle(.secondary)
      if !rec.measured { Text(rec.untestedLine).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("v2t.model.untested") }
    }
    .padding(.vertical, 4)
    Link("How we chose this model", destination: Self.evaluation)
      .accessibilityIdentifier("v2t.model.evaluation")
  }
}

/// Which model tidies dictations (#343): Apple Intelligence, the default wherever it is available, or Faster cleanup
/// (Qwen2.5 0.5B), downloaded when picked. Measured on an iPhone 16 Pro over 188 real dictations: Qwen took 1.13 s per dictation
/// (median) against 2.53 s for Apple's model, but left 55% of filler words in against 23%.
struct CleanupModelSection: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var local: LocalCleanupService
  @State private var confirmDelete = false

  var body: some View {
    let rec = dictation.recommendation
    let apple = rec.cleanup == .appleIntelligence
    let device = rec.deviceName
    Section {
      CleanupChoiceRow(title: "Apple Intelligence",
                       detail: apple ? "Built in, no download. Takes out more filler words."
                         : rec.appleIntelligenceCompatible ? "Off or not ready on this \(device)." : "This \(device) can't run it.",
                       selected: apple && !local.picked) { local.pickApple() }
        .disabled(!apple)
        .accessibilityIdentifier("v2t.cleanupModel.apple")
      CleanupChoiceRow(title: Recommendation.localCleanupName,
                       detail: "\(local.model.displayName) · about twice as fast, leaves more filler words in · "
                         + (local.isReady ? "on this \(device), \(StorageRows.size(local.bytes))" : "\(local.model.downloadMB) MB download"),
                       selected: local.picked || local.cleanup(for: rec) == .localModel) { local.pick() }
        .accessibilityIdentifier("v2t.cleanupModel.local")
      status(apple: apple)
      if local.bytes > 0, !local.phase.isBusy {
        Button(local.isReady ? "Delete faster cleanup" : "Delete the partial download", role: .destructive) { confirmDelete = true }
          .accessibilityIdentifier("v2t.cleanupModel.delete")
          .confirmationDialog("Delete faster cleanup?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { local.delete() }
          } message: {
            Text(apple ? "Apple Intelligence tidies your dictations instead." : "Your dictations get no cleanup until you download it again (\(local.model.downloadMB) MB).")
          }
      }
    } header: {
      Text("Cleanup model")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(apple ? "Apple Intelligence is used unless you pick another. Both run on this \(device); nothing leaves it."
             : "Faster cleanup runs on this \(device); nothing leaves it.")
        if dictation.speech == .nemotron {
          Text("With faster cleanup picked, Dictate in the keyboard gives the words as heard, plus your dictionary's replacements: the keyboard can't run it.")
            .accessibilityIdentifier("v2t.cleanupModel.keyboardNote")
        }
      }
    }
  }

  /// The download under way, the first load, or why it failed.
  @ViewBuilder private func status(apple: Bool) -> some View {
    switch local.phase {
    case .downloading(let p):
      VStack(alignment: .leading, spacing: 6) {
        ProgressView(value: p) { Text("Downloading \(Int(p * 100))%").font(.footnote) }
        if apple { Text("Apple Intelligence tidies your dictations until it's ready.").font(.footnote).foregroundStyle(.secondary) }
        Button("Cancel download") { local.cancelDownload() }.font(.footnote)
          .accessibilityIdentifier("v2t.cleanupModel.cancel")
      }
      .accessibilityIdentifier("v2t.cleanupModel.progress")
    case .installing:
      Text("Checking and unpacking it…").font(.footnote).foregroundStyle(.secondary)
    case .preparing:
      Text("Getting it ready for this \(dictation.recommendation.deviceName). The first time takes about half a minute.").font(.footnote).foregroundStyle(.secondary)
        .accessibilityIdentifier("v2t.cleanupModel.preparing")
    case .failed(let message):
      VStack(alignment: .leading, spacing: 6) {
        Text(message).font(.footnote).foregroundStyle(.red)
        Button("Try again") { local.pick() }.font(.footnote)
      }
      .accessibilityIdentifier("v2t.cleanupModel.failed")
    case .idle:
      EmptyView()
    }
  }
}

/// One cleanup model to pick, with what it costs; a checkmark on the one in use.
struct CleanupChoiceRow: View {
  let title: String, detail: String, selected: Bool
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text(title)
          Text(detail).font(.footnote).foregroundStyle(.secondary)
        }
        Spacer()
        if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold) }
      }
      .contentShape(.rect)
    }
    .tint(.primary)  // a choice, as Settings draws one: the title in the text colour, greyed out when disabled
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

extension LocalCleanupService.Phase {
  /// A download, install or first load is under way: the files must not be deleted under it.
  var isBusy: Bool {
    switch self {
    case .downloading, .installing, .preparing: true
    case .idle, .failed: false
    }
  }
}

/// The emoji skin tone the keyboard starts every emoji with.
struct SkinToneSection: View {
  /// 0 is yellow, 1 to 5 the skin tones.
  @State private var skinTone = Settings.shared.emojiSkinTone?.rawValue ?? 0
  var body: some View {
    Section {
      // written on every pick, the one already shown too: picking it again resets the tones picked for single
      // emoji in the keyboard since
      Picker("Emoji skin tone", selection: Binding(get: { skinTone }, set: {
        skinTone = $0
        Settings.shared.emojiSkinTone = SkinTone(rawValue: $0)
      })) {
        Text("👋 Yellow").tag(0)
        ForEach(SkinTone.allCases, id: \.rawValue) { t in Text("👋" + t.modifier).tag(t.rawValue) }
      }
      .accessibilityIdentifier("settings.skinTone")
    } header: {
      Text("Keyboard")
    } footer: {
      Text("Touch and hold an emoji in the v2t keyboard to pick another tone for it. iOS keeps the Apple keyboard's skin tones to itself.")
    }
  }
}
