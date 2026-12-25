import UIKit
import V2TKeyboardCore

/// Settings shared by the app and the keyboard through the App Group. The keyboard can read them always,
/// and write them only with Full Access.
enum MicrophoneChoice: String, CaseIterable, Sendable {
  case iPhone = "iphone"
  /// Wired headphones, a USB mic or AirPods when one is connected; the iPhone's otherwise.
  case connected

  func label(isPad: Bool) -> String {
    switch self {
    case .iPhone: isPad ? "This iPad" : "This iPhone"
    case .connected: "Connected headset"
    }
  }

  func symbolName(isPad: Bool) -> String {
    switch self {
    case .iPhone: isPad ? "ipad" : "iphone"
    case .connected: "headphones"
    }
  }
}

/// What starts a dictation on the iPhone keyboard's letters: holding the space bar, the red mic key, or either.
enum DictateWith: String, CaseIterable, Sendable {
  case holdSpace, micKey, both

  var label: String {
    switch self {
    case .holdSpace: "Hold space"
    case .micKey: "Mic key"
    case .both: "Space or mic key"
    }
  }
}

/// The iPhone keyboard's dictation keys, from Settings › Keyboard.
struct DictationKeys: Equatable, Sendable {
  var with = DictateWith.holdSpace
  var micOnRight = false

  var holdsSpace: Bool { with != .micKey }
  var mic: MicKeyPlace { with == .holdSpace ? .off : micOnRight ? .right : .left }

  /// The setting on an iPhone. The iPad has none, so its floating keyboard, the iPhone's keys, keeps the mic key.
  @MainActor static var inUse: DictationKeys {
    UIDevice.current.userInterfaceIdiom == .phone ? Settings.shared.dictationKeys : DictationKeys(with: .micKey, micOnRight: true)
  }
}

final class Settings: @unchecked Sendable {
  static let group = "group.es.luischav.v2t"
  static let shared = Settings()
  let defaults: UserDefaults

  init(defaults: UserDefaults? = UserDefaults(suiteName: Settings.group)) {
    self.defaults = defaults ?? .standard
  }

  var layoutLanguage: KeyboardLanguage {
    get { KeyboardLanguage(rawValue: defaults.string(forKey: "layoutLanguage") ?? "") ?? .english }
    set { defaults.set(newValue.rawValue, forKey: "layoutLanguage") }
  }

  /// Languages whose words are suggested and corrected together (bilingual typing).
  var suggestionLanguages: [KeyboardLanguage] {
    get { (defaults.stringArray(forKey: "suggestionLanguages") ?? ["en", "es"]).compactMap(KeyboardLanguage.init(rawValue:)) }
    set { defaults.set(newValue.map(\.rawValue), forKey: "suggestionLanguages") }
  }

  /// The languages ticked in Settings › Keyboard; nil before the first tick, when `pickedLanguages` reads them
  /// from the speech language as earlier versions saved it.
  var keyboardLanguages: [KeyboardLanguage]? {
    get {
      let saved = defaults.stringArray(forKey: "keyboardLanguages")?.compactMap(KeyboardLanguage.init(rawValue:)) ?? []
      return saved.isEmpty ? nil : saved
    }
    set { defaults.set(newValue?.map(\.rawValue), forKey: "keyboardLanguages") }
  }

  /// The languages you speak and type in: those ticked, or before the first tick what earlier versions saved
  /// (detecting speech meant English and Español; otherwise the one speech language).
  var pickedLanguages: [KeyboardLanguage] {
    keyboardLanguages ?? (speechLanguage == "auto" ? [.english, .spanish] : [KeyboardLanguage(rawValue: speechLanguage) ?? .english])
  }

  var dictationKeys: DictationKeys {
    get { DictationKeys(with: previewDictateWith ?? DictateWith(rawValue: defaults.string(forKey: "dictateWith") ?? "") ?? .holdSpace,
                        micOnRight: defaults.bool(forKey: "micKeyOnRight")) }
    set {
      defaults.set(newValue.with.rawValue, forKey: "dictateWith")
      defaults.set(newValue.micOnRight, forKey: "micKeyOnRight")
    }
  }

  var learnedWords: Set<String> { Set(defaults.stringArray(forKey: "learnedWords") ?? []) }

  func learn(_ word: String) { _ = try? learn([word]) }

  /// Adds words to the learned ones and returns them all. The keyboard (a word kept) and the app (words from
  /// iCloud) each read, add to and write back the one array, so they do it under a file coordinator, which
  /// serialises them across processes in the App Group as it does the dictionary's writers.
  @discardableResult func learn(_ words: Set<String>) throws -> Set<String> {
    var all = Set<String>()
    var coordinationError: NSError?
    NSFileCoordinator().coordinate(writingItemAt: Self.learnedWordsLock, options: .forMerging, error: &coordinationError) { _ in
      let before = learnedWords
      all = before.union(words)
      if all != before { defaults.set(Array(all).sorted(), forKey: "learnedWords") }
    }
    if let e = coordinationError { throw e }
    return all
  }

