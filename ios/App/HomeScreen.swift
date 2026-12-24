import AVFAudio
import SwiftUI
import V2TKeyboardCore
import V2TSpeech

/// Try is the field to dictate or type into, with any step left above it. Notes, History and Dictionary
/// are a tap away; Settings is a few rows, each opening one page.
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
    #if DEBUG
    .onAppear { if ProcessInfo.processInfo.environment["V2T_TAB"] == "dictionary" { selectedTab = .dictionary } }
    #endif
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
        if dictation.recommendation.tier != .notSupported, dictation.microphoneDenied { card { MicrophoneOffRow() } }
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

/// The Settings tab: a few rows, each opening one page with no page under it (Luis, 18 Dec 2026: "at maximum one
/// level deep"). Finish setting up shows only while iOS still needs a step; Developer only in a test build.
struct SettingsPage: View {
  let keyboardSeen: Date?
  let build: DebuggingVisibility.Build
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var localCleanup: LocalCleanupService
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  /// Read again each time the tab's first page shows, as the Keyboard page writes it.
  @State private var languages = KeyboardLanguages.current(in: .shared)

  var body: some View {
    List {
      if PermissionsPage.summary(keyboardSeen: keyboardSeen, microphone: AVAudioApplication.shared.recordPermission) == "Needs you" {
        Section {
          NavigationLink { PermissionsPage(keyboardSeen: keyboardSeen) } label: {
            Label("Finish setting up", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
          }
          .accessibilityIdentifier("v2t.permissions.open")
        }
      }
      Section {
        row("Dictation", symbol: "waveform", value: tidies ? "Tidy" : "As heard", id: "v2t.dictation.open") { DictationPage() }
        row("Keyboard", symbol: "keyboard", value: languages.name, id: "v2t.keyboard.open") { KeyboardPage() }
        row("Notes", symbol: "note.text", id: "v2t.notes.open") { NotesSettingsPage() }
        row("My details", symbol: "person.crop.circle", id: "v2t.details.open") { MyDetailsPage() }
      }
      Section {
        row("Advanced", symbol: "gearshape.2", id: "v2t.advanced.open") { AdvancedPage(keyboardSeen: keyboardSeen) }
        if build.showsDebugging { row("Developer", symbol: "hammer", id: "v2t.developer.open") { DeveloperPage() } }
        row("About", symbol: "info.circle", value: HomeView.shortVersion, id: "v2t.about.open") { AboutView() }
      } footer: {
        Text(HomeView.versionLine(build: build)).accessibilityIdentifier("v2t.version")
      }
    }
    .onAppear { languages = KeyboardLanguages.current(in: .shared) }
    .navigationTitle("Settings")
    // a readable column on an iPad, as Settings keeps its rows; no effect at iPhone widths
    .frame(maxWidth: 720)
    .frame(maxWidth: .infinity)
    .background(Color(.systemGroupedBackground))
  }

  /// Tidy only when cleanup is on and can run here, as the Dictation page's switch shows it.
  private var tidies: Bool { cleanup && localCleanup.cleanup(for: dictation.recommendation) != .dictionaryOnly }

  private func row(_ title: String, symbol: String, value: String? = nil, id: String,
                   @ViewBuilder page: @escaping () -> some View) -> some View {
    NavigationLink(destination: page) {
      if let value {
        LabeledContent { Text(value) } label: { Label(title, systemImage: symbol) }
      } else {
        Label(title, systemImage: symbol)
      }
    }
    .accessibilityIdentifier(id)
  }
}

/// A page under Settings: one list, its own rows only.
struct SettingsSubpage<Rows: View>: View {
  let title: String
  @ViewBuilder let rows: Rows
  var body: some View {
    List { rows }
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .frame(maxWidth: 720)
      .frame(maxWidth: .infinity)
      .background(Color(.systemGroupedBackground))
  }
}

/// The mic session and cleanup.
struct DictationPage: View {
  var body: some View {
    SettingsSubpage(title: "Dictation") {
      Section {
        MicReadyToggle()
        CleanupToggle()
      }
    }
  }
}

/// The languages you speak and type in, what starts a dictation, and the emoji skin tone.
struct KeyboardPage: View {
  var body: some View {
    SettingsSubpage(title: "Keyboard") {
      LanguagesSection()
      if UIDevice.current.userInterfaceIdiom == .phone { DictationKeysSection() }
      SkinToneSection()
    }
  }
}

/// Recording with the Action button, where the iPhone has one, and sending saved notes to a link.
struct NotesSettingsPage: View {
  @Environment(NoteCapture.self) private var capture
  var body: some View {
    if let webhook = capture.webhook {
      NoteWebhookView(webhook: webhook, title: "Notes") { actionButton }
    } else {
      SettingsSubpage(title: "Notes") { actionButton }
    }
  }

