import Foundation

public enum DictationState: String, Sendable {
  /// The app's mic session is warm: the mic key records without leaving the host app.
  case idle
  /// No warm session: the keyboard records by itself where it can (#243), else the mic key opens v2t once to start one.
  case needsApp
  case listening
  case transcribing
  /// Apple Intelligence is tidying the transcript (#123).
  case cleaningUp
  /// The keyboard has no Full Access, so it cannot talk to the app.
  case unavailable

  /// What the keyboard's recording panel says while the app works after Done (#123).
  public var waitingLabel: String { self == .cleaningUp ? "Cleaning up…" : "Transcribing…" }

  /// The same, with the elapsed time ticking in tenths: "Cleaning up 0.8 s".
  public func waitingLabel(elapsed: Double, locale: Locale = .current) -> String {
    "\(self == .cleaningUp ? "Cleaning up" : "Transcribing") \(Self.seconds(elapsed, locale: locale))"
  }

  /// What the suggestion bar says for a moment once the text is in: "Done in 1.4 s".
  public static func doneLabel(elapsed: Double, locale: Locale = .current) -> String { "Done in \(seconds(elapsed, locale: locale))" }

  /// Seconds in tenths, with the locale's decimal mark ("0.8 s", "0,8 s"); rounded down, so the ticking
  /// count never runs ahead of the clock.
  static func seconds(_ s: Double, locale: Locale) -> String {
    let tenths = (max(0, s) * 10).rounded(.down) / 10
    return "\(tenths.formatted(.number.precision(.fractionLength(1)).locale(locale))) s"
  }
}

/// The app and keyboard have separate Core ML caches. Remember successful loads separately too:
/// no record means we don't know whether this is an update, not that it is one.
struct SpeechLoadVersion {
  let key: String
  let version: String

  init(model: String, bundle: Bundle = .main) {
    key = "speech.loaded.\(bundle.bundleIdentifier ?? "").\(model)"
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    version = "\(build):\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
  }

  func afterUpdate(in defaults: UserDefaults) -> Bool {
    guard let previous = defaults.string(forKey: key) else { return false }
    return previous != version
  }

  func loaded(in defaults: UserDefaults) { defaults.set(version, forKey: key) }
}

/// Detail within `.transcribing`, not a new wire state: an older keyboard treats unknown states as `.needsApp`.
/// Done still measures the whole wait. Only the transcription clock starts at decode.
enum DictationProgress: Codable, Equatable, Sendable {
  case finishing  // collecting the last samples or checking that the selected language is ready
  case loading(since: Date, afterUpdate: Bool)
  case transcribing(since: Date)

  // Reloads using the compiled copy took under a second on the phone (internal/faq-evidence.md, Nano).
  // Keep just the spinner for that first second, without flashing either stage's name.
  static let delay: TimeInterval = 1

  func label(at now: Date) -> String {
    switch self {
    case .finishing: return ""
    case .loading(let since, let update):
      guard now.timeIntervalSince(since) >= Self.delay else { return "" }
      return update ? "Loading the model after\nthe update… Just a moment!" : "Loading model…"
    case .transcribing: return DictationState.transcribing.waitingLabel
    }
  }

  private struct Message: Codable {
    let request: String
    let progress: DictationProgress
  }
  private static let key = "dictation.progress"

  static func write(_ progress: Self?, request: String, to defaults: UserDefaults) {
    guard let progress else { defaults.removeObject(forKey: key); return }
    defaults.set(try? JSONEncoder().encode(Message(request: request, progress: progress)), forKey: key)
  }

  static func read(request: String, from defaults: UserDefaults) -> Self? {
    guard let data = defaults.data(forKey: key), let message = try? JSONDecoder().decode(Message.self, from: data),
          message.request == request else { return nil }
    return message.progress
  }
}

/// Tracks when a dictation's post-Done wait began, keyed on its request id rather than panel visibility.
/// If the app's heartbeat lapses for over 3 s mid-transcription, the recording panel hides and later reopens
/// for the same request; keeping the earlier stop time prevents the wait counter and "Done in" from restarting (#170).
struct DictationWaitTimer: Equatable, Sendable {
  struct Stopped: Equatable, Sendable {
    let requestId: String
    let at: Date
  }