  /// Only coordinated on, never written: the learned words live in the App Group's defaults.
  static let learnedWordsLock = (FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    ?? FileManager.default.temporaryDirectory).appending(path: "learnedWords")

  /// The emoji keyboard's default skin tone, nil for yellow: every emoji with tones shows it until a tone is
  /// picked for that emoji in the keyboard (StoredSkinTone).
  var emojiSkinTone: SkinTone? {
    get { StoredSkinTone(defaults)?.tone }
    set { StoredSkinTone(tone: newValue, date: Date().timeIntervalSince1970).save(to: defaults) }
  }

  /// Minutes the mic stays warm after the last dictation (0 = until turned off, -1 = off after each recording).
  /// -1 frees the microphone at once, but iOS never lets a background app start recording, so the keyboard's next
  /// mic tap opens v2t again: opt-in only.
  static let defaultWarmMinutes = 15

  var warmMinutes: Int {
    get { defaults.object(forKey: "warmMinutes") as? Int ?? Self.defaultWarmMinutes }
    set { defaults.set(newValue, forKey: "warmMinutes") }
  }

  /// Which microphone dictation records from. The iPhone's own by default, so AirPods keep playing music in
  /// high quality; a connected headset's or AirPods' mic turns Bluetooth headphones into a call headset.
  var microphoneChoice: MicrophoneChoice {
    get { MicrophoneChoice(rawValue: defaults.string(forKey: "microphoneChoice") ?? "") ?? .iPhone }
    set { defaults.set(newValue.rawValue, forKey: "microphoneChoice") }
  }

  /// Speech language for transcription: a language's code ("en", "fr") or "auto" to detect it.
  var speechLanguage: String {
    get { defaults.string(forKey: "speechLanguage") ?? "en" }
    set { defaults.set(newValue, forKey: "speechLanguage") }
  }

  /// When the keyboard last opened with Full Access. iOS gives an app no public way to ask whether its
  /// keyboard is added or has Full Access, and a keyboard without Full Access cannot write to the App
  /// Group, so this is the only signal that both setup steps were done. The app clears it once it learns that
  /// either was undone (`KeyboardSetup`).
  var keyboardFullAccessSeen: Date? {
    get { (defaults.object(forKey: "keyboardFullAccessSeen") as? Double).map(Date.init(timeIntervalSince1970:)) }
    set { defaults.set(newValue?.timeIntervalSince1970, forKey: "keyboardFullAccessSeen") }
  }

  /// UI tests only: the keyboard shows its recording view in this state ("listening" or "transcribing") with
  /// a made-up waveform, without a microphone session or Full Access. The app clears it on every launch.
  /// UI tests only (V2T_KEYBOARD_FIXTURE_AUDIO): a clip the keyboard "records" for an in-keyboard dictation instead of
  /// its microphone, so a Simulator run never captures the room. The app sets or clears it at every launch.
  var keyboardFixtureAudio: String? {
    get { defaults.string(forKey: "keyboardFixtureAudio") }
    set { defaults.set(newValue, forKey: "keyboardFixtureAudio") }
  }

  /// UI tests only, the `previewRecording` that waits: the recording view shows, with its made-up waveform, once the
  /// keyboard is asked to dictate.
  static let previewWhenAsked = "asked"

  /// Opt in to the keyboard's own recorder when v2t's mic session is off (#243).
  /// With the default off, v2t's session keeps recording through a lock, Control Centre and app switches (#280).
  static let keyboardRecordsItselfKey = "keyboardRecordsItself"
  var keyboardRecordsItself: Bool {
    get { defaults.bool(forKey: Self.keyboardRecordsItselfKey) }
    set { defaults.set(newValue, forKey: Self.keyboardRecordsItselfKey) }
  }

  /// UI tests: the keyboard opens on the letters whatever it was left on (#375), so one test's strip does not open
  /// the next test's keyboard.
  var keyboardOpensOnLetters: Bool {
    get { defaults.bool(forKey: "keyboardOpensOnLetters") }
    set { defaults.set(newValue, forKey: "keyboardOpensOnLetters") }
  }

  var previewRecording: String? {
    get { defaults.string(forKey: "previewRecording") }
    set { defaults.set(newValue, forKey: "previewRecording") }
  }

  /// UI tests only: the keyboard draws its own globe key (true) or not (false) whatever iOS asks for, so a
  /// Face ID Simulator can show the Touch ID iPhone's bottom row. The app clears it on every launch.
  var previewGlobeKey: Bool? {
    get { defaults.object(forKey: "previewGlobeKey") as? Bool }
    set { defaults.set(newValue, forKey: "previewGlobeKey") }
  }

  /// UI tests only: the key (its id) whose first tap the keyboard never gets (`TouchThief`). The app clears it on every launch.
  var plantedLostTouch: String? {
    get { defaults.string(forKey: "plantedLostTouch") }
    set { defaults.set(newValue, forKey: "plantedLostTouch") }
  }

  /// UI tests only: what starts a dictation, whatever Settings › Keyboard says. The app clears it on every launch, so a
  /// test run on a phone leaves its owner's choice alone.
  var previewDictateWith: DictateWith? {
    get { DictateWith(rawValue: defaults.string(forKey: "previewDictateWith") ?? "") }
    set { defaults.set(newValue?.rawValue, forKey: "previewDictateWith") }
  }

