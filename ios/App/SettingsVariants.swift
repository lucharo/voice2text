import AVFAudio
import SwiftUI
import V2TKeyboardCore

// PROTOTYPE (#283): three layouts for the home screen, chosen with V2T_SETTINGS_VARIANT=A|B|C. Throwaway: the
// layout Luis picks replaces HomeView's list and this file goes.

enum SettingsVariant: String { case a = "A", b = "B", c = "C" }

extension SettingsVariant {
  static var current: SettingsVariant? {
    ProcessInfo.processInfo.environment["V2T_SETTINGS_VARIANT"].flatMap { SettingsVariant(rawValue: $0) }
  }
  /// Shows the "better model" notice, for the prototype's screenshots.
  static var previewUpgrade: Bool { ProcessInfo.processInfo.environment["V2T_PREVIEW_UPGRADE"] == "1" }
}

/// What the person needs to know at a glance: ready, or the one step left.
struct ReadyState {
  let ready: Bool
  let title: String
  let detail: String

  @MainActor init(dictation: DictationService, keyboardSeen: Date?) {
    let device = dictation.recommendation.deviceName
    if keyboardSeen == nil {
      ready = false; title = "Finish setting up"; detail = "Add the v2t keyboard and allow Full Access."
    } else if dictation.recommendation.tier == .notSupported {
      ready = true; title = "Ready to type"; detail = "Dictation isn't supported on this \(device) yet."
    } else if !dictation.modelOnDevice && !SettingsVariant.previewUpgrade {
      ready = false; title = "Download speech"; detail = "\(dictation.recommendation.downloadMB) MB, once. Then it works offline."
    } else {
      ready = true; title = "Ready to dictate"; detail = "Speech stays on this \(device), offline."
    }
  }
}

/// One tap to the better model; the only thing it asks is the download.
struct UpgradeNotice: View {
  var compact = false
  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: "sparkles").font(.title3).foregroundStyle(Color.accentColor).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text("A better speech model is out").font(.subheadline.weight(.semibold))
        if !compact { Text("Fewer mistakes, same speed · 640 MB").font(.footnote).foregroundStyle(.secondary) }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      Button("Switch") {}
        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.small)
        .accessibilityIdentifier("v2t.upgrade.switch")
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("v2t.upgrade")
  }
}