  /// The request whose wait is being timed, and when Done was tapped (or its wait was first shown).
  private(set) var stopped: Stopped?
  /// Seconds from Done to the delivered text, held until the panel closes and the suggestion bar is back.
  private(set) var doneIn: TimeInterval?
  private var lastState: DictationState = .idle

  /// The user tapped Done while listening for `requestId`.
  mutating func stopTapped(requestId: String, at now: Date = Date()) {
    stopped = Stopped(requestId: requestId, at: now)
  }

  /// A new dictation started or the user cancelled: discard any earlier wait and pending "Done in".
  mutating func reset() {
    stopped = nil
    doneIn = nil
  }

  /// Updates state for `requestId` and returns the stop time to display while waiting (nil otherwise).
  /// Hiding the panel on `.needsApp` (heartbeat lapse) or `.idle` (text still on its way) keeps a keyed stop
  /// time so reopening in `.transcribing`/`.cleaningUp` for the same request continues the same count.
  @discardableResult
  mutating func stateChanged(to state: DictationState, requestId: String, cancelled: Bool, at now: Date = Date()) -> Date? {
    let previous = lastState
    lastState = state
    if cancelled {
      reset()
      return nil
    }
    switch state {
    case .listening:
      // a new recording forgets any earlier wait; Done's tap immediately re-reports .listening for the same
      // request and must keep its stop time
      if previous != .listening || stopped?.requestId != requestId {
        stopped = nil
      }
      doneIn = nil
      return nil
    case .transcribing, .cleaningUp:
      if let existing = stopped, existing.requestId == requestId {
        return existing.at
      }
      stopped = Stopped(requestId: requestId, at: now)
      return now
    case .idle, .needsApp, .unavailable:
      // without a request id there is nothing to match a reopened wait against
      if stopped?.requestId.isEmpty == true { stopped = nil }
      return nil
    }
  }

  /// Records the elapsed wait when text arrives for `requestId`, consuming the stop time so it is never reused.
  mutating func textArrived(requestId: String, cancelled: Bool, at now: Date = Date()) {
    guard !cancelled, let existing = stopped, existing.requestId == requestId else {
      stopped = nil
      return
    }
    stopped = nil
    doneIn = max(0, now.timeIntervalSince(existing.at))
  }

  /// Returns and clears the pending "Done in" duration once the panel is hidden.
  mutating func takeDoneIn(panelHidden: Bool) -> TimeInterval? {
    guard panelHidden, let seconds = doneIn else { return nil }
    doneIn = nil
    stopped = nil
    return seconds
  }
}

/// The microphone the app records from, as the keyboard and the app show it (beside a mic icon) while dictating.
struct Microphone: Equatable, Sendable {
  /// What iOS calls the input ("iPhone Microphone", "Headset Microphone").
  let name: String
}

