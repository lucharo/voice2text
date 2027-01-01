import AppIntents
import CloudKit
import SwiftUI
import UniformTypeIdentifiers
import V2TKeyboardCore
import V2TSpeech

/// Registers for remote notifications and hands iCloud's silent pushes to the dictionary sync (`ICloudSync`). The
/// pushes ask for nothing the user sees, so no permission is asked: "If you do not request and receive
/// authorization for your app's interactions, the system delivers all remote notifications to your app silently"
/// (https://developer.apple.com/documentation/uikit/uiapplication/registerforremotenotifications()).
final class AppDelegate: NSObject, UIApplicationDelegate {
  /// The sync a push runs, set at launch; nil in the UI tests that run without iCloud.
  static var iCloud: ICloudSync?
  static var noteWebhook: NoteWebhook?

  func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    application.registerForRemoteNotifications()  // at every launch: CloudKit sends the pushes, so the token goes nowhere else
    return true
  }

  func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
    let id = CKNotification(fromRemoteNotificationDictionary: userInfo)?.subscriptionID
    return await Self.iCloud?.handlePush(subscriptionID: id) ?? .noData
  }

  /// iOS finished sending notes while v2t was not running and woke it to hear how they went.
  func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                   completionHandler: @escaping () -> Void) {
    guard identifier == NoteWebhook.sessionID, let webhook = Self.noteWebhook else { return completionHandler() }
    webhook.eventsDelivered = completionHandler
  }
}

@main struct V2TApp: App {
  @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  @StateObject private var history: History
  @StateObject private var dictionary: PersonalDictionary
  @StateObject private var dictation: DictationService
  @StateObject private var iCloud: ICloudSync
  @State private var notes: NoteCapture