  @ViewBuilder private var actionButton: some View {
    if ActionButton.isOnThisDevice { ActionButtonSections() }
  }
}

/// The keyboard debug log and the typing exercise, in TestFlight, debug and Simulator builds only.
struct DeveloperPage: View {
  var body: some View {
    SettingsSubpage(title: "Developer") {
      KeyboardLogSection()
    }
  }
}

/// The keyboard step left from onboarding, with the button that finishes it. Gone once the keyboard has opened
/// with Full Access.
struct KeyboardStatusRow: View {
  let setUp: () -> Void
  var body: some View {
    StatusRowLayout(symbol: "keyboard") {
      if KeyboardSetup.isAdded() == true {
        Text("Finish adding the keyboard").font(.headline)
        Text("Allow Full Access, then switch to v2t once.").font(.subheadline).foregroundStyle(.secondary)
      } else {
        Text("Add the keyboard").font(.headline)
        Text("Turn on v2t and Full Access in Settings.").font(.subheadline).foregroundStyle(.secondary)
      }
    } action: {
      Button("Set up", action: setUp).buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        .accessibilityIdentifier("v2t.setUp")
    }
  }
}

/// The microphone turned off for v2t in iOS Settings, with the way there.
struct MicrophoneOffRow: View {
  var body: some View {
    StatusRowLayout(symbol: "mic.slash") {
      Text("The microphone is off").font(.headline)
      Text("Turn it on in Settings to dictate.").font(.subheadline).foregroundStyle(.secondary)
    } action: {
      OpenSettingsButton().buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        .accessibilityIdentifier("v2t.microphoneOff")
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
  /// With no mic key to see, the field says how to dictate.
  @State private var holdsSpace = false
  var body: some View {
    TextField(holdsSpace ? "Type, swipe, or hold space to dictate" : "Type, swipe or dictate here", text: $text, axis: .vertical)
      .lineLimit(lines)
      .onAppear { holdsSpace = DictationKeys.inUse.mic == .off }
      // UI tests try the keyboard in a numbers-and-punctuation field (V2T_TRY_KEYBOARD=numbers) whose app
      // rewrites the text after each change, as a field that formats its input does: it adds a "#";
      // and in an email, web address or number field
      .keyboardType(Self.keyboardType)
      // UI tests try My details in a field that asks for an email, a phone number, a name or an address (#382)
      .textContentType(Self.contentType)
      .onChange(of: text) {
        // after the edit's own update, which a change made inside it would be lost to
        if ProcessInfo.processInfo.environment["V2T_TRY_KEYBOARD"] == "numbers", !text.isEmpty, !text.hasSuffix("#") {
          DispatchQueue.main.async { text += "#" }
        }
      }
      .accessibilityIdentifier("v2t.try")
  }

  private static let keyboardType: UIKeyboardType = switch ProcessInfo.processInfo.environment["V2T_TRY_KEYBOARD"] {
  case "numbers": .numbersAndPunctuation
  case "email": .emailAddress
  case "web": .URL
  case "decimal": .decimalPad
  default: .default
  }

  private static let contentType: UITextContentType? = switch ProcessInfo.processInfo.environment["V2T_TRY_FIELD"] {
  case "email": .emailAddress
  case "phone": .telephoneNumber
  case "name": .name
  case "address": .fullStreetAddress
  default: nil
  }
}

/// The microphone session the keyboard records through, with when it ends; off where the keyboard dictates itself.
struct MicReadyToggle: View {
  @EnvironmentObject var dictation: DictationService
  @AppStorage("warmMinutes", store: Settings.shared.defaults) private var warmMinutes = Settings.defaultWarmMinutes
  var body: some View {
    Toggle(isOn: Binding(get: { dictation.state != .needsApp }, set: { $0 ? dictation.warmUp() : dictation.coolDown() })) {
      Text("Keep the mic ready")
      // while on: when it ends and the input it records from; no line explaining the switch
      if dictation.state != .needsApp, let until = dictation.warmUntil, warmMinutes >= 0 {
        Text("Until \(until.formatted(date: .omitted, time: .shortened))")
      }
      if let mic = dictation.microphone, dictation.state != .needsApp { MicrophoneLabel(mic: mic) }
      if dictation.microphoneDenied { Text("The microphone is off for v2t in iOS Settings.") }
    }
    .accessibilityIdentifier("v2t.warm")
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
    // where nothing can clean it reads off, whatever is saved for when something can
    Toggle(isOn: kind == .dictionaryOnly ? .constant(false) : $cleanup) {
      Text("Tidy punctuation")
      // why it is greyed out; no line explaining the switch otherwise
      if kind == .dictionaryOnly {
        Text(rec.cleanupUnavailable)
      }
    }
    .disabled(kind == .dictionaryOnly)
    .accessibilityIdentifier("v2t.cleanup")
  }
}

/// The languages you speak and type in, any number of those v2t supports. Speech, the layout and the suggestions follow
/// them: one language is used for all three; several have speech detect which one you speak, the keyboard suggest in
/// all of them, and the layout be the one picked for it.
struct KeyboardLanguages: Equatable {
  /// In the order v2t lists them, never empty.
  var picked: [KeyboardLanguage]
  /// One of `picked`.
  var layout: KeyboardLanguage

  var name: String { picked.map(\.info.name).joined(separator: ", ") }

  /// The ticked languages; before the first tick, what dictation listens for decides it. A new install listens for
  /// English while the keyboard suggests in English and Español, so it reads English until another is added.
  static func current(in settings: Settings) -> KeyboardLanguages {
    let saved = settings.pickedLanguages
    let picked = KeyboardLanguage.allCases.filter(saved.contains)
    return KeyboardLanguages(picked: picked, layout: picked.contains(settings.layoutLanguage) ? settings.layoutLanguage : picked[0])
  }

  /// What the Keys choice shows for a language: every one is QWERTY, some with letters of their own.
  static func keys(_ language: KeyboardLanguage) -> String {
    let extra = language.info.extraLetters
    return language.info.name + " (QWERTY" + (extra.isEmpty ? "" : " with " + extra) + ")"
  }

  /// Turns one language on or off. The last one stays on, and the layout moves to a language still picked.
  func toggling(_ language: KeyboardLanguage) -> KeyboardLanguages {
    var on = Set(picked)
    if on.contains(language) { if on.count > 1 { on.remove(language) } } else { on.insert(language) }
    let picked = KeyboardLanguage.allCases.filter(on.contains)
    return KeyboardLanguages(picked: picked, layout: picked.contains(layout) ? layout : picked[0])
  }

  func apply(to settings: Settings) {
    settings.keyboardLanguages = picked
    settings.speechLanguage = picked.count > 1 ? "auto" : picked[0].rawValue
    settings.layoutLanguage = layout
    settings.suggestionLanguages = [layout] + picked.filter { $0 != layout }
  }
}

/// A row per language to turn on or off, and the layout's language once there are several.
struct LanguagesSection: View {
  @State private var languages = KeyboardLanguages.current(in: .shared)
  var body: some View {
    Section("Languages") {
      ForEach(KeyboardLanguage.allCases, id: \.self) { language in
        let on = languages.picked.contains(language)
        Button { set(languages.toggling(language)) } label: {
          HStack {
            Text(language.info.name)
            Spacer()
            if on { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor) }
          }
        }
        .foregroundStyle(.primary)  // a plain row with a tick, as iOS lists its own choices
        .accessibilityIdentifier("v2t.language.\(language.rawValue)")
        .accessibilityAddTraits(on ? .isSelected : [])
      }
    }
    if languages.picked.count > 1 {
      Section {
        // applied on every pick, the one already shown included, so a pick always sets speech, layout and suggestions
        Picker("Keys", selection: Binding(get: { languages.layout }, set: { set(KeyboardLanguages(picked: languages.picked, layout: $0)) })) {
          ForEach(languages.picked, id: \.self) { Text(KeyboardLanguages.keys($0)).tag($0) }
        }
        .accessibilityIdentifier("v2t.layout")
      }
    }
  }

  private func set(_ new: KeyboardLanguages) {
    languages = new
    new.apply(to: .shared)
  }
}

/// On-device personal next-word and autocorrect learning switch and reset (#191), at the foot of the Dictionary tab.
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
    Toggle("Learn from typing", isOn: $enabled)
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
  let keyboardSeen: Date?

