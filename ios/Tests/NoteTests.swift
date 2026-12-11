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
    #expect(dictation.history.items.isEmpty)
    #expect(fixture.defaults.string(forKey: DictationChannel.resultKey) == nil)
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
}