  init() {
    // UI tests pick the keyboard layout through the launch environment
    if let layout = ProcessInfo.processInfo.environment["V2T_LAYOUT"], let l = KeyboardLanguage(rawValue: layout) {
      Settings.shared.layoutLanguage = l
      Settings.shared.defaults.removeObject(forKey: "learnedWords")  // each UI test starts with nothing learned
      // and with a new install's suggestions and speech language, whatever a Languages pick before it left
      for key in ["suggestionLanguages", "speechLanguage", "keyboardLanguages"] { Settings.shared.defaults.removeObject(forKey: key) }
      // or with the languages a test ticks (V2T_LANGUAGES, "fr" or "en,fr"), as Settings › Keyboard › Languages ticks them
      if let ticked = ProcessInfo.processInfo.environment["V2T_LANGUAGES"]?.split(separator: ",").compactMap({ KeyboardLanguage(rawValue: String($0)) }), !ticked.isEmpty {
        Settings.shared.keyboardLanguages = ticked
        Settings.shared.suggestionLanguages = [l] + ticked.filter { $0 != l }
      }
    }
    let env = ProcessInfo.processInfo.environment
    // the keyboard UI tests start with an empty dictionary and personal counts: a word an earlier test kept ("Teh")
    // would stop the next one's autocorrect (#147, #191)
    if env["V2T_RESET_DICTIONARY"] == "1" {
      try? PersonalDictionary().save(PersonalDictionary.header)
      PersonalLanguageStore.clear()
    }
    #if DEBUG
    if env["V2T_SEED_PERSONAL"] == "1", let dir = PersonalLanguageStore.groupDirectory {
      PersonalLanguageStore.clear(in: dir)
      let model = PersonalLanguageModel()
      model.load(from: dir)
      for _ in 0..<3 {
        model.record(word: "grab", sentenceStart: true)
        model.record(word: "some", previous: "grab")
        model.record(word: "espresso", previous: "some")
      }
      _ = model.flush(to: dir)
    }
    #endif
    Settings.shared.previewRecording = env["V2T_PREVIEW_RECORDING"]  // never left on after a UI test
    // UI tests start with details of their own (V2T_MY_DETAILS: JSON as MyDetails keeps it; "" for none)
    if let seed = env["V2T_MY_DETAILS"] {
      (seed.isEmpty ? MyDetails() : (try? JSONDecoder().decode(MyDetails.self, from: Data(seed.utf8))) ?? MyDetails()).save()
    }
    Settings.shared.keyboardFixtureAudio = env["V2T_KEYBOARD_FIXTURE_AUDIO"]
    Settings.shared.keyboardOpensOnLetters = env["V2T_KEYBOARD_OPENS_ON_LETTERS"] == "1"
    if let recordsItself = env["V2T_KEYBOARD_RECORDS_ITSELF"] {
      Settings.shared.keyboardRecordsItself = recordsItself == "1"
    }
    Settings.shared.previewGlobeKey = env["V2T_PREVIEW_GLOBE"].map { $0 == "1" }
    Settings.shared.plantedLostTouch = env["V2T_PLANT_LOST_TOUCH"]
    Settings.shared.previewDictateWith = env["V2T_DICTATE_WITH"].flatMap(DictateWith.init(rawValue:))
    // UI tests start the emoji keyboard from a known skin tone (0 yellow); the keyboard's own tones give way to it
    if let t = env["V2T_SKIN_TONE"].flatMap(Int.init) { Settings.shared.emojiSkinTone = SkinTone(rawValue: t) }
    // the debug log UI test starts with the log off and empty, and leaves it off
    if env["V2T_KEYBOARD_LOG_OFF"] == "1" {
      Settings.shared.keyboardDebugLogUntil = nil
      Settings.shared.keyboardDebugLogKeptOn = false
    }
    // tools/phone_kb_timing.sh: the log goes off again only if the typing exercise turned it on
    if env["V2T_EXERCISE_LOG_OFF"] == "1", Settings.shared.keyboardDebugLogByTimingRun {
      Settings.shared.keyboardDebugLogUntil = nil
      Settings.shared.keyboardDebugLogByTimingRun = false
    }
    // UI tests start as after install ("1": onboarding opens by itself) or with it already seen ("0")
    if let first = env["V2T_FIRST_LAUNCH"] {
      Settings.shared.aboutShown = first != "1"
      if first == "1" { Settings.shared.keyboardFullAccessSeen = nil }  // as just installed: the keyboard never opened
    }
    // UI tests see Notes and Settings before the Action button's shortcut has run ("0"), or after ("1")
    if let ran = env["V2T_NOTE_SHORTCUT_RAN"] { Settings.shared.noteShortcutRan = ran == "1" ? .now : nil }
    if let sentence = env["V2T_SPEAK_LOOP"] { SpokenClip.shared = SpokenClip(sentence: sentence) }
    // tools/fetch_kb_log.sh: devicectl may not read the App Group on a phone ("outside the directories the container
    // access policy allows"), only the app's own container, so the app copies the log there first, marked with the
    // script's token; any other launch deletes that copy, which holds typed text
    if let token = env["V2T_COPY_KEYBOARD_LOG"], !token.isEmpty, let dir = KeyboardLogStore.groupDirectory {
      KeyboardLogStore.copyForFetch(from: dir, token: token)
    } else {
      KeyboardLogStore.removeFetchCopy()
    }
    ExportFiles.remove(HistoryJSONL.prefix)
    ExportFiles.remove(KeyboardLogExport.prefix)
    if env["V2T_RESET_KEYBOARD_LOG"] == "1" {
      Settings.shared.keyboardDebugLogUntil = nil
      Settings.shared.keyboardDebugLogKeptOn = false
      if let dir = KeyboardLogStore.groupDirectory { KeyboardLogStore.clear(in: dir) }
    }
    // UI tests show History with dictations of their own (V2T_HISTORY: a JSON array as History stores it), kept
    // in a file of their own, so the Simulator's History is left as it was
    var testFiles: URL?
    #if targetEnvironment(simulator)
    // File failure tests control permissions on their own copies, never on the app's files.
    testFiles = env["V2T_TEST_FILES"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    #endif
    let h: History
    if let dir = testFiles {
      h = History(file: dir.appending(path: "history.json"), audio: dir)
    } else if let seed = env["V2T_HISTORY"] {
      let file = FileManager.default.temporaryDirectory.appending(path: "v2t-ui-test-history.json")
      try? Data(seed.utf8).write(to: file)
      // the keyboard's history UI tests (V2T_SEED_RECENT=1) show these in the keyboard too; the next launch without a
      // seed writes the real History's copy again
      h = History(file: file, recent: env["V2T_SEED_RECENT"] == "1" ? RecentDictations.file : nil)
    } else {
      h = History(inbox: KeyboardDictationInbox.file, audio: UnfinishedAudio.directory, recent: RecentDictations.file)
    }
    let d = testFiles.map { PersonalDictionary(file: $0.appending(path: "dictionary.txt")) } ?? PersonalDictionary()
    let store = testFiles.map { NoteStore(directory: $0) } ?? NoteStore()
    _history = StateObject(wrappedValue: h)
    _dictionary = StateObject(wrappedValue: d)
    let service = DictationService(recommendation: .current, history: h, dictionary: d)
    _dictation = StateObject(wrappedValue: service)
    #if targetEnvironment(simulator)
    // UI tests start with notes of their own (V2T_NOTES: a JSON array as NoteStore keeps it) and sending off. In the
    // Simulator's real file, so a launch iOS makes by itself, when an upload ends, opens them too
    if let seed = env["V2T_NOTES"] {
      store.replaceFile(with: Data(seed.utf8))
      Settings.shared.noteWebhookOn = false
      Settings.shared.noteWebhookAddress = ""
    }
    #endif
    let webhook = NoteWebhook(store: store)
    AppDelegate.noteWebhook = webhook
    let capture = NoteCapture(dictation: service, store: store, webhook: webhook)
    _notes = State(initialValue: capture)
    AppDependencyManager.shared.add(dependency: capture)
    let sync = ICloudSync(dictionary: d)
    _iCloud = StateObject(wrappedValue: sync)
    // UI tests that start with nothing learned run without iCloud (below)
    if env["V2T_LAYOUT"] == nil { AppDelegate.iCloud = sync }
    #if DEBUG
    // screenshots of the Dictionary tab: a dictionary file to start from and an iCloud state to show
    if let seed = env["V2T_SEED_DICTIONARY"], let text = try? String(contentsOfFile: seed, encoding: .utf8) { try? d.save(text) }
    if let state = env["V2T_ICLOUD_PREVIEW"] {
      sync.preview(state == "off" ? .off : state == "failed" ? .failed("The network connection was lost.") : .synced,
                   lastSynced: Date().addingTimeInterval(-120))
    }
    #endif
  }

  var body: some Scene {
    WindowGroup {
      HomeView()
        .environment(notes)
        .environmentObject(history)
        .environmentObject(dictionary)
        .environmentObject(dictation)
        .environmentObject(dictation.localCleanup)
        .environmentObject(iCloud)
        // UI tests that start with nothing learned (V2T_LAYOUT) run without iCloud: the Simulator's store keeps
        // what an earlier test synced and would bring it back
        .task {
          let env = ProcessInfo.processInfo.environment
          if env["V2T_LAYOUT"] == nil, env["V2T_ICLOUD_PREVIEW"] == nil { iCloud.start() }
        }
        .onOpenURL { dictation.opened($0) }
        .task {
          await dictation.loadModelIfOnDevice()  // downloads only when the user taps Download (#124)
          history.takeKeyboardDictations()
          dictation.transcribeUnfinished()  // a dictation the keyboard kept but could not finish (#273)
        }
    }
  }
}

struct HomeView: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var history: History
  @Environment(NoteCapture.self) private var notes
  @Environment(\.scenePhase) private var scenePhase
  @State private var tryText = ""
  @State private var keyboardSeen = KeyboardSetup.fullAccessSeen()
  /// The keyboard opened without Full Access: setup is no longer done.
  @State private var lostFullAccess: DarwinObserver?
  /// Onboarding over the home screen, once after install (#283).
  @State private var showAbout = !Settings.shared.aboutShown
  /// Where onboarding opens: the welcome after install, the keyboard step from the home screen's Set up.
  @State private var onboardingStart = OnboardingView.Step.welcome
  /// Which build this is: Debugging is for TestFlight, debug and Simulator builds. Known in part at launch (the
  /// receipt's name), in full once StoreKit has answered.
  @State private var build = DebuggingVisibility.buildAtLaunch

