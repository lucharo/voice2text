@preconcurrency import ActivityKit
import AVFAudio
import Observation
import UIKit
import V2TSpeech

@MainActor @Observable final class NoteCapture {
  enum Error: LocalizedError, Equatable {
    case busy, unfinished, modelUnavailable, microphonePermission, microphoneUnavailable, liveActivitiesDisabled, liveActivityUnavailable, saveFailed

    var errorDescription: String? {
      switch self {
      case .busy: "Finish the current dictation first."
      case .unfinished: "Open Notes to finish saving your last recording."
      case .modelUnavailable: "Prepare the speech model in v2t before recording a note."
      case .microphonePermission: "Open Notes and tap the microphone to allow access. If you denied it, turn it on in iOS Settings."
      case .microphoneUnavailable: "Couldn't start the microphone. Open v2t and try again."
      case .liveActivitiesDisabled: "Turn on Live Activities for v2t in Settings to record with the Action button."
      case .liveActivityUnavailable: "Couldn't start the recording indicator. Open v2t and try again."
      case .saveFailed: "Couldn't transcribe and save this note."
      }
    }
  }

  private struct Recording {
    let id: UUID
    let date: Date
    let language: String
    let live: LiveTranscription
    let activity: Activity<NoteRecordingAttributes>?
  }

  /// Keeps the latest take in memory if the phone couldn't write its recovery file, and keeps decoded text
  /// after a failed save so a retry in this process doesn't have to run the model again.
  private struct Unfinished {
    let id: UUID
    let date: Date
    let language: String
    var samples: [Float]
    let sound: NoteSound
    var text: String?
  }

  /// What the recording screen shows: when the note began and, once it has stopped, how long it is.
  struct Take {
    let began: Date
    var length: TimeInterval?
  }

  let store: NoteStore
  let webhook: NoteWebhook?
  private let dictation: DictationService
  private var recording: Recording?
  private var unfinished: Unfinished?
  private var watchActivity: Task<Void, Never>?
  private var starting = false
  private(set) var saving = false
  private(set) var message: String?
  /// The microphone's level since the note began, 0...1, ten a second, so the screen can show the whole take however
  /// late v2t is opened on it.
  private(set) var levels: [Float] = []
  /// When the last of `levels` came in.
  private(set) var newestLevel = Date.distantPast
  static let levelInterval: TimeInterval = 0.1
  @ObservationIgnored private var meter: Timer?
  /// Kept while the recording screen closes.
  private(set) var take: Take?
  /// From the note's start until it is saved, cancelled or couldn't be saved.
  private(set) var showsRecorder = false
  var showNotes = false
  var startedAt: Date? { recording?.date }
  var hasUnfinishedNote: Bool { unfinished != nil || store.pendingRecording() != nil }

  init(dictation: DictationService, store: NoteStore = NoteStore(), webhook: NoteWebhook? = nil) {
    self.dictation = dictation
    self.webhook = webhook
    self.store = store
  }

  /// The Notes button can ask for mic permission. A background shortcut can only use permission already granted.
  func startInApp() async {
    guard !starting, !saving, recording == nil else { return }
    starting = true
    defer { starting = false }
    do {
      guard dictation.canDictate else { throw Error.modelUnavailable }
      guard await AVAudioApplication.requestRecordPermission() else { throw Error.microphonePermission }
      try await start(requireActivity: false)
    } catch { message = error.localizedDescription }
  }

  enum ToggleResult { case recording, saved, noSpeech }

  func toggleFromShortcut() async throws -> ToggleResult {
    if let recording { return try await stop(id: recording.id) ? .saved : .noSpeech }
    guard !starting, !saving else { throw Error.busy }
    guard AVAudioApplication.shared.recordPermission == .granted else { throw Error.microphonePermission }
    starting = true
    defer { starting = false }
    try await start(requireActivity: true)
    Settings.shared.noteShortcutRan = .now  // set up, so the empty Notes page stops saying how (#365)
    return .recording
  }