/// The wire between keyboard and app: Darwin notifications (no payload) plus App Group defaults for the
/// state, a heartbeat and the finished text. Each request and result carries an id so a late or repeated
/// notification is ignored.
enum DictationChannel {
  static let start = "es.luischav.v2t.dictation.start"
  static let stop = "es.luischav.v2t.dictation.stop"
  /// Cancel after Done: the app stops transcribing that dictation and keeps nothing of it.
  static let cancel = "es.luischav.v2t.dictation.cancel"
  /// The keyboard changed `Settings.microphoneChoice`: the app applies it to a warm or listening session (#248).
  static let microphoneChanged = "es.luischav.v2t.dictation.microphone"
  static let changed = "es.luischav.v2t.dictation.changed"
  /// The app's iCloud sync wrote downloaded dictionary entries or learned words: a keyboard open meanwhile (a
  /// background push can sync while it is) reloads the words autocorrect leaves alone.
  static let dictionarySynced = "es.luischav.v2t.dictionary.synced"
  /// The keyboard opened without Full Access, which iOS lets it say no other way: it may not write to the App Group.
  static let keyboardLacksFullAccess = "es.luischav.v2t.keyboard.lacks-full-access"
  static let stateKey = "dictation.state"
  static let heartbeatKey = "dictation.heartbeat"
  static let resultKey = "dictation.result"
  /// The id of the keyboard request the result answers (the request id the app saw when recording began).
  static let resultIdKey = "dictation.resultId"
  static let requestIdKey = "dictation.requestId"
  /// The request the keyboard asks the warm session to start recording for. `start` is a system-wide notification any
  /// app can post, so the app records only when the keyboard also wrote this to the App Group, and once.
  static let startAskedKey = "dictation.startAsked"
  static func askToStart(in defaults: UserDefaults) {
    defaults.set(defaults.string(forKey: requestIdKey), forKey: startAskedKey)
    post(start)
  }
  static func takeStart(from defaults: UserDefaults) -> Bool {
    guard let asked = defaults.string(forKey: startAskedKey), !asked.isEmpty else { return false }
    defaults.removeObject(forKey: startAskedKey)
    return asked == defaults.string(forKey: requestIdKey)
  }
  /// The id of the keyboard request the app could not transcribe: its recording waits in History.
  static let failedIdKey = "dictation.failedId"
  /// True once, for the keyboard whose request that is.
  static func takeFailure(of request: String, from defaults: UserDefaults) -> Bool {
    guard !request.isEmpty, defaults.string(forKey: failedIdKey) == request else { return false }
    defaults.removeObject(forKey: failedIdKey)
    return true
  }
  /// The last result id a keyboard typed, so a result is typed once, even by a keyboard attached later.
  static let deliveredIdKey = "dictation.deliveredId"
  /// The field the result belongs in (UITextDocumentProxy.documentIdentifier), stamped when the keyboard asks
  /// for a dictation and again when it stops one, so a keyboard opened in another field never types it.
  static let requestDocumentKey = "dictation.requestDocument"
  /// When the app's current recording began (seconds since 1970), so a keyboard that reopens mid-dictation (after a
  /// lock or an app switch, #280) counts the recording's time from its start rather than from its own appearance.
  static let listeningSinceKey = "dictation.listeningSince"
  /// The app refreshes the heartbeat every second while warm; older than this means no session.
  static let heartbeatTimeout: TimeInterval = 3
  static func sessionIsAlive(in defaults: UserDefaults) -> Bool {
    Date().timeIntervalSince1970 - defaults.double(forKey: heartbeatKey) < heartbeatTimeout
  }
  /// What the keyboard opens the app with, naming its request: another app or a web page can open v2t://dictate too,
  /// but cannot know the request the keyboard just wrote to the App Group, so it does not start a recording.
  static func url(request: String) -> URL {
    var c = URLComponents(string: "v2t://dictate")!
    c.queryItems = [URLQueryItem(name: "request", value: request)]
    return c.url!
  }