  var body: some View {
    HomeTabs(keyboardSeen: keyboardSeen, tryText: $tryText, build: build) {
      onboardingStart = .keyboard
      showAbout = true
    }
    .onChange(of: scenePhase) { _, phase in
      guard phase == .active else { return }
      keyboardSeen = KeyboardSetup.fullAccessSeen()
      dictation.refreshRecommendation()
      dictation.refreshModelStorage()
      history.takeKeyboardDictations()
      dictation.transcribeUnfinished()  // a dictation the keyboard kept but could not finish (#273)
      Task { await notes.webhook?.sendWaiting() }
    }
    .safeAreaInset(edge: .top) {
      if !dictation.cameFromKeyboard, let progress = dictation.progress {
        DictationStatus(progress: progress).font(.footnote)
      }
    }
    .onChange(of: tryText) { keyboardSeen = Settings.shared.keyboardFullAccessSeen }
    .onAppear {
      guard lostFullAccess == nil else { return }
      lostFullAccess = DictationChannel.observe(DictationChannel.keyboardLacksFullAccess) {
        keyboardSeen = KeyboardSetup.fullAccessLost(known: keyboardSeen)
      }
    }
    .task {
      build = await DebuggingVisibility.settle(launch: build, install: DebuggingVisibility.install(of: Bundle.main.bundleURL),
                                               settings: .shared)
    }
    .fullScreenCover(isPresented: $dictation.cameFromKeyboard) { KeyboardHandoffView() }
    .fullScreenCover(isPresented: Binding(get: { notes.showsRecorder && !dictation.cameFromKeyboard }, set: { _ in })) {
      NoteRecorderView()
    }
    // the keyboard's mic opened v2t before it was ever opened: recording comes first, onboarding waits for a later launch
    .fullScreenCover(isPresented: Binding(get: { showAbout && !dictation.cameFromKeyboard && !notes.showsRecorder },
                                          set: { showAbout = $0 })) {
      OnboardingView(start: onboardingStart) {
        Settings.shared.aboutShown = true
        keyboardSeen = Settings.shared.keyboardFullAccessSeen
        showAbout = false
      }
    }
  }
}