  /// The home screen row's value: "Needs you" while the keyboard has not opened with Full Access or the microphone
  /// was refused; "All on" once both are on; "Keyboard on" while the microphone waits for the first dictation.
  static func summary(keyboardSeen: Date?, microphone: AVAudioApplication.recordPermission) -> String {
    if keyboardSeen == nil || microphone == .denied { return "Needs you" }
    return microphone == .granted ? "All on" : "Keyboard on"
  }
  var body: some View {
    SettingsSubpage(title: "Permissions") { PermissionsSections(keyboardSeen: keyboardSeen) }
  }
}

/// The keyboard, Full Access and the microphone, each on or off, and the button to iOS Settings that turns them on.
struct PermissionsSections: View {
  let keyboardSeen: Date?
  var body: some View {
    Section("Permissions") {
      PermissionRow(title: "v2t keyboard", detail: "Settings › Keyboards › v2t", on: KeyboardSetup.isAdded() ?? (keyboardSeen != nil))
      PermissionRow(title: "Full Access", detail: "Lets the keyboard ask v2t to dictate", on: keyboardSeen != nil)
      PermissionRow(title: "Microphone", detail: "Needed to dictate",
                    on: AVAudioApplication.shared.recordPermission == .granted)
      OpenSettingsButton().accessibilityIdentifier("v2t.permissions.settings")
    }
  }
}

struct PermissionRow: View {
  let title: String, detail: String, on: Bool
  var body: some View {
    LabeledContent {
      Label(on ? "On" : "Off", systemImage: on ? "checkmark.circle.fill" : "circle").labelStyle(.titleAndIcon)
    } label: {
      Text(title)
      if !on { Text(detail) }
    }
  }
}

/// Everything most people never change, on one page with nothing under it.
struct AdvancedPage: View {
  @EnvironmentObject var dictation: DictationService
  @AppStorage(Settings.keyboardRecordsItselfKey, store: Settings.shared.defaults) private var keyboardRecordsItself = false
  let keyboardSeen: Date?
  var body: some View {
    SettingsSubpage(title: "Advanced") {
      PermissionsSections(keyboardSeen: keyboardSeen)
      Section("Microphone") {
        WarmLengthRow()
        MicrophoneRow()
        if SpeechLoader.runs(dictation.speech) {
          Toggle("Dictate in the keyboard", isOn: $keyboardRecordsItself)
            .accessibilityIdentifier("v2t.keyboardRecordsItself")
        }
      }
      SpeechModelSection()
      if dictation.recommendation.tier != .notSupported { CleanupModelSection() }
      Section("Storage") { StorageRows() }
    }
  }
}

/// The speech model: a row for each this device can pick, with the tick on the one in use. On 90 real
/// dictations 3.95% of Cohere Nano's words differed from Wispr Flow's transcript, against 4.94% of Nemotron's. It took
/// 0.27 s a clip against 0.10 s for Parakeet on an iPhone 16 Pro, before its faster decoder (internal/faq-evidence.md).
struct SpeechModelSection: View {
  /// The FAQ answer on the iPhone models we measured and why this one ships.
  static let evaluation = URL(string: "https://v2t.luischav.es/faq/#what-would-v2t-on-an-iphone-use")!
  @EnvironmentObject var dictation: DictationService

