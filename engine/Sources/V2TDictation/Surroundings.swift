import V2TCleanup
import V2TCore
import V2TStore

/// A microphone, heard at 16 kHz in one channel.
public protocol AudioInput: Sendable {
  /// Hears until `stop`, and gives the microphone's name. `hear` gets the audio in order, `switched` the name of another
  /// microphone that took over, or nil while its own is gone and there is none. May take seconds.
  func start(hear: @escaping @Sendable ([Float]) -> Void, switched: @escaping @Sendable (String?) -> Void) throws -> String
  /// Hears nothing more, from here on. A `start` within `seconds` has no wait.
  func stop(keepOpenFor seconds: Double)
  /// The microphone to hear from the next `start` on, by its ID or its name; blank for the Mac's default input.
  func use(_ microphone: String)
  /// The microphone that stands in since the last `start` for the one to use, which is missing. Told once, until that one
  /// has been back.
  func standIn() -> String?
}

extension AudioInput {
  public func use(_ microphone: String) {}
  public func standIn() -> String? { nil }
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
  /// Whether another app listens to a microphone: a call.
  func isInCall() -> Bool
  /// Before v2t ends: whatever is still to be put back is.
  func settle()
}

/// Where the keys come from.
public protocol HotkeySource: AnyObject, Sendable {
  /// False where macOS does not let v2t hear them.
  func start() -> Bool
  /// Returns once the commands of every key until then are given.
  func stop()
  /// Hears them again where macOS stopped that without saying so. False where it had.
  func keepOn() -> Bool
  /// Another hotkey, once nothing is recorded or written.
  func use(_ hotkey: Hotkey)
  func undo()
  /// The wake phrase was said. False where a dictation goes on, and then none starts.
  func wake() -> Bool
  /// Dictation `id`, a hands-free one, has heard nobody for a while.
  func fallSilent(_ id: Int)
  /// Dictation `id` is over; false where it was cancelled, and then nothing may be pasted.
  func end(_ id: Int) -> Bool
}

/// A model v2t can run, not loaded yet.
public struct ModelChoice<Model: Sendable>: Sendable {
  /// Its full name for the history, and the one the menu shows.
  public let name: String, label: String
  /// Whether a speech model is quick enough to show words before their piece is done.
  public let previews: Bool
  /// What to tell the user about it, such as that it stands in for one v2t no longer has.
  public let notice: String?
  /// A loaded model goes on being used for as long as the settings choose one of the same id: its name, and what else it
  /// was loaded with.
  public let id: String
  /// What this Mac lacks for it, such as "needs macOS 15".
  public let needs: String?
  /// Where its files are. Nil where v2t does not download it.
  public let files: @Sendable () -> ModelFiles?
  public let load: @Sendable () async throws -> Model
  /// Brings its memory back while the user speaks, not after (#168).
  public let wake: @Sendable (Model) async -> Void

  public init(
    _ name: String, label: String, previews: Bool = true, notice: String? = nil, id: String? = nil,
    needs: String? = nil, files: @escaping @Sendable () -> ModelFiles? = { nil },
    wake: @escaping @Sendable (Model) async -> Void = { _ in },
    load: @escaping @Sendable () async throws -> Model
  ) {
    (self.name, self.label, self.previews, self.notice, self.id) = (name, label, previews, notice, id ?? name)
    (self.needs, self.files, self.wake, self.load) = (needs, files, wake, load)
  }
}

/// The models there are.
public protocol Models: Sendable {
  func speech(for settings: Settings) -> ModelChoice<any SpeechModel>
  func cleanup(for settings: Settings) -> ModelChoice<any CleanupModel>
}

/// The models dictations use, each perhaps still loading, and the settings they were chosen by.
public struct Equipment: Sendable {
  public var settings: Settings
  public var speech: Task<any SpeechModel, any Error>
  /// Nil with cleanup off.
  public var cleaner: Task<any CleanupModel, any Error>?
  /// The models' full names, for the history.
  public var speechName = "", cleanerName = ""
  /// `ModelChoice.id`.
  var speechID = "", cleanerID = ""
  /// The names the menu shows.
  public var speechLabel = "", cleanerLabel = ""
  /// Whether the speech model is quick enough to show words before their piece is done.
  public var previews = true
  /// What to tell the user about the models.
  var notice = ""
  /// Then another try is worth it when the settings are read again.
  var speechFailed = false, cleanerFailed = false
  /// Bring both models back while the user speaks (#168). Only the speech warm-up gates transcription.
  var wakeSpeech: @Sendable (any SpeechModel) async -> Void = { _ in }
  public var wake: @Sendable (_ cleans: Bool) async -> Void = { _ in }

  public init(settings: Settings, speech: Task<any SpeechModel, any Error>, cleaner: Task<any CleanupModel, any Error>?) {
    (self.settings, self.speech, self.cleaner) = (settings, speech, cleaner)
  }

  func cleans(_ app: FrontApp?) -> Bool { cleaner != nil && settings.cleans(app: app?.name, bundle: app?.bundle).0 }
}

extension Settings {
  public var cleanupMode: CleanupMode { CleanupMode(rawValue: mode) ?? .casual }
}

extension CleanupModel {
  /// `clean` as the settings and the dictionary say. The words "quote unquote" survive casual cleanup, which puts back what the
  /// model drops, and become marks after it (`UserDictionary.apply`). Strict cleanup has no such guard: v2t's own model
  /// dropped them in 27 of 60 uses, and the marks in 3 of 57, so there they are written first (#493).
  public func clean(
    _ text: String, as settings: Settings, _ dictionary: UserDictionary?
  ) async -> (text: String, report: CleanupReport) {
    let mode = settings.cleanupMode
    let given = mode == .strict ? dictionary?.quoted(text) : nil
    return await clean(given ?? text, mode: mode, vocabulary: dictionary?.terms ?? [])
  }
}