extension HomeView {
  /// "0.7.0", for a row's value.
  static var shortVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

  /// The line under About v2t: the version, the build number and which kind of build this is, so a report can say
  /// which build it is about and a phone where Debugging is missing shows what the app made of itself.
  nonisolated static func versionLine(build: DebuggingVisibility.Build, info: [String: Any]? = Bundle.main.infoDictionary) -> String {
    let version = info?["CFBundleShortVersionString"] as? String ?? "?"
    let number = info?["CFBundleVersion"] as? String ?? "?"
    return "v2t \(version) (\(number)), \(build.label)"
  }
}


struct ModelRow: View {
  @EnvironmentObject var dictation: DictationService
  var body: some View {
    if dictation.recommendation.tier == .notSupported { notSupported } else { model }
  }

  /// A13 and A14 devices: no download to offer, only why (the owner's tiers, 2026-11-12).
  private var notSupported: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: "mic.slash").font(.title2).foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 4) {
        Text("Dictation").foregroundStyle(.primary)
        Text(dictation.recommendation.notSupportedMessage).font(.footnote).foregroundStyle(.secondary)
        Text(dictation.recommendation.notSupportedReason).font(.footnote).foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("v2t.model.notSupported")
  }

  private var model: some View {
    HStack(alignment: dictation.engineState == .notDownloaded ? .center : .top, spacing: 12) {
      Image(systemName: icon).font(.title2).foregroundStyle(color)
      VStack(alignment: .leading, spacing: 4) {
        Text("Speech model").foregroundStyle(.primary)
        Text("\(dictation.speech.displayName) · \(dictation.speech.downloadMB) MB, once")
          .font(.footnote).foregroundStyle(.secondary)
        switch dictation.engineState {
        case .downloading(let p):
          ProgressView(value: p) { Text("Downloading \(Int(p * 100))%").font(.footnote) }
        case .loading: Text("Preparing for the Neural Engine…").font(.footnote)
        case .failed(let e):
          Text(e).font(.footnote).foregroundStyle(.red)
          Button("Try again") { Task { await dictation.prepareModel() } }
        case .ready: Text("Ready. Transcription runs on this \(dictation.recommendation.deviceName), offline.").font(.footnote).foregroundStyle(.secondary)
        case .notDownloaded:
          Text("Needed for the mic. Typing works without it.").font(.footnote).foregroundStyle(.secondary)
        }
        if dictation.recommendation.tier == .untested {
          Text(dictation.recommendation.untestedLine).font(.footnote).foregroundStyle(.orange)
            .accessibilityIdentifier("v2t.model.untested")
        }
      }
      // the text takes every point the button leaves, so the row has no gap between them
      .frame(maxWidth: .infinity, alignment: .leading)
      if dictation.engineState == .notDownloaded {
        // a real button at the row's end (a bordered style also keeps the rest of the row from acting as it)
        Button { Task { await dictation.prepareModel() } } label: { Label("Download", systemImage: "arrow.down") }
          .labelStyle(.titleAndIcon).fixedSize()  // never wrapped to "Down-load" in a narrow row
          .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.small)
          .accessibilityLabel("Download, \(dictation.recommendation.downloadMB) MB")
          .accessibilityIdentifier("v2t.model.download")
      }
    }
  }
  var icon: String { dictation.engineState == .ready ? "checkmark.circle.fill" : "3.circle" }
  var color: Color { dictation.engineState == .ready ? .green : .accentColor }
}




/// Which microphone dictation uses: this iPhone's by default, or a connected headset's or AirPods'.
struct MicrophoneRow: View {
  @EnvironmentObject var dictation: DictationService
  var body: some View {
    let choice = Binding(
      get: { dictation.microphoneChoice },
      set: { dictation.chooseMicrophone($0) }
    )
    Picker("Microphone", selection: choice) {
      Text("This \(dictation.recommendation.deviceName)").tag(MicrophoneChoice.iPhone)
      Text("Connected headset").tag(MicrophoneChoice.connected)
    }
    .accessibilityIdentifier("v2t.microphoneChoice")
    .disabled(!dictation.canChangeMicrophone)
    .onAppear { dictation.refreshMicrophoneChoice() }
  }
}

