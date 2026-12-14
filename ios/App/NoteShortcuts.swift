import AppIntents

struct RecordVoiceNoteIntent: AudioRecordingIntent, LiveActivityIntent {
  static let title: LocalizedStringResource = "Record a Voice Note"
  static let description = IntentDescription("Start a note. Run this shortcut again to stop and save it in Notes.")
  static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
  static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

  @Dependency private var capture: NoteCapture

  @MainActor
  func perform() async throws -> some IntentResult & ProvidesDialog {
    let result: NoteCapture.ToggleResult
    do {
      result = try await capture.toggleFromShortcut()
    } catch let error as NoteCapture.Error where systemContext.currentMode.canContinueInForeground &&
        (error == .microphoneUnavailable || error == .liveActivityUnavailable) {
      // Some system conditions deny a fresh audio session in the background. Start the same note in the app.
      try await continueInForeground()
      capture.showNotes = true
      result = try await capture.toggleFromShortcut()
    }
    switch result {
    case .recording: return .result(dialog: "Recording a note.")
    case .saved: return .result(dialog: "Note saved.")
    case .noSpeech: return .result(dialog: "No speech detected.")
    }
  }
}

struct NoteShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(intent: RecordVoiceNoteIntent(), phrases: ["Record a voice note with \(.applicationName)"],
                shortTitle: "Record a Voice Note", systemImageName: "mic.fill")
  }
}