  /// Whether `url` is the keyboard asking for a dictation now. UI tests, which open the link in its place, name the
  /// request they launch the app with (V2T_KEYBOARD_REQUEST).
  static func keyboardAsked(_ url: URL, defaults: UserDefaults,
                            uiTestRequest: String? = ProcessInfo.processInfo.environment["V2T_KEYBOARD_REQUEST"]) -> Bool {
    guard url.scheme == "v2t", url.host == "dictate",
          let asked = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "request" })?.value,
          !asked.isEmpty else { return false }
    return asked == defaults.string(forKey: requestIdKey) || asked == uiTestRequest
  }
  /// The name of the microphone the warm session records from; empty when no session.
  static let microphoneNameKey = "dictation.microphone"

  static func writeMicrophone(_ mic: Microphone?, to defaults: UserDefaults) {
    defaults.set(mic?.name ?? "", forKey: microphoneNameKey)
  }

  /// None once the session is over, even if iOS ended the app before it could clear the name.
  static func readMicrophone(from defaults: UserDefaults) -> Microphone? {
    guard sessionIsAlive(in: defaults), let name = defaults.string(forKey: microphoneNameKey), !name.isEmpty else { return nil }
    return Microphone(name: name)
  }

  /// True while the speech model cannot take a recording: not on the device, failed to load, or loading for the
  /// first time. The mic key then opens the app, which offers the download, Try again, or shows it preparing.
  static let modelMissingKey = "dictation.modelMissing"

  /// The speech model the app downloaded for this device (`SpeechEngine.Model` raw value), so the keyboard loads the
  /// same one when it dictates by itself (#243).
  static let speechModelKey = "dictation.speechModel"

  /// When the keyboard began loading the speech model from its files (seconds since 1970), removed when the load
  /// ends: the app does not delete the model meanwhile (#243). Older than `keyboardLoadTimeout` means the keyboard
  /// ended mid-load and the mark is stale.
  static let keyboardLoadingKey = "dictation.keyboardLoading"
  /// The slowest load measured inside the keyboard was 31 s (iPhone 16 Pro, first open after an install).
  static let keyboardLoadTimeout: TimeInterval = 120

  /// A keyboard that is running writes the mark again every 30 s (`SpeechLoader`'s refresh) while it holds the model;
  /// one iOS suspended or ended stops. Twice that, so the app transcribes a dictation the keyboard left unfinished
  /// within a minute of the keyboard stopping (#273).
  static let keyboardAliveTimeout: TimeInterval = 60

  static func keyboardIsLoading(_ defaults: UserDefaults, now: Date = Date(), within: TimeInterval = keyboardLoadTimeout) -> Bool {
    let since = defaults.double(forKey: keyboardLoadingKey)
    return since > 0 && now.timeIntervalSince1970 - since < within
  }

  /// How many levels the app keeps (12.8 s at 20 a second): one per bar of the keyboard's waveform, which draws a bar
  /// every 6 pt. The widest keyboard, a 13-inch iPad in landscape (1,376 pt), draws 225; with fewer levels than bars
  /// the left part of the waveform stayed flat (#227). 256 covers a keyboard up to 1,560 pt wide.
  static let levelHistory = 256

  /// A microphone level for the waveform: the latest audio's root-mean-square as 0...1 over a 45 dB range, from near
  /// silence to loud speech.
  static func meterLevel(rms: Float) -> Float {
    let db = 20 * log10(max(rms, 1e-6))
    return min(1, max(0, (db + 55) / 45))
  }

  /// The microphone level while listening, newest last, each 0...1, written by the app 20 times a second for
  /// the keyboard's waveform. A file in the App Group rather than defaults, which are not meant for that rate.
  static var levelsFile: URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Settings.group)?.appending(path: "dictation-levels.bin")
  }

  static func writeLevels(_ levels: [Float]) {
    guard let url = levelsFile else { return }
    writeLevels(levels, to: url)
  }

  /// Atomic (a temporary file renamed over the old one): a plain write truncates the file first, so the
  /// keyboard, reading on its own timer, caught it empty or half-written and drew a flat waveform for a frame.
  static func writeLevels(_ levels: [Float], to url: URL) {
    try? levels.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: url, options: .atomic)
  }

  /// nil when the file could not be read, so the keyboard keeps the waveform it has instead of blanking it.
  static func readLevels() -> [Float]? {
    guard let url = levelsFile else { return nil }
    return readLevels(from: url)
  }

  static func readLevels(from url: URL) -> [Float]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
  }

  static func post(_ name: String) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
  }

  /// Observes a Darwin notification on the main queue until the returned token is released.
  static func observe(_ name: String, _ handler: @escaping @MainActor () -> Void) -> DarwinObserver {
    DarwinObserver(name: name, handler: handler)
  }
}

final class DarwinObserver: @unchecked Sendable {
  let name: String
  let handler: @MainActor () -> Void

  init(name: String, handler: @escaping @MainActor () -> Void) {
    self.name = name
    self.handler = handler
    let me = Unmanaged.passUnretained(self).toOpaque()
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), me, { _, observer, _, _, _ in
      guard let observer else { return }
      let o = Unmanaged<DarwinObserver>.fromOpaque(observer).takeUnretainedValue()
      DispatchQueue.main.async { MainActor.assumeIsolated { o.handler() } }
    }, name as CFString, nil, .deliverImmediately)
  }

  deinit {
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(), CFNotificationName(name as CFString), nil)
  }
}
