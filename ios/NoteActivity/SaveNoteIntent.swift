import AppIntents
import Foundation

/// The widget declares the button; LiveActivityIntent routes execution to the app that owns the microphone.
struct SaveNoteIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Save Note"
  static let isDiscoverable = false
  static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
  static let supportedModes: IntentModes = .background

  @Parameter(title: "Recording") var recordingID: String

  init() {}
  init(recordingID: String) { self.recordingID = recordingID }

  #if !V2T_NOTE_WIDGET
  @Dependency private var capture: NoteCapture
  #endif

  @MainActor
  func perform() async throws -> some IntentResult {
    #if !V2T_NOTE_WIDGET
    if let id = UUID(uuidString: recordingID) { try await capture.stop(id: id) }
    #endif
    return .result()
  }
}