/// The input the session records from, by the name iOS gives it, so a headset or car taking over is obvious.
struct MicrophoneLabel: View {
  let mic: Microphone
  var body: some View {
    // the icon inside the text: as a Label in the switch's row it drew on a line of its own
    Text("\(Image(systemName: "mic.fill")) Recording from \(mic.name)")
      .font(.footnote).foregroundStyle(.secondary)
      .accessibilityLabel("Recording from \(mic.name)")
      .accessibilityIdentifier("v2t.microphone")
  }
}

/// What v2t keeps on the device, with a button to remove each: the speech model, Faster cleanup once any of it is
/// downloaded, and the dictation history.
struct StorageRows: View {
  @EnvironmentObject var dictation: DictationService
  @EnvironmentObject var history: History
  @EnvironmentObject var cleanup: LocalCleanupService
  @State private var confirmModel = false
  @State private var confirmCleanup = false
  @State private var confirmHistory = false

  static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

  var body: some View {
    speechModels
    if cleanup.bytes > 0, !cleanup.phase.isBusy {
      VStack(alignment: .leading, spacing: 4) {
        LabeledContent(Recommendation.localCleanupName, value: cleanup.isReady ? Self.size(cleanup.bytes) : "\(Self.size(cleanup.bytes)), incomplete")
          .accessibilityIdentifier("v2t.storage.cleanup")
        Button("Delete faster cleanup", role: .destructive) { confirmCleanup = true }
          .accessibilityIdentifier("v2t.storage.deleteCleanup")
          .confirmationDialog("Delete faster cleanup?", isPresented: $confirmCleanup, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { cleanup.delete() }
          } message: {
            Text(afterCleanup)
          }
        if case .failed(let why) = cleanup.phase { Text(why).font(.footnote).foregroundStyle(.red) }
      }
    }
    VStack(alignment: .leading, spacing: 4) {
      LabeledContent("Dictations", value: !history.hasFiles ? "None" : "\(history.items.count) · \(Self.size(history.bytes))")
        .accessibilityIdentifier("v2t.storage.history")
      Text("Text, and recordings not transcribed yet.")
        .font(.footnote).foregroundStyle(.secondary)
      Button("Clear History", role: .destructive) { confirmHistory = true }
        .disabled(!history.hasFiles)
        .accessibilityIdentifier("v2t.storage.clearHistory")
        .confirmationDialog("Delete all \(history.items.count) dictations?", isPresented: $confirmHistory, titleVisibility: .visible) {
          Button("Delete all", role: .destructive) { dictation.clearHistory() }
        }
    }
    if let e = dictation.storageError { Text(e).font(.footnote).foregroundStyle(.red) }
  }

  /// The speech models' space: all of it, what each part takes, and Delete for all of it. A model dictation does not
  /// run on has a Delete of its own.
  @ViewBuilder private var speechModels: some View {
    let shown = dictation.modelUsage.parts.filter(Self.isShown), inUse = ModelUsage.Kind.model(dictation.speech)
    let parts = shown.filter { $0.kind == inUse } + shown.filter { $0.kind != inUse }
    let several = parts.filter { if case .model = $0.kind { true } else { false } }.count > 1
    LabeledContent(several ? "Speech models" : "Speech model", value: !dictation.modelOnDevice && !dictation.modelUsage.canFree ? "Not downloaded"
      : dictation.modelOnDevice ? Self.size(dictation.modelBytes) : "\(Self.size(dictation.modelBytes)), incomplete")
      .accessibilityIdentifier("v2t.storage.model")
      .onAppear { dictation.storageShown() }
    ForEach(parts, id: \.kind) { part in
      StoragePartRow(part: part) {
        switch part.kind {
        case .model(let model): dictation.delete(model)
        case .leftover: dictation.deleteLeftovers()
        case .compiled, .shared: break
        }
      }
    }
    VStack(alignment: .leading, spacing: 4) {
      Button(several ? "Delete all speech models" : "Delete speech model", role: .destructive) { confirmModel = true }
        .disabled(!dictation.canDeleteModel)
        .accessibilityIdentifier("v2t.storage.deleteModel")
        .confirmationDialog(several ? "Delete all speech models?" : "Delete the speech model?", isPresented: $confirmModel, titleVisibility: .visible) {
          Button("Delete", role: .destructive) { Task { await dictation.deleteModel() } }
        } message: {
          Text("Dictation stops working until you download it again (\(dictation.recommendation.downloadMB) MB).")
        }
      if dictation.modelBytes > 0, let block = dictation.deleteBlock {
        Text(block.reason).font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("v2t.storage.deleteBlocked")
      }
    }
  }