  var body: some View {
    let rec = dictation.recommendation
    Section {
      if rec.tier == .notSupported {
        Text(rec.notSupportedMessage)
      } else {
        // a model from before an update stays in use until the switch, so it has a row too
        let models = (rec.speechChoices.contains(dictation.speech) ? [] : [dictation.speech]) + rec.speechChoices
        if models.count == 1 {
          ModelLabel(title: models[0].displayName, detail: detail(models[0]))  // nothing to pick
        } else {
          ForEach(models, id: \.self, content: row)
        }
        if case .failed(let why)? = dictation.switchState, let model = dictation.switchingTo {
          VStack(alignment: .leading, spacing: 6) {
            Text("\(model.displayName): \(why)").font(.footnote).foregroundStyle(.red)
            Button("Try again") { use(model) }.font(.footnote)
          }
          .accessibilityIdentifier("v2t.speechModel.failed")
        }
        Link("How we chose this model", destination: Self.evaluation)
          .accessibilityIdentifier("v2t.model.evaluation")
      }
    } header: {
      Text("Speech model")
    } footer: {
      if rec.tier != .notSupported, !rec.measured { Text(rec.untestedLine).accessibilityIdentifier("v2t.model.untested") }
    }
  }

  /// The row of the model being fetched says how far it is; the tick stays on the one still in use.
  private func row(_ model: SpeechEngine.Model) -> some View {
    let state = dictation.switchingTo == model ? dictation.switchState : nil
    let busy = dictation.switchState?.isPreparing == true
    return ModelChoiceRow(title: model.displayName, detail: detail(model), progress: state, selected: dictation.speech == model) { use(model) }
      .disabled(busy && model != dictation.speech && model != dictation.switchingTo)
      .accessibilityIdentifier("v2t.speechModel.\(model.rawValue)")
  }