  func start(requireActivity: Bool) async throws {
    guard recording == nil, !saving else { throw Error.busy }
    store.load()
    guard !hasUnfinishedNote else { throw Error.unfinished }
    guard store.readError == nil else { throw Error.saveFailed }
    guard dictation.canDictate else { throw Error.modelUnavailable }
    // A terminated process can leave a Live Activity behind. End it before opening the microphone again.
    for stale in Activity<NoteRecordingAttributes>.activities {
      await stale.end(nil, dismissalPolicy: .immediate)
    }
    let id = UUID(), date = Date()
    var activity: Activity<NoteRecordingAttributes>?
    let activitiesEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
    if requireActivity, !activitiesEnabled { throw Error.liveActivitiesDisabled }
    if activitiesEnabled {
      activity = try? Activity.request(
        attributes: NoteRecordingAttributes(recordingID: id.uuidString, startedAt: date),
        content: ActivityContent(state: .init(saving: false), staleDate: nil))
    }
    if requireActivity, activity == nil { throw Error.liveActivityUnavailable }
    let live: LiveTranscription
    let language = Settings.shared.speechLanguage
    do {
      live = try dictation.beginNote(language: language) { [weak self] in
        Task { await self?.stopInApp() }
      }
    } catch {
      await activity?.end(nil, dismissalPolicy: .immediate)
      throw error
    }
    recording = Recording(id: id, date: date, language: language, live: live, activity: activity)
    message = nil
    levels = []
    take = Take(began: date)
    showsRecorder = true
    meter = Timer.scheduledTimer(withTimeInterval: Self.levelInterval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.levels.append(self.dictation.noteLevel)
        self.newestLevel = .now
      }
    }
    if let activity {
      watchActivity = Task { [weak self] in
        for await state in activity.activityStateUpdates where state == .dismissed || state == .ended {
          guard !Task.isCancelled else { return }
          _ = try? await self?.stop(id: id)
          return
        }
      }
    }
    Task { _ = await dictation.noteModelIsReady() }
  }

  func stopInApp() async {
    guard let recording else { return }
    do { _ = try await stop(id: recording.id) }
    catch { message = error.localizedDescription }
  }

  func retryUnfinishedNote() async {
    guard !saving, !starting, recording == nil else { return }
    store.load()
    if unfinished == nil, let pending = store.pendingRecording(), let name = pending.audio,
       let samples = store.readRecording(name) {
      unfinished = Unfinished(id: pending.id, date: pending.date, language: pending.language, samples: samples,
                              sound: NoteSound(samples: samples))
    }
    guard let take = unfinished else { message = Error.saveFailed.localizedDescription; return }
    saving = true
    defer { saving = false }
    do {
      if take.text == nil {
        try dictation.reserveNoteModel()
        defer { dictation.releaseNoteModel() }
        let raw = try await dictation.transcribeNoteRecording(Self.padded(take.samples), language: take.language)
        setUnfinishedText(raw)
      }
      _ = try saveUnfinishedNote()
    } catch { message = error.localizedDescription }
  }

  /// Stops and keeps nothing: no audio, no text.
  func discard() async {
    guard let current = recording else { return }
    let observer = endRecording()
    showsRecorder = false
    current.live.stopFeeding()
    current.live.abandon()
    _ = dictation.endNoteAudio()
    dictation.releaseNoteModel()
    await current.activity?.end(nil, dismissalPolicy: .immediate)
    observer?.cancel()
  }

  /// Returns the task watching the Live Activity rather than cancelling it: its own dismissal may be what stops the note.
  private func endRecording() -> Task<Void, Never>? {
    recording = nil
    meter?.invalidate()
    meter = nil
    defer { watchActivity = nil }
    return watchActivity
  }

  /// Leaves the recording screen while the note goes on saving; the list says so.
  func closeRecorder() {
    guard saving else { return }
    showsRecorder = false
  }

  /// What it said has been seen. A note still to be saved keeps its reason.
  func clearMessage() {
    if !hasUnfinishedNote { message = nil }
  }

  func delete(_ id: VoiceNote.ID) throws {
    try store.delete(id)
    webhook?.forget(id)
  }

  /// Checks the ID so a late press on a previous Live Activity can't stop a new note.
  @discardableResult
  func stop(id: UUID) async throws -> Bool {
    guard let current = recording, current.id == id else { return false }
    saving = true
    take?.length = Date().timeIntervalSince(current.date)
    let observer = endRecording()
    var backgroundTask = UIBackgroundTaskIdentifier.invalid
    var expired = false
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save voice note") {
      expired = true
      if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid }
    }
    defer {
      observer?.cancel()
      current.live.abandon()
      dictation.releaseNoteModel()
      saving = false
      showsRecorder = false
      if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
    }
    let stoppedAt = ContinuousClock.now
    current.live.stopFeeding()
    let captured = dictation.endNoteAudio()
    if captured.count > DictationService.minimumSamples {
      unfinished = Unfinished(id: id, date: current.date, language: current.language, samples: captured,
                              sound: NoteSound(samples: captured))
      // If storage is full, keep the take in memory and still attempt to save the smaller transcript.
      try? store.keepRecording(captured, id: id, date: current.date, language: current.language)
    }
    await current.activity?.update(ActivityContent(state: .init(saving: true), staleDate: nil))
    do {
      if let take = unfinished {
        guard await dictation.noteModelIsReady() else { throw Error.modelUnavailable }
        let raw = try await current.live.finish(Self.padded(take.samples), stoppedAt: stoppedAt).text
        setUnfinishedText(raw)
      }
      guard !expired else { throw Error.saveFailed }
      let saved = try saveUnfinishedNote()
      await current.activity?.end(nil, dismissalPolicy: .immediate)
      return saved
    } catch {
      message = Error.saveFailed.localizedDescription
      await current.activity?.end(nil, dismissalPolicy: .immediate)
      throw Error.saveFailed
    }
  }

  /// Silence after a take too short for the model. The take itself is kept as it was, for its length and shape.
  private static func padded(_ samples: [Float]) -> [Float] {
    samples + [Float](repeating: 0, count: max(0, SpeechEngine.minimumInputSamples - samples.count))
  }

  private func setUnfinishedText(_ raw: String) {
    unfinished?.text = dictation.applyNoteDictionary(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    unfinished?.samples = []
  }

  private func saveUnfinishedNote() throws -> Bool {
    guard let take = unfinished, let text = take.text else { message = "No speech detected."; return false }
    if !text.isEmpty {
      let note = VoiceNote(id: take.id, date: take.date, text: text, sending: webhook?.isSending == true ? .waiting : nil,
                           sound: take.sound)
      try store.save(note)
      if note.sending == .waiting { webhook?.send(note) }
    }
    store.removeRecording(take.id)
    unfinished = nil
    message = text.isEmpty ? "No speech detected." : nil  // a saved note says so by being in the list
    return !text.isEmpty
  }
}