  /// A few kilobytes that belong to no model get no row.
  static func isShown(_ part: ModelUsage.Part) -> Bool {
    switch part.kind {
    case .model: true
    case .compiled, .leftover, .shared: part.bytes >= 1_000_000
    }
  }

  /// What deleting Faster cleanup changes: nothing but the space while something else, or nothing, tidies.
  private var afterCleanup: String {
    if cleanup.tidy(for: dictation.recommendation) != .faster { return "You can download it again (\(cleanup.model.downloadMB) MB)." }
    return dictation.recommendation.cleanup == .appleIntelligence ? "Apple Intelligence tidies your dictations instead."
      : "Your dictations get no cleanup until you download it again (\(cleanup.model.downloadMB) MB)."
  }
}

/// One part of the speech models' space, with Delete where it can go without stopping dictation.
struct StoragePartRow: View {
  @EnvironmentObject var dictation: DictationService
  let part: ModelUsage.Part
  let delete: () -> Void
  @State private var confirm = false

  var body: some View {
    HStack {
      ModelLabel(title: title, detail: detail)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("v2t.storage.part.\(id)")
      Spacer()
      if canDelete {
        Button("Delete", role: .destructive) { confirm = true }
          .buttonStyle(.borderless).foregroundStyle(.red)
          .accessibilityLabel("Delete \(title)")
          .accessibilityIdentifier("v2t.storage.part.\(id).delete")
          .confirmationDialog("Delete \(title)?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: delete)
          } message: {
            if case .model(let model) = part.kind {
              Text("Dictation doesn't use it. v2t, or another app that shares it, can download it again (\(model.downloadMB) MB).")
            } else {
              Text("Dictation doesn't use them.")
            }
          }
      }
    }
  }

  private var canDelete: Bool {
    switch part.kind {
    case .model(let model): dictation.canDelete(model)
    case .leftover: true
    case .compiled, .shared: false
    }
  }

  private var title: String {
    switch part.kind {
    case .model(let model): model.displayName
    case .compiled: "Ready-to-run copies"
    case .leftover: "Old model files"
    case .shared: "Other apps' models"
    }
  }

  private var detail: String {
    let size = StorageRows.size(part.bytes)
    guard case .model(let model) = part.kind else { return size }
    return model == dictation.speech ? "\(size) · In use" : part.usedByAnotherApp ? "\(size) · Used by another app" : size
  }

  private var id: String {
    switch part.kind {
    case .model(let model): model.rawValue
    case .compiled: "compiled"
    case .leftover: "leftover"
    case .shared: "shared"
    }
  }
}

/// Shown when the keyboard's mic opened v2t: recording has started; the user goes back to keep talking.
struct KeyboardHandoffView: View {
  @EnvironmentObject var dictation: DictationService
  /// The mic opened v2t with no speech model on the device: this screen offers the download instead of recording.
  @State private var neededModel = false
  var body: some View {
    // centred, and scrolling once the largest text sizes make it taller than the screen
    GeometryReader { screen in
      ScrollView {
        Group { if dictation.recommendation.tier == .notSupported { notSupported } else if neededModel { modelNeeded }
          else if let problem = dictation.microphoneProblem { microphoneNeeded(problem) } else { handoff } }
          .frame(maxWidth: .infinity, minHeight: screen.size.height)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
      .onAppear { neededModel = !dictation.canDictate }
      // the model can fail to load after this screen appeared (damaged files): stop telling the user to keep
      // talking, and show Try again instead
      .onChange(of: dictation.engineState) { _, state in
        guard case .failed = state, !neededModel else { return }
        if dictation.state == .listening { dictation.stop() }
        neededModel = true
      }
  }

  /// The keyboard's mic on a device whose tier is not supported yet: the same words as the app's model row.
  private var notSupported: some View {
    VStack(spacing: 24) {
      Spacer()
      Image(systemName: "mic.slash").font(.system(size: 64)).foregroundStyle(.secondary)
      Text(dictation.recommendation.notSupportedMessage).font(.title2.bold())
        .multilineTextAlignment(.center).padding(.horizontal, 32)
      Text(dictation.recommendation.notSupportedReason)
        .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 32)
      Spacer()
      Button("Close") { dictation.cameFromKeyboard = false }.padding(.bottom, 32)
    }
    .accessibilityIdentifier("v2t.handoff.notSupported")
  }

  private var modelNeeded: some View {
    VStack(spacing: 24) {
      Spacer()
      Image(systemName: dictation.engineState == .ready ? "checkmark.circle.fill" : "arrow.down.circle")
        .font(.system(size: 64)).foregroundStyle(dictation.engineState == .ready ? .green : .accentColor)
      Text(dictation.engineState == .ready ? "Speech model ready"
           : !dictation.modelOnDevice ? "Download the speech model"
           : dictation.engineState == .loading ? "Preparing the speech model" : "The speech model didn't load").font(.largeTitle.bold())
        .multilineTextAlignment(.center)
      Text(dictation.engineState == .ready
        ? "Go back to your app and dictate again."
        : dictation.modelOnDevice && dictation.engineState == .loading
          ? "The first time, v2t prepares the speech model for this \(dictation.recommendation.deviceName). Stay in v2t until it's ready."
          : "v2t turns speech into text on this \(dictation.recommendation.deviceName), so the keyboard's mic needs the speech model first.")
        .multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 32)
      if dictation.engineState != .ready { ModelRow().padding(.horizontal, 32) }
      Spacer()
      Button("Close") { dictation.cameFromKeyboard = false }.padding(.bottom, 32)
    }
    .accessibilityIdentifier("v2t.handoff.modelNeeded")
  }

