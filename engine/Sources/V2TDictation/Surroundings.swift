import V2TCore
import V2TStore

/// A microphone, heard at 16 kHz in one channel.
public protocol AudioInput: Sendable {
  /// Hears until `stop`, and gives the microphone's name. `hear` gets the audio in order, `switched` the name of another
  /// microphone that took over. May take seconds.
  func start(hear: @escaping @Sendable ([Float]) -> Void, switched: @escaping @Sendable (String) -> Void) throws -> String
  /// Hears nothing more, from here on. A `start` within `seconds` has no wait.
  func stop(keepOpenFor seconds: Double)
}

public struct FrontApp: Equatable, Sendable {
  public let name: String?, bundle: String?
  public init(name: String?, bundle: String?) { (self.name, self.bundle) = (name, bundle) }
}

/// The rest of the Mac, as far as a dictation touches it.
public protocol Desktop: Sendable {
  func frontApp() -> FrontApp?
  /// Pastes into the app in front. Asks `isWanted` when nothing is left to wait for, and pastes nothing on false.
  func paste(_ text: String, isWanted: @escaping @Sendable () -> Bool) async throws
  func notify(_ title: String, _ text: String)
  func openMicrophoneSettings()
  /// Pauses what plays, if anything does, and `resumeMusic` plays it on. Both return at once.
  func pauseMusic()
  func resumeMusic()
}

/// The models dictations use, each perhaps still loading, and the settings they were chosen by.
public struct Equipment: Sendable {
  public var settings: Settings
  public var speech: Task<any SpeechModel, any Error>
  /// Nil with cleanup off.
  public var cleaner: Task<any CleanupModel, any Error>?
  /// The models' full names, for the history.
  public var speechName = "", cleanerName = ""
  /// The names the menu shows.
  public var speechLabel = "", cleanerLabel = ""
  /// Whether the speech model is quick enough to show words before their piece is done.
  public var previews = true
  /// Brings the models' memory back while the user speaks, not after (#168).
  public var wake: @Sendable () async -> Void = {}

  public init(settings: Settings, speech: Task<any SpeechModel, any Error>, cleaner: Task<any CleanupModel, any Error>?) {
    (self.settings, self.speech, self.cleaner) = (settings, speech, cleaner)
  }
}
