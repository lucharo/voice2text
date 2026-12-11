@preconcurrency import ActivityKit
import AVFAudio
import Observation
import UIKit

@MainActor @Observable final class NoteCapture {
  enum Error: LocalizedError, Equatable {
    case busy, modelUnavailable, microphonePermission, microphoneUnavailable, liveActivitiesDisabled, liveActivityUnavailable, saveFailed

    var errorDescription: String? {
      switch self {
      case .busy: "Finish the current dictation first."
      case .modelUnavailable: "Prepare the speech model in v2t before recording a note."
      case .microphonePermission: "Allow microphone access for v2t in Settings to record a note."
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
    let live: LiveTranscription
    let activity: Activity<NoteRecordingAttributes>?
  }

  let store: NoteStore
  private let dictation: DictationService
  private var recording: Recording?
  private var watchActivity: Task<Void, Never>?
  private var starting = false
  private(set) var saving = false
  private(set) var message: String?
  var showNotes = false
  var startedAt: Date? { recording?.date }

  init(dictation: DictationService, store: NoteStore = NoteStore()) {
    self.dictation = dictation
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
    return .recording
  }

  func start(requireActivity: Bool) async throws {
    guard recording == nil, !saving else { throw Error.busy }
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
    do {
      live = try dictation.beginNote(language: Settings.shared.speechLanguage) { [weak self] in
        Task { await self?.stopInApp() }
      }
    } catch {
      await activity?.end(nil, dismissalPolicy: .immediate)
      throw error
    }
    recording = Recording(id: id, date: date, live: live, activity: activity)
    message = nil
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

  /// Checks the ID so a late press on a previous Live Activity can't stop a new note.
  @discardableResult
  func stop(id: UUID) async throws -> Bool {
    guard let current = recording, current.id == id else { return false }
    recording = nil
    saving = true
    // Don't cancel the task that called Stop from the activity's own dismissal observer.
    let observer = watchActivity
    watchActivity = nil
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
      if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
    }
    let stoppedAt = ContinuousClock.now
    current.live.stopFeeding()
    let samples = dictation.endNoteAudio()
    await current.activity?.update(ActivityContent(state: .init(saving: true), staleDate: nil))
    do {
      var text = ""
      if samples.count > DictationService.minimumSamples {
        guard await dictation.noteModelIsReady() else { throw Error.modelUnavailable }
        let raw = try await current.live.finish(samples, stoppedAt: stoppedAt).text
        text = dictation.applyNoteDictionary(raw).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      guard !expired else { throw Error.saveFailed }
      if !text.isEmpty { try store.save(VoiceNote(id: id, date: current.date, text: text)) }
      message = text.isEmpty ? "No speech detected." : "Note saved."
      await current.activity?.end(nil, dismissalPolicy: .immediate)
      return !text.isEmpty
    } catch {
      message = Error.saveFailed.localizedDescription
      await current.activity?.end(nil, dismissalPolicy: .immediate)
      throw Error.saveFailed
    }
  }
}