  /// When the keyboard debug log switches itself off; nil while it is off (#162). The app's switch sets it to 24
  /// hours from now, or to `KeyboardLogStore.untilTurnedOff` when it is kept on (#281).
  var keyboardDebugLogUntil: Date? {
    get { (defaults.object(forKey: "keyboardDebugLogUntil") as? Double).map(Date.init(timeIntervalSince1970:)) }
    set { defaults.set(newValue?.timeIntervalSince1970, forKey: "keyboardDebugLogUntil") }
  }

  /// Keep the keyboard debug log on until it is turned off, instead of for 24 hours (#281). While on, the log's
  /// deadline is `KeyboardLogStore.untilTurnedOff`; the choice is kept for the next time the log is turned on.
  var keyboardDebugLogKeptOn: Bool {
    get { defaults.bool(forKey: "keyboardDebugLogKeptOn") }
    set { defaults.set(newValue, forKey: "keyboardDebugLogKeptOn") }
  }

  /// The app syncs the dictionary and learned words through the user's iCloud when this is on (the keyboard
  /// never talks to iCloud).
  var iCloudSyncEnabled: Bool {
    get { defaults.object(forKey: "iCloudSync") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "iCloudSync") }
  }

  /// When the app's last iCloud sync of the dictionary finished without an error; nil before the first.
  var iCloudLastSynced: Date? {
    get { defaults.object(forKey: "iCloudLastSynced") as? Date }
    set { defaults.set(newValue, forKey: "iCloudLastSynced") }
  }

  /// A timing run's typing exercise turned the debug log on (it was off); the app's switch clears it. The run turns
  /// the log off afterwards only then, so a log that was already on stays on with its deadline.
  var keyboardDebugLogByTimingRun: Bool {
    get { defaults.bool(forKey: "keyboardDebugLogByTimingRun") }
    set { defaults.set(newValue, forKey: "keyboardDebugLogByTimingRun") }
  }

  /// The install (`DebuggingVisibility.install(of:)`) the app last found may use Debugging; nil when none may. The
  /// keyboard logs only for that install outside debug and Simulator builds.
  var debuggingInstall: String? {
    get { defaults.string(forKey: "debuggingInstall") }
    set { defaults.set(newValue, forKey: "debuggingInstall") }
  }

  /// Apple Intelligence (or the downloaded model) tidies each dictation when this is on and the model is available.
  var cleanupEnabled: Bool {
    get { defaults.object(forKey: "cleanupEnabled") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "cleanupEnabled") }
  }

  /// The user picked the downloaded cleanup model over Apple's (#343): set when they pick it (its
  /// download starts then), cleared when they pick Apple's, cancel or fail the download, the model will not load, or
  /// they delete it. The app runs it only once it is on the device (`localCleanupUsable`).
  static let localCleanupPickedKey = "localCleanupPicked"
  var localCleanupPicked: Bool {
    get { defaults.bool(forKey: Self.localCleanupPickedKey) }
    set { defaults.set(newValue, forKey: Self.localCleanupPickedKey) }
  }

  /// The downloaded cleanup model is on the device and has not failed to load, written by the app (the keyboard
  /// cannot see the app's files). With it picked and usable, the keyboard's own dictation, which cannot run it, gives
  /// the words as heard plus the dictionary's replacements; while it still downloads, Apple's model cleans there as
  /// it does in the app (`Cleaner.forKeyboard`).
  static let localCleanupUsableKey = "localCleanupUsable"
  var localCleanupUsable: Bool {
    get { defaults.bool(forKey: Self.localCleanupUsableKey) }
    set { defaults.set(newValue, forKey: Self.localCleanupUsableKey) }
  }

  /// When Record a Voice Note last started a note from outside the app (the Action button, Siri or Shortcuts; iOS does
  /// not say which). Set, it has been set up at least once, so the hint in an empty Notes goes (#365).
  static let noteShortcutRanKey = "noteShortcutRan"
  var noteShortcutRan: Date? {
    get { (defaults.object(forKey: Self.noteShortcutRanKey) as? Double).map(Date.init(timeIntervalSince1970:)) }
    set { defaults.set(newValue?.timeIntervalSince1970, forKey: Self.noteShortcutRanKey) }
  }

  /// Post each saved note to `noteWebhookAddress` (#364). Off until turned on. The address may hold a secret, as Slack's do.
  var noteWebhookOn: Bool {
    get { defaults.bool(forKey: "noteWebhookOn") }
    set { defaults.set(newValue, forKey: "noteWebhookOn") }
  }
  var noteWebhookAddress: String {
    get { defaults.string(forKey: "noteWebhookAddress") ?? "" }
    set { defaults.set(newValue, forKey: "noteWebhookAddress") }
  }

  /// Learn personal word and next-word counts on this device from what the user types (#191).
  static let personalLearningKey = "personalLearning"
  var personalLearningEnabled: Bool {
    get { defaults.object(forKey: Self.personalLearningKey) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Self.personalLearningKey) }
  }
}