  /// Dictation could not start, or waits on iOS's alert: why, and what to do about it.
  private func microphoneNeeded(_ problem: DictationService.MicrophoneProblem) -> some View {
    let (title, detail) = switch problem {
    case .asking: ("Allow the microphone", "v2t needs it to hear you. Audio never leaves this \(dictation.recommendation.deviceName).")
    case .denied: ("The microphone is off", "Open Settings and turn on Microphone for v2t. Then go back to your app and dictate again.")
    case .failed: ("The microphone didn't start", "A call or another app may be using it. End that, then try again.")
    }
    return VStack(spacing: 24) {
      Spacer()
      Image(systemName: problem == .asking ? "mic" : "mic.slash").font(.system(size: 64)).foregroundStyle(.secondary)
      Text(title).font(.largeTitle.bold()).multilineTextAlignment(.center)
      Text(detail).multilineTextAlignment(.center).foregroundStyle(.secondary).padding(.horizontal, 32)
      switch problem {
      case .asking: EmptyView()
      case .denied: OpenSettingsButton().buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
      case .failed:
        Button("Try again") { dictation.handleKeyboardLaunch() }
          .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
      }
      Spacer()
      Button("Close") { dictation.cameFromKeyboard = false }.padding(.bottom, 32)
    }
    .accessibilityIdentifier("v2t.handoff.microphoneNeeded")
  }

  private var handoff: some View {
    VStack(spacing: 24) {
      Spacer()
      Image(systemName: dictation.state == .listening ? "waveform" : "mic.fill")
        .font(.system(size: 64)).foregroundStyle(.red).symbolEffect(.variableColor, isActive: dictation.state == .listening)
      if let progress = dictation.progress {
        DictationStatus(progress: progress).font(.title2.bold()).multilineTextAlignment(.center)
      } else {
        Text(dictation.state == .listening ? "Listening" : dictation.state == .cleaningUp ? "Cleaning up…" : "Mic is ready")
          .font(.largeTitle.bold())
      }
      if let mic = dictation.microphone { MicrophoneLabel(mic: mic) }
      // three short lines rather than one paragraph, and ◀ held to its words, so no line starts or ends on it
      VStack(spacing: 10) {
        Text(dictation.state == .listening ? "Go back to your app and keep talking." : "Go back to your app.")
          .font(.title3.weight(.medium))
        Group {
          Text("Tap\u{00A0}◀\u{00A0}at the top left, or swipe right along the bottom edge.")
          if dictation.state == .listening {
            Text("Then tap ✓ on the v2t keyboard.").accessibilityLabel("Then tap Done on the v2t keyboard.")
          } else {
            Text("The keyboard now records without coming here.")
          }
        }
        .foregroundStyle(.secondary)
      }
      .multilineTextAlignment(.center).padding(.horizontal, 32)
      Image(systemName: "arrow.right").font(.title).foregroundStyle(.secondary)
      Spacer()
      Button(dictation.state == .listening ? "Stop and stay here" : "Close") {
        if dictation.state == .listening { dictation.stop() }
        dictation.cameFromKeyboard = false
      }
      .padding(.bottom, 32)
    }
    // no session (it timed out or was turned off): the screen's "keyboard records in place" does not hold, so close
    // it, also when it opens that way. Not when the model or the microphone is what is missing: then this cover
    // switches to the screen that says so instead.
    .onChange(of: dictation.state, initial: true) { _, state in
      if state == .needsApp, dictation.canDictate, dictation.microphoneProblem == nil { dictation.cameFromKeyboard = false }
    }
  }
}

