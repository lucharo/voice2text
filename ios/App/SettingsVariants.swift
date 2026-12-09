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










/// The variant's home, in place of HomeView's list.
struct VariantHome: View {
  let variant: SettingsVariant
  let keyboardSeen: Date?
  @Binding var tryText: String
  var body: some View {
    switch variant {
    case .a: EmptyView()
    case .b: VariantB(keyboardSeen: keyboardSeen, tryText: $tryText)
    case .c: VariantC(keyboardSeen: keyboardSeen, tryText: $tryText)
    }
  }
}

// MARK: A: one calm list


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
              UpgradeNotice()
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
            Section("Keyboard") { LayoutRows() }
            Section {
              NavigationLink { PermissionsPage(keyboardSeen: keyboardSeen) } label: {
                LabeledContent("Permissions", value: keyboardSeen == nil ? "Needs you" : "All on")
              }
              NavigationLink("Advanced") { AdvancedPage(build: DebuggingVisibility.buildAtLaunch) }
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
          NavigationLink { AdvancedPage(build: DebuggingVisibility.buildAtLaunch) } label: { Label("Advanced", systemImage: "slider.horizontal.3") }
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
    List { Section { LayoutRows() } }
      .navigationTitle("Keyboard").navigationBarTitleDisplayMode(.inline)
  }
}