  private func detail(_ model: SpeechEngine.Model) -> String {
    let size = "\(model.downloadMB) MB"
    if model == dictation.recommendation.speech { return "v2t's default · \(size)" }
    return model == .nemotron ? "Up to 0.2 s faster, more mistakes · \(size)" : size
  }

  private func use(_ model: SpeechEngine.Model) { Task { await dictation.pickModel(model) } }
}

/// Which model tidies dictations (#343): Apple Intelligence, the default wherever it is available, or Faster cleanup
/// (Qwen2.5 0.5B), downloaded when picked. Measured on an iPhone 16 Pro over 188 real dictations: Qwen took 1.13 s per dictation
/// (median) against 2.53 s for Apple's model, but left 55% of filler words in against 23%.
struct CleanupModelSection: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var local: LocalCleanupService
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  @AppStorage(Settings.keyboardRecordsItselfKey, store: Settings.shared.defaults) private var keyboardRecordsItself = false
  @State private var confirmDelete = false

  var body: some View {
    let rec = dictation.recommendation
    let apple = rec.cleanup == .appleIntelligence
    let device = rec.deviceName
    Section {
      ModelChoiceRow(title: "Apple Intelligence",
                     detail: apple ? "Takes out more filler words · built in"
                       : rec.appleIntelligenceCompatible ? "Off or not ready on this \(device)." : "This \(device) can't run it.",
                     selected: apple && !local.picked) { local.pickApple() }
        .disabled(!apple)
        .accessibilityIdentifier("v2t.cleanupModel.apple")
      ModelChoiceRow(title: Recommendation.localCleanupName,
                     detail: "Twice as fast, leaves more filler words · \(local.model.downloadMB) MB",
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
      // only while the ticked model does not run: the switch on Dictation is off, or the keyboard dictates itself
      if !cleanup {
        Text("Tidy punctuation is off in Dictation.").accessibilityIdentifier("v2t.cleanupModel.offNote")
      } else if local.cleanup(for: rec) == .localModel, keyboardRecordsItself, SpeechLoader.runs(dictation.speech) {
        Text("Dictate in the keyboard can't run it, so you get the words as heard.")
          .accessibilityIdentifier("v2t.cleanupModel.keyboardNote")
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
      Text(ModelChoiceRow.preparing).font(.footnote).foregroundStyle(.secondary)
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

/// A model's name over what it costs.
struct ModelLabel: View {
  let title: String, detail: String
  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title)
      Text(detail).font(.footnote).foregroundStyle(.secondary)
    }
  }
}

/// One model to pick, with what it costs; a checkmark on the one in use.
struct ModelChoiceRow: View {
  static let preparing = "Preparing. The first time takes about half a minute."
  let title: String, detail: String
  /// Its download or first load, shown in place of what it costs.
  var progress: SpeechEngine.State?
  let selected: Bool
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      HStack {
        VStack(alignment: .leading, spacing: 6) {
          ModelLabel(title: title, detail: status)
          if case .downloading(let p)? = progress { ProgressView(value: p) }
        }
        Spacer()
        if case .loading? = progress { ProgressView() }
        if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold) }
      }
      .contentShape(.rect)
    }
    .tint(.primary)  // a choice, as Settings draws one: the title in the text colour, greyed out when disabled
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private var status: String {
    switch progress {
    case .downloading(let p)?: "Downloading \(Int(p * 100))%"
    case .loading?: Self.preparing
    default: detail
    }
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

/// What starts a dictation on the iPhone's keys, and the mic key's side when there is one. The iPad's keys are fixed.
struct DictationKeysSection: View {
  @State private var keys = Settings.shared.dictationKeys
  var body: some View {
    Section {
      Picker("Dictate with", selection: $keys.with) {
        ForEach(DictateWith.allCases, id: \.self) { Text($0.label) }
      }
      .accessibilityIdentifier("settings.dictateWith")
      if keys.mic != .off {
        Picker("Mic key", selection: $keys.micOnRight) {
          Text("Left of space").tag(false)
          Text("Right of space").tag(true)
        }
        .accessibilityIdentifier("settings.micKeySide")
      }
    }
    .onChange(of: keys) { Settings.shared.dictationKeys = keys }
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
    }
  }
}