/// How long the mic stays ready after the last dictation, under the switch it applies to.
struct WarmLengthRow: View {
  @EnvironmentObject var dictation: DictationService
  @State private var warm = Settings.shared.warmMinutes
  var body: some View {
    Picker("Keep the mic ready for", selection: $warm) {
      Text("Stop after each recording").tag(-1)
      Text("5 minutes").tag(5)
      Text("15 minutes").tag(15)
      Text("1 hour").tag(60)
      Text("Until I turn it off").tag(0)
    }
    .onChange(of: warm) {
      Settings.shared.warmMinutes = warm
      dictation.applyWarmSetting()  // a session already on takes the new length from now
    }
  }
}


/// The opt-in keyboard debug log (#162): the switch, when it turns itself off, Export and Clear log, then the typing
/// exercise. Settings › Developer, shown only where `DebuggingVisibility` says.
struct KeyboardLogSection: View {
  @State private var until = KeyboardLogSection.activeUntil
  @State private var keptOn = Settings.shared.keyboardDebugLogKeptOn
  @State private var size = 0
  private let dir = KeyboardLogStore.groupDirectory

  static var activeUntil: Date? { Settings.shared.keyboardDebugLogUntil.flatMap { $0 > Date() ? $0 : nil } }

  private func setUntil(_ u: Date?) {
    Settings.shared.keyboardDebugLogUntil = u
    Settings.shared.keyboardDebugLogByTimingRun = false
    until = u
  }

  var body: some View {
    Section {
      Toggle("Keyboard debug log", isOn: Binding(get: { until != nil }, set: { on in
        setUntil(on ? KeyboardLogStore.deadline(keptOn: keptOn) : nil)
      }))
      .accessibilityIdentifier("settings.debugLog")
      // #281: no 24-hour limit, so every glitch is in the log when it is shared; remembered for the next time
      Toggle("Keep it on", isOn: Binding(get: { keptOn }, set: { on in
        keptOn = on
        Settings.shared.keyboardDebugLogKeptOn = on
        if until != nil { setUntil(KeyboardLogStore.deadline(keptOn: on)) }
      }))
      .accessibilityIdentifier("settings.debugLogKeptOn")
      if let until {
        Text(KeyboardLogStore.isKeptOn(until)
             ? "On until you turn it off, keeping the newest 8 MB. A red dot in the keyboard's suggestion bar shows it is recording."
             : "On until \(until.formatted(date: .abbreviated, time: .shortened)). A red dot in the keyboard's suggestion bar shows it is recording.")
          .font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("settings.debugLogUntil")
        if Settings.shared.keyboardFullAccessSeen == nil {
          Text("The keyboard records only with Full Access: without it, iOS keeps this switch from the keyboard.").font(.footnote)
        }
      }
      LabeledContent("Log", value: size == 0 ? "Empty" : ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        .accessibilityIdentifier("settings.debugLogSize")
      ShareLink(item: KeyboardLogExport(), preview: SharePreview("v2t keyboard log")) {
        Label("Export", systemImage: "square.and.arrow.up")
      }
      .disabled(size == 0)
      .accessibilityIdentifier("settings.debugLogExport")
      Button("Clear log", role: .destructive) {
        if let dir { KeyboardLogStore.clear(in: dir) }
        KeyboardLogStore.removeFetchCopy()
        ExportFiles.remove(KeyboardLogExport.prefix)
        size = 0
      }
      .disabled(size == 0)
      .accessibilityIdentifier("settings.debugLogClear")
      NavigationLink("Typing exercise") { TypingExerciseView() }
        .accessibilityIdentifier("settings.typingExercise")
    } header: {
      Text("Debugging")
    } footer: {
      Text("Records what you type with the v2t keyboard to a file on this \(UIDevice.current.model), never in password, one-time-code or card fields. Off after 24 hours unless Keep it on is set.")
    }
    .onAppear {
      until = Self.activeUntil
      keptOn = Settings.shared.keyboardDebugLogKeptOn
      size = dir.map(KeyboardDebugLog.size(in:)) ?? 0
    }
  }
}

/// The log's two files joined into one, oldest events first, for the share sheet.
struct KeyboardLogExport: Transferable {
  static let prefix = "v2t-keyboard-log-"

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(exportedContentType: .plainText) { _ in
      guard let dir = KeyboardLogStore.groupDirectory else { throw CocoaError(.fileNoSuchFile) }
      return SentTransferredFile(try write(KeyboardDebugLog.merged(in: dir), to: FileManager.default.temporaryDirectory))
    }
  }

  static func write(_ log: Data, to directory: URL, now: Date = Date()) throws -> URL {
    ExportFiles.remove(prefix, in: directory)
    let stamp = now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
    let url = directory.appending(path: "\(prefix)\(stamp).jsonl")
    try log.write(to: url, options: [.atomic, .completeFileProtection])
    return url
  }
}
