import AVFAudio
import SwiftUI
import V2TKeyboardCore

// PROTOTYPE, wipe me: three simpler Settings tabs to pick from (V2T_SETTINGS_PROTO = A, B or C).

/// A: one short list. B: four rows, each a page. C: only dictation and typing here; the notes rows move to Notes.
struct SettingsPrototype: View {
  let variant: String
  let keyboardSeen: Date?
  let build: DebuggingVisibility.Build

  var body: some View {
    List {
      switch variant {
      case "B":
        Section {
          NavigationLink { page("Dictation") { MicRow(); TidyRow(); LanguagesRow() } } label: {
            LabeledContent { Text(DictationSummary.text) } label: { Label("Dictation", systemImage: "waveform") }
          }
          .accessibilityIdentifier("v2t.dictation.open")
          NavigationLink { page("Keyboard") { LanguagesRow(); LearnRow() } } label: {
            Label("Keyboard", systemImage: "keyboard")
          }
          NavigationLink { page("Notes") { if ActionButton.isOnThisDevice { ActionButtonRow() }; NoteWebhookRow() } } label: {
            Label("Notes", systemImage: "note.text")
          }
          NavigationLink { MorePage(keyboardSeen: keyboardSeen, build: build) } label: { Label("More", systemImage: "ellipsis.circle") }
            .accessibilityIdentifier("v2t.more.open")
        }
      default:
        NeedsYouRow(keyboardSeen: keyboardSeen)
        Section {
          MicRow()
          TidyRow()
          LanguagesRow()
          LearnRow()
        }
        if variant == "A" {
          Section {
            if ActionButton.isOnThisDevice { ActionButtonRow() }
            NoteWebhookRow()
          }
        }
        Section {
          NavigationLink { MorePage(keyboardSeen: keyboardSeen, build: build) } label: { Text("More") }
            .accessibilityIdentifier("v2t.more.open")
        }
      }
    }
    .navigationTitle("Settings")
  }

  private func page(_ title: String, @ViewBuilder _ rows: () -> some View) -> some View {
    List { Section { rows() } }.navigationTitle(title)
  }
}

/// The one line a closed Dictation row shows.
enum DictationSummary {
  static var text: String { (Settings.shared.defaults.object(forKey: "cleanupEnabled") as? Bool ?? true) ? "Tidy" : "As heard" }
}

/// Shown only while iOS still needs a step from the user.
struct NeedsYouRow: View {
  let keyboardSeen: Date?
  var body: some View {
    if PermissionsPage.summary(keyboardSeen: keyboardSeen, microphone: AVAudioApplication.shared.recordPermission) == "Needs you" {
      Section {
        NavigationLink { PermissionsPage(keyboardSeen: keyboardSeen) } label: {
          Label("Finish setting up", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
        }
      }
    }
  }
}

struct MicRow: View {
  @EnvironmentObject var dictation: DictationService
  var body: some View {
    Toggle("Keep the mic ready", isOn: Binding(get: { dictation.state != .needsApp }, set: { $0 ? dictation.warmUp() : dictation.coolDown() }))
  }
}

struct TidyRow: View {
  @AppStorage("cleanupEnabled", store: Settings.shared.defaults) private var cleanup = true
  var body: some View { Toggle("Tidy punctuation", isOn: $cleanup) }
}

struct LearnRow: View {
  @AppStorage(Settings.personalLearningKey, store: Settings.shared.defaults) private var enabled = true
  var body: some View { Toggle("Learn from my typing", isOn: $enabled) }
}

/// Speech language, layout and two-language suggestions as one choice.
struct LanguagesRow: View {
  @State private var pick = LanguagesRow.current
  static var current: String {
    Settings.shared.suggestionLanguages.count > 1 ? "both" : Settings.shared.layoutLanguage == .spanish ? "es" : "en"
  }
  var body: some View {
    Picker("Languages", selection: $pick) {
      Text("English").tag("en")
      Text("Español").tag("es")
      Text("Both").tag("both")
    }
    .onChange(of: pick) {
      let s = Settings.shared
      switch pick {
      case "es": s.speechLanguage = "es"; s.layoutLanguage = .spanish; s.suggestionLanguages = [.spanish]
      case "both": s.speechLanguage = "auto"; s.suggestionLanguages = [s.layoutLanguage, s.layoutLanguage == .english ? .spanish : .english]
      default: s.speechLanguage = "en"; s.layoutLanguage = .english; s.suggestionLanguages = [.english]
      }
    }
  }
}

/// Everything rarely opened: Permissions, Advanced and About.
struct MorePage: View {
  let keyboardSeen: Date?
  let build: DebuggingVisibility.Build
  var body: some View {
    List {
      Section {
        NavigationLink { PermissionsPage(keyboardSeen: keyboardSeen) } label: {
          LabeledContent("Permissions", value: PermissionsPage.summary(keyboardSeen: keyboardSeen, microphone: AVAudioApplication.shared.recordPermission))
        }
        NavigationLink { AdvancedPage(build: build) } label: { Text("Advanced") }
        NavigationLink { AboutView() } label: { LabeledContent("About", value: HomeView.shortVersion) }
      }
    }
    .navigationTitle("More")
  }
}

/// C: the notes rows, from the Notes tab's toolbar.
struct NotesSettingsSheet: View {
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      List { Section { if ActionButton.isOnThisDevice { ActionButtonRow() }; NoteWebhookRow() } }
        .navigationTitle("Notes settings").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
  }
}
