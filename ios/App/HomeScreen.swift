import AVFAudio
import SwiftUI
import V2TKeyboardCore

/// The home screen (#283, Luis's pick A): one plain list. What most people change sits on top; permissions,
/// the model and everything rarely changed sit in rows lower down.
struct HomeList: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var history: History
  @EnvironmentObject var dictionary: PersonalDictionary
  let keyboardSeen: Date?
  @Binding var tryText: String
  let build: DebuggingVisibility.Build
  /// Opens onboarding again from the status row, for a step left undone.
  let setUp: () -> Void

  var body: some View {
    NavigationStack {
      List {
        if dictation.betterModel != nil { Section { UpgradeNotice() } }
        Section {
          if keyboardSeen == nil { KeyboardStatusRow(setUp: setUp) }
          SpeechStatusRow()
        }
        Section("Try it") { TryField(text: $tryText) }
        Section("Dictation") {
          MicReadyToggle()
          CleanupToggle()
          LanguagePicker()
        }
        Section("Keyboard") { LayoutRows() }
        Section {
          NavigationLink { DictionaryView() } label: { LabeledContent("Dictionary", value: "\(dictionary.items.count)") }
            .accessibilityLabel("Dictionary").accessibilityValue("\(dictionary.items.count)")
            .accessibilityIdentifier("v2t.dictionary.open")
          NavigationLink { HistoryView() } label: { LabeledContent("History", value: "\(history.items.count)") }
            .accessibilityLabel("History").accessibilityValue("\(history.items.count)")
            .accessibilityIdentifier("v2t.history.open")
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
      .navigationTitle("v2t")
      // a readable column on an iPad, as Settings keeps its rows; no effect at iPhone widths
      .frame(maxWidth: 720)
      .frame(maxWidth: .infinity)
      .background(Color(.systemGroupedBackground))
    }
  }
}

/// The keyboard step left from onboarding, with the button that finishes it. Gone once the keyboard has opened
/// with Full Access.
struct KeyboardStatusRow: View {
  let setUp: () -> Void
  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: "keyboard").font(.title2).foregroundStyle(Color.accentColor).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text("Add the keyboard").font(.headline)
        Text("Turn on v2t and Full Access in Settings.").font(.subheadline).foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      Button("Set up", action: setUp).buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        .accessibilityIdentifier("v2t.setUp")
    }
  }
}

/// Speech: ready, or the download (or load) under way, with the button for the step left.
struct SpeechStatusRow: View {
  @EnvironmentObject var dictation: DictationService

  var body: some View {
    let device = dictation.recommendation.deviceName
    HStack(spacing: 12) {
      Image(systemName: icon).font(.title2).foregroundStyle(Color.accentColor).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.headline)
        detail(device).font(.subheadline).foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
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
    HStack(spacing: 12) {
      Image(systemName: "sparkles").font(.title3).foregroundStyle(Color.accentColor).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text("A better speech model is out").font(.subheadline.weight(.semibold))
        switch dictation.switchState {
        case .downloading(let p)?: ProgressView(value: p) { Text("Downloading \(Int(p * 100))%").font(.footnote) }
        case .loading?: Text("Preparing it…").font(.footnote).foregroundStyle(.secondary)
        case .failed(let e)?: Text(e).font(.footnote).foregroundStyle(.secondary)
        default:
          Text("Fewer mistakes · \(dictation.betterModel?.downloadMB ?? 0) MB").font(.footnote).foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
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
  var body: some View {
    TextField("Type, swipe or dictate here", text: $text, axis: .vertical)
      .lineLimit(1...6)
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
  var body: some View {
    Toggle(isOn: Binding(get: { dictation.state != .needsApp }, set: { $0 ? dictation.warmUp() : dictation.coolDown() })) {
      Text("Keep the mic ready")
      Text(subtitle)
      if let mic = dictation.microphone, dictation.state != .needsApp { MicrophoneLabel(mic: mic) }
    }
    .accessibilityIdentifier("v2t.warm")
  }

  var subtitle: String {
    // where the keyboard dictates by itself (#243: Nemotron, the model it was measured with), off is the usual way
    guard dictation.state != .needsApp else {
      return dictation.speech == .nemotron ? "Off: the keyboard dictates by itself." : "Off: the keyboard's mic opens v2t once."
    }
    if warmMinutes < 0 { return "On: turns off after each recording." }
    if let until = dictation.warmUntil { return "On until \(until.formatted(date: .omitted, time: .shortened)). The orange dot shows while it's on." }
    return "On until you turn it off. The orange dot shows while it's on."
  }
}

/// Apple Intelligence cleanup on or off; greyed out, with why, where Apple Intelligence is unavailable.
struct CleanupToggle: View {
  @EnvironmentObject var dictation: DictationService
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  var available: Bool { dictation.recommendation.cleanup == .appleIntelligence }
  var body: some View {
    Toggle(isOn: $cleanup) {
      Text("Tidy punctuation")
      Text(available ? "Apple Intelligence, on this \(dictation.recommendation.deviceName)" : dictation.recommendation.cleanupUnavailable)
    }
    .disabled(!available)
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

/// What iOS lets the keyboard and the app do, asked for during onboarding and kept here afterwards.
struct PermissionsPage: View {
  @EnvironmentObject var dictation: DictationService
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
        Text(keyboardSeen == nil
          ? "iOS tells v2t the keyboard is on only once it opens: switch to it in Try it with the globe key."
          : "Nothing you type or say leaves this \(dictation.recommendation.deviceName).")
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
  let build: DebuggingVisibility.Build
  var body: some View {
    List {
      Section("Microphone") {
        WarmLengthRow()
        MicrophoneRow()
      }
      SkinToneSection()
      Section("Speech model") { ModelCard() }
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
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  var body: some View {
    let rec = dictation.recommendation
    VStack(alignment: .leading, spacing: 4) {
      Label(dictation.speech.displayName, systemImage: "waveform").font(.subheadline.weight(.semibold))
      Label(rec.cleanup == .appleIntelligence && !cleanup ? "Cleanup: off" : rec.cleanupName, systemImage: "sparkles").font(.subheadline)
      Text(rec.reason).font(.footnote).foregroundStyle(.secondary)
      if !rec.measured { Text(rec.untestedLine).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("v2t.model.untested") }
    }
    .padding(.vertical, 4)
    Link("How we chose this model", destination: Self.evaluation)
      .accessibilityIdentifier("v2t.model.evaluation")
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
