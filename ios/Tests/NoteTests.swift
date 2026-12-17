import Foundation
import Testing
@testable import V2T

@MainActor struct NoteTests {
  @Test func stoppingKeepsNoteAcrossLaunchWithoutPostingAKeystroke() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let speech = StubSpeech()
    let recorder = StoppedAudio()
    let dictation = try fixture.service(speech, loadedBefore: true, recorder: recorder)
    let folder = fixture.dir.appending(path: "Voice Notes")
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: folder))

    try await capture.start(requireActivity: false)
    #expect(recorder.running)
    let staleSave = try await capture.stop(id: UUID())
    #expect(!staleSave)
    #expect(recorder.running)
    await capture.stopInApp()

    let reopened = NoteStore(directory: folder)
    reopened.load()
    let note = try #require(reopened.notes.first)
    #expect(reopened.notes.count == 1)
    let chunks = await speech.decodes
    #expect(chunks.count > 1)
    #expect(note.text == chunks.map { "<\($0)>" }.joined(separator: " "))
    #expect(!recorder.running)
    #expect(note.sound?.length == 39.5)
    #expect(capture.message == nil)
    #expect(dictation.history.items.isEmpty)
    #expect(fixture.defaults.string(forKey: DictationChannel.resultKey) == nil)
  }

  @Test func cancellingKeepsNothingAndTheNextNoteCanStart() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let recorder = StoppedAudio()
    let dictation = try fixture.service(StubSpeech(), loadedBefore: true, recorder: recorder)
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: fixture.dir.appending(path: "notes")))
    try await capture.start(requireActivity: false)
    await capture.discard()
    #expect(!recorder.running)
    #expect(capture.startedAt == nil)
    #expect(!capture.showsRecorder)
    #expect(capture.store.notes.isEmpty)
    #expect(!capture.hasUnfinishedNote)

    try await capture.start(requireActivity: false)
    await capture.stopInApp()
    #expect(capture.store.notes.count == 1)
  }

  @Test func theLevelsGrowWhileRecordingAndStopWithIt() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let dictation = try fixture.service(StubSpeech(), loadedBefore: true, recorder: StoppedAudio())
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: fixture.dir.appending(path: "notes")))
    try await capture.start(requireActivity: false)
    for _ in 0..<40 where capture.levels.count < 3 { try await Task.sleep(for: .milliseconds(50)) }
    #expect(capture.levels.count >= 3)
    await capture.stopInApp()
    let count = capture.levels.count
    try await Task.sleep(for: .milliseconds(300))
    #expect(capture.levels.count == count)
  }

  @Test func theRecordingScreenIsUpFromTheStartUntilTheNoteIsSaved() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let dictation = try fixture.service(StubSpeech(), loadedBefore: true, recorder: StoppedAudio())
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: fixture.dir.appending(path: "notes")))
    #expect(!capture.showsRecorder)
    try await capture.start(requireActivity: false)
    #expect(capture.showsRecorder)
    #expect(capture.take?.length == nil)
    capture.closeRecorder()  // only a note being saved can be left to it
    #expect(capture.showsRecorder)
    await capture.stopInApp()
    #expect(!capture.showsRecorder)
    #expect(capture.take?.length != nil)  // for the screen while it closes
  }

  @Test func aNoteClosesTheScreenLeftByTheKeyboardsDictation() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let dictation = try fixture.service(StubSpeech(), loadedBefore: true, recorder: StoppedAudio())
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: fixture.dir.appending(path: "notes")))
    dictation.cameFromKeyboard = true
    try await capture.start(requireActivity: false)
    #expect(capture.showsRecorder)
    #expect(!dictation.cameFromKeyboard)
    await capture.stopInApp()
  }

  @Test func aNoteThatCouldNotBeSavedClosesTheScreenAndKeepsItsReason() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let dictation = try fixture.service(StubSpeech(), loadedBefore: true)
    let folder = fixture.dir.appending(path: "Voice Notes")
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: folder))
    try await capture.start(requireActivity: false)
    try FileManager.default.createDirectory(at: folder.appending(path: "notes.json"), withIntermediateDirectories: true)
    await capture.stopInApp()
    #expect(!capture.showsRecorder)
    capture.clearMessage()
    #expect(capture.message == NoteCapture.Error.saveFailed.localizedDescription)
  }

  @Test func aShapeKeepsItsLoudPartInFewerBarsAndASilentRoomStaysFlat() {
    let half = [Float](repeating: 0, count: 50) + [Float](repeating: 0.5, count: 50)
    #expect(NoteSound.condensed(half, to: 10) == [0, 0, 0, 0, 0, 1, 1, 1, 1, 1])
    #expect(NoteSound.condensed([0.4, 0.4], to: 6) == [1, 1, 1, 1, 1, 1])  // a take shorter than the bars
    #expect(NoteSound.condensed([0.02, 0.02], to: 2).allSatisfy { $0 < 0.11 })
    #expect(NoteSound.condensed([], to: 3) == [0, 0, 0])
  }

  @Test func aLengthReadsAsAClock() {
    #expect(NoteSound.clock(0.9) == "0:00")
    #expect(NoteSound.clock(42.7) == "0:42")
    #expect(NoteSound.clock(64) == "1:04")
    #expect(NoteSound.clock(3725) == "1:02:05")
  }

  @Test func aRecordingsShapeIsLoudWhereItWasLoud() {
    let quiet = [Float](repeating: 0, count: 16_000), loud = [Float](repeating: 0.5, count: 16_000)
    let sound = NoteSound(samples: quiet + loud)
    #expect(sound.length == 2)
    #expect(sound.levels.count == NoteSound.bars)
    #expect(sound.levels.prefix(23).allSatisfy { $0 == 0 })
    #expect(sound.levels.suffix(24).allSatisfy { $0 == 100 })
  }

  @Test func preservesAnUnreadableStore() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "note-tests-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "notes.json")
    let unreadable = Data("unreadable".utf8)
    try unreadable.write(to: file)

    let store = NoteStore(directory: folder)
    #expect(throws: (any Error).self) {
      try store.save(VoiceNote(id: UUID(), date: .now, text: "A new note"))
    }
    #expect(try Data(contentsOf: file) == unreadable)
  }

  @Test func retriesARecordingAfterSavingFailsAndTheAppReopens() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let speech = StubSpeech()
    let dictation = try fixture.service(speech, loadedBefore: true)
    let folder = fixture.dir.appending(path: "Voice Notes")
    let noteFile = folder.appending(path: "notes.json")
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: folder))
    try await capture.start(requireActivity: false)
    // Block the notes file's atomic write, without blocking the sibling recovery directory.
    try FileManager.default.createDirectory(at: noteFile, withIntermediateDirectories: true)
    await capture.stopInApp()
    #expect(capture.store.notes.isEmpty)
    let pending = try #require(capture.store.pendingRecording())

    try FileManager.default.removeItem(at: noteFile)
    let reopened = NoteCapture(dictation: dictation, store: NoteStore(directory: folder))
    await reopened.retryUnfinishedNote()
    #expect(reopened.store.notes.map(\.id) == [pending.id])
    #expect(reopened.store.notes.first?.text.isEmpty == false)
    #expect(!reopened.hasUnfinishedNote)
    #expect(dictation.history.items.isEmpty)
  }

  @Test func aVeryShortNoteStillReachesTheModelsMinimumAudioLength() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let speech = StubSpeech()
    let audio = StoppedAudio(samples: [Float](repeating: 0.1, count: 4_100))
    let dictation = try fixture.service(speech, loadedBefore: true, recorder: audio)
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: fixture.dir.appending(path: "notes")))
    try await capture.start(requireActivity: false)
    await capture.stopInApp()

    #expect(await speech.decodes == [4_800])
    #expect(capture.store.notes.map(\.text) == ["<4800>"])
    #expect(!capture.hasUnfinishedNote)
  }

  @Test func aVeryShortNoteKeepsItsLengthThroughARetry() async throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let speech = StubSpeech()
    let dictation = try fixture.service(speech, loadedBefore: true, recorder: StoppedAudio(samples: [Float](repeating: 0.1, count: 4_100)))
    let folder = fixture.dir.appending(path: "Voice Notes"), noteFile = folder.appending(path: "notes.json")
    let capture = NoteCapture(dictation: dictation, store: NoteStore(directory: folder))
    try await capture.start(requireActivity: false)
    try FileManager.default.createDirectory(at: noteFile, withIntermediateDirectories: true)
    await capture.stopInApp()
    try FileManager.default.removeItem(at: noteFile)

    let reopened = NoteCapture(dictation: dictation, store: NoteStore(directory: folder))
    await reopened.retryUnfinishedNote()
    #expect(await speech.decodes.last == 4_800)
    #expect(reopened.store.notes.first?.sound?.length == 4_100.0 / 16_000)
  }

  @Test func aMicrophoneChangeCannotInterruptANoteInAWarmSession() throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let dictation = try fixture.service(StubSpeech(), loadedBefore: true, recorder: SpyAudio())
    dictation.warmUp()
    var interrupted = false
    let live = try dictation.beginNote(language: "en") { interrupted = true }
    defer { live.abandon(); _ = dictation.endNoteAudio(); dictation.releaseNoteModel() }

    #expect(!dictation.canChangeMicrophone)
    dictation.applyMicrophoneChoice()
    #expect(!interrupted)
  }

  @Test func recoveryKeepsTheOriginalRecordingDate() throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let store = NoteStore(directory: fixture.dir.appending(path: "notes"))
    let started = Date(timeIntervalSince1970: 1_700_000_000)
    try store.keepRecording([0.25], id: UUID(), date: started, language: "en")
    #expect(store.pendingRecording()?.date == started)
  }

  @Test func savedNotesStayEligibleForDeviceBackupWhileUnfinishedAudioIsExcluded() throws {
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let folder = fixture.dir.appending(path: "notes")
    let store = NoteStore(directory: folder)
    try store.save(VoiceNote(id: UUID(), date: .now, text: "Remember the milk"))
    try store.keepRecording([0.25], id: UUID(), date: .now, language: "en")

    let notesValues = try folder.appending(path: "notes.json").resourceValues(forKeys: [.isExcludedFromBackupKey])
    let folderValues = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
    let pendingValues = try folder.appending(path: "Unfinished").resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(notesValues.isExcludedFromBackup != true)
    #expect(folderValues.isExcludedFromBackup != true)
    #expect(pendingValues.isExcludedFromBackup == true)
  }
}