/// The permissions, after onboarding: a row further down, a page with the state of each.
struct PermissionsPage: View {
  let keyboardSeen: Date?
  var body: some View {
    List {
      Section {
        PermissionRow(title: "v2t keyboard", detail: "Added in Settings › Keyboards", done: keyboardSeen != nil)
        PermissionRow(title: "Full Access", detail: "Lets the keyboard ask v2t to dictate", done: keyboardSeen != nil)
        PermissionRow(title: "Microphone", detail: "Asked the first time you dictate",
                      done: AVAudioApplication.shared.recordPermission == .granted)
      } footer: { Text("Nothing you type or say leaves this device.") }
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
  let title: String, detail: String, done: Bool
  var body: some View {
    LabeledContent {
      Label(done ? "On" : "Off", systemImage: done ? "checkmark.circle.fill" : "circle")
        .labelStyle(.titleAndIcon).foregroundStyle(.secondary)
    } label: {
      Text(title)
      Text(detail)
    }
  }
}

/// Everything most people never change, on one page.
struct AdvancedPage: View {
  @EnvironmentObject var dictation: DictationService
  var body: some View {
    List {
      Section("Microphone") {
        WarmLengthRow()
        MicrophoneRow()
      }
      Section("Keyboard") { SkinToneRow() }
      Section("Speech model") {
        LabeledContent("Model", value: dictation.recommendation.speech == .nemotron ? "Nemotron" : "Parakeet")
        Link("How we chose this model", destination: RecommendationCard.evaluation)
      }
      Section("Storage") { StorageRows() }
    }
    .navigationTitle("Advanced")
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct SkinToneRow: View {
  @State private var skinTone = Settings.shared.emojiSkinTone?.rawValue ?? 0
  var body: some View {
    Picker("Emoji skin tone", selection: Binding(get: { skinTone }, set: {
      skinTone = $0
      Settings.shared.emojiSkinTone = SkinTone(rawValue: $0)
    })) {
      Text("👋 Yellow").tag(0)
      ForEach(SkinTone.allCases, id: \.rawValue) { t in Text("👋" + t.modifier).tag(t.rawValue) }
    }
  }
}

struct CleanupToggle: View {
  @EnvironmentObject var dictation: DictationService
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  var body: some View {
    Toggle(isOn: $cleanup) {
      Text("Tidy punctuation")
      Text("Apple Intelligence, on this \(dictation.recommendation.deviceName)")
    }
    .disabled(dictation.recommendation.cleanup != .appleIntelligence)
  }
}

struct MicReadyToggle: View {
  @EnvironmentObject var dictation: DictationService
  var body: some View {
    Toggle(isOn: Binding(get: { dictation.state != .needsApp }, set: { $0 ? dictation.warmUp() : dictation.coolDown() })) {
      Text("Keep the mic ready")
      Text(dictation.state == .needsApp ? "Off" : "Dictate from any app without opening v2t")
    }
  }
}

struct LanguagePicker: View {
  @State private var language = Settings.shared.speechLanguage
  var body: some View {
    Picker("Language", selection: $language) {
      Text("English").tag("en")
      Text("Español").tag("es")
      Text("Detect").tag("auto")
    }
    .onChange(of: language) { Settings.shared.speechLanguage = language }
  }
}

struct LayoutPicker: View {
  @State private var layout = Settings.shared.layoutLanguage
  @State private var bilingual = Settings.shared.suggestionLanguages.count > 1
  var body: some View {
    Picker("Layout", selection: $layout) {
      Text("English").tag(KeyboardLanguage.english)
      Text("Español").tag(KeyboardLanguage.spanish)
    }
    .onChange(of: layout) { Settings.shared.layoutLanguage = layout }
    Toggle("Suggest in both languages", isOn: $bilingual)
  }
}

/// The variant's home, in place of HomeView's list.
struct VariantHome: View {
  let variant: SettingsVariant
  let keyboardSeen: Date?
  @Binding var tryText: String
  var body: some View {
    switch variant {
    case .a: VariantA(keyboardSeen: keyboardSeen)
    case .b: VariantB(keyboardSeen: keyboardSeen, tryText: $tryText)
    case .c: VariantC(keyboardSeen: keyboardSeen, tryText: $tryText)
    }
  }
}

// MARK: A: one calm list

struct VariantA: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var history: History
  @EnvironmentObject var dictionary: PersonalDictionary
  let keyboardSeen: Date?
  var body: some View {
    let s = ReadyState(dictation: dictation, keyboardSeen: keyboardSeen)
    NavigationStack {
      List {
        if SettingsVariant.previewUpgrade { Section { UpgradeNotice() } }
        Section {
          Label {
            VStack(alignment: .leading, spacing: 4) {
              Text(s.title).font(.headline)
              Text(s.detail).font(.subheadline).foregroundStyle(.secondary)
            }
          } icon: {
            Image(systemName: s.ready ? "checkmark.circle.fill" : "arrow.down.circle").foregroundStyle(Color.accentColor)
          }
        }
        Section("Dictation") {
          MicReadyToggle()
          CleanupToggle()
          LanguagePicker()
        }
        Section("Keyboard") { LayoutPicker() }
        Section {
          NavigationLink { DictionaryView() } label: { LabeledContent("Dictionary", value: "\(dictionary.items.count)") }
          NavigationLink { HistoryView() } label: { LabeledContent("History", value: "\(history.items.count)") }
        }
        Section {
          NavigationLink { PermissionsPage(keyboardSeen: keyboardSeen) } label: {
            LabeledContent("Permissions", value: keyboardSeen == nil ? "Needs you" : "All on")
          }
          NavigationLink("Advanced") { AdvancedPage() }
          NavigationLink { AboutView() } label: { LabeledContent("About", value: HomeView.shortVersion) }
        }
      }
      .navigationTitle("v2t")
    }
    .accessibilityIdentifier("v2t.variant.A")
  }
}

// MARK: B: try it first, settings in a tab

struct VariantB: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var history: History
  let keyboardSeen: Date?
  @Binding var tryText: String
  @FocusState private var focused: Bool
  var body: some View {
    let s = ReadyState(dictation: dictation, keyboardSeen: keyboardSeen)
    TabView {
      Tab("Try", systemImage: "keyboard") {
        NavigationStack {
          VStack(alignment: .leading, spacing: 16) {
            if SettingsVariant.previewUpgrade {
              UpgradeNotice(compact: true)
                .padding(12).background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
            }
            Label(s.title, systemImage: s.ready ? "checkmark.circle.fill" : "arrow.down.circle")
              .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            TextField("Type, swipe or dictate here", text: $tryText, axis: .vertical)
              .font(.title3).lineLimit(8...20).focused($focused)
              .padding(16)
              .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
            Spacer()
          }
          .padding(16)
          .background(Color(.systemGroupedBackground))
          .navigationTitle("v2t")
        }
      }
      Tab("History", systemImage: "clock") { NavigationStack { HistoryView() } }
      Tab("Settings", systemImage: "gearshape") {
        NavigationStack {
          List {
            Section("Dictation") {
              MicReadyToggle()
              CleanupToggle()
              LanguagePicker()
              NavigationLink("Dictionary") { DictionaryView() }
            }
            Section("Keyboard") { LayoutPicker() }
            Section {
              NavigationLink { PermissionsPage(keyboardSeen: keyboardSeen) } label: {
                LabeledContent("Permissions", value: keyboardSeen == nil ? "Needs you" : "All on")
              }
              NavigationLink("Advanced") { AdvancedPage() }
              NavigationLink { AboutView() } label: { LabeledContent("About", value: HomeView.shortVersion) }
            }
          }
          .navigationTitle("Settings")
        }
      }
    }
    .accessibilityIdentifier("v2t.variant.B")
  }
}

// MARK: C: a hub of places

struct VariantC: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var history: History
  @EnvironmentObject var dictionary: PersonalDictionary
  let keyboardSeen: Date?
  @Binding var tryText: String
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  var body: some View {
    let s = ReadyState(dictation: dictation, keyboardSeen: keyboardSeen)
    NavigationStack {
      List {
        Section {
          VStack(spacing: 8) {
            Image(systemName: s.ready ? "waveform.circle.fill" : "arrow.down.circle.fill")
              .font(.system(size: 56)).foregroundStyle(Color.accentColor)
              .accessibilityHidden(true)
            Text(s.title).font(.title2.bold())
            Text(s.detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if SettingsVariant.previewUpgrade {
              Button {} label: { Label("Switch to the better model · 640 MB", systemImage: "sparkles") }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                .padding(.top, 4)
                .accessibilityIdentifier("v2t.upgrade.switch")
            }
          }
          .frame(maxWidth: .infinity).padding(.vertical, 8)
        }
        Section {
          TextField("Try it: type, swipe or dictate", text: $tryText, axis: .vertical).lineLimit(2...4)
        }
        Section {
          NavigationLink { VariantCDictation() } label: {
            Label { LabeledContent("Dictation", value: cleanup ? "Tidied" : "As heard") } icon: { Image(systemName: "mic") }
          }
          NavigationLink { VariantCKeyboard() } label: {
            Label { LabeledContent("Keyboard", value: Settings.shared.layoutLanguage == .spanish ? "Español" : "English") } icon: { Image(systemName: "keyboard") }
          }
          NavigationLink { DictionaryView() } label: {
            Label { LabeledContent("Dictionary", value: "\(dictionary.items.count)") } icon: { Image(systemName: "book.closed") }
          }
          NavigationLink { HistoryView() } label: {
            Label { LabeledContent("History", value: "\(history.items.count)") } icon: { Image(systemName: "clock") }
          }
        }
        Section {
          NavigationLink { PermissionsPage(keyboardSeen: keyboardSeen) } label: {
            Label { LabeledContent("Permissions", value: keyboardSeen == nil ? "Needs you" : "All on") } icon: { Image(systemName: "lock") }
          }
          NavigationLink { AdvancedPage() } label: { Label("Advanced", systemImage: "slider.horizontal.3") }
          NavigationLink { AboutView() } label: {
            Label { LabeledContent("About", value: HomeView.shortVersion) } icon: { Image(systemName: "info.circle") }
          }
        }
      }
      .navigationTitle("v2t")
      .navigationBarTitleDisplayMode(.inline)
    }
    .accessibilityIdentifier("v2t.variant.C")
  }
}

struct VariantCDictation: View {
  var body: some View {
    List {
      Section { MicReadyToggle() }
      Section { CleanupToggle(); LanguagePicker() }
    }
    .navigationTitle("Dictation").navigationBarTitleDisplayMode(.inline)
  }
}

struct VariantCKeyboard: View {
  var body: some View {
    List { Section { LayoutPicker() } }
      .navigationTitle("Keyboard").navigationBarTitleDisplayMode(.inline)
  }
}
