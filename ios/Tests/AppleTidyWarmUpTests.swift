import Foundation
import Testing
import V2TCleanup
import os
@testable import V2T

/// Apple's model, standing in: every session made, what it was asked to load ahead and what it was asked. It answers
/// with the dictation as it was sent.
final class FakeApple: Sendable {
  final class Session: AppleSession {
    let instructions: String
    private let seen = OSAllocatedUnfairLock<(ahead: [String], asked: [String])>(initialState: ([], []))
    init(_ instructions: String) { self.instructions = instructions }
    var ahead: [String] { seen.withLock { $0.ahead } }
    var asked: [String] { seen.withLock { $0.asked } }
    func prewarm(_ prefix: String) { seen.withLock { $0.ahead.append(prefix) } }
    func respond(to prompt: String, maximumTokens: Int) async throws -> String {
      seen.withLock { $0.asked.append(prompt) }
      return prompt.components(separatedBy: "\"\"\"")[1].trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  private let state: OSAllocatedUnfairLock<(sessions: [Session], refusals: Int)>
  /// The first `refusals` sessions cannot be made, as when Apple Intelligence is not available yet.
  init(refusals: Int = 0) { state = .init(initialState: ([], refusals)) }
  var sessions: [Session] { state.withLock { $0.sessions } }

  func cleaner(_ kind: Recommendation.Cleanup = .appleIntelligence) -> Cleaner {
    Cleaner(kind: kind) { [state] instructions in
      state.withLock { s in
        if s.refusals > 0 { s.refusals -= 1; return nil }
        s.sessions.append(Session(instructions))
        return s.sessions.last
      }
    }
  }

  /// The first session once it has loaded ahead, or nil after ten seconds.
  func warmed() async throws -> Session? {
    let deadline = Date().addingTimeInterval(10)
    while Date() < deadline {
      if let s = sessions.first, !s.ahead.isEmpty { return s }
      try await Task.sleep(for: .milliseconds(10))
    }
    return nil
  }
}

/// Apple's model is loaded when a dictation begins, so tidying after Done does not wait for it; a warm-up that fails or
/// no longer fits changes nothing.
@MainActor struct AppleTidyWarmUpTests {
  let heard = "so we ship the release on Monday"

  @Test func theFirstRequestUsesTheSessionMadeReady() async {
    let apple = FakeApple(), cleaner = apple.cleaner()
    await cleaner.prewarm(terms: ["Kubernetes"])?.value
    let out = await cleaner.cleanReporting(heard, terms: ["Kubernetes"])
    #expect(out.text == heard)
    #expect(out.answered)
    #expect(apple.sessions.map(\.asked) == [[CleanupPrompt.appleFrame(heard)]])
    #expect(apple.sessions.map(\.ahead) == [[CleanupPrompt.appleFrameStart]])
    #expect(apple.sessions.first?.instructions == CleanupPrompt.messages(for: heard, mode: .casual, vocabulary: ["Kubernetes"])[0].content)
    #expect(CleanupPrompt.appleFrame(heard).hasPrefix(CleanupPrompt.appleFrameStart))
  }

  @Test func aDictionaryChangedMeanwhileGetsASessionWithTheNewWords() async {
    let apple = FakeApple(), cleaner = apple.cleaner()
    await cleaner.prewarm(terms: [])?.value
    let out = await cleaner.cleanReporting(heard, terms: ["Kubernetes"])
    #expect(out.answered)
    #expect(apple.sessions.map(\.asked) == [[], [CleanupPrompt.appleFrame(heard)]])
    #expect(apple.sessions.last?.instructions.contains("Kubernetes") == true)
  }

  @Test func eachChunkAndEachLaterRequestGetsItsOwnSession() async {
    let apple = FakeApple(), cleaner = apple.cleaner()
    let sentence = Array(repeating: "word", count: V2TCleanup.chunkWords - 1).joined(separator: " ") + " end."
    await cleaner.prewarm(terms: [])?.value
    _ = await cleaner.cleanReporting("\(sentence) \(sentence)", terms: [])
    _ = await cleaner.cleanReporting(heard, terms: [])
    #expect(apple.sessions.map(\.asked) == [sentence, sentence, heard].map { [CleanupPrompt.appleFrame($0)] })
  }

  @Test func aWarmUpThatFailsLeavesTheRequestAsItWas() async {
    let apple = FakeApple(refusals: 1), cleaner = apple.cleaner()
    await cleaner.prewarm(terms: [])?.value
    #expect(apple.sessions.isEmpty)
    let out = await cleaner.cleanReporting(heard, terms: [])
    #expect(out.text == heard)
    #expect(out.answered)
    #expect(apple.sessions.map(\.asked) == [[CleanupPrompt.appleFrame(heard)]])
  }

  @Test(arguments: [Recommendation.Cleanup.localModel, .dictionaryOnly])
  func onlyApplesModelIsWarmedHere(_ kind: Recommendation.Cleanup) {
    #expect(FakeApple().cleaner(kind).prewarm(terms: []) == nil)
  }

  @Test func aDictationInTheAppWarmsItWhileRecording() async throws {
    let apple = FakeApple()
    let dictation = try DictationEndTests().service(
      StubSpeech(), recommendation: .choose(for: .init(appleIntelligence: true, appleIntelligenceCompatible: true)),
      makeCleaner: { apple.cleaner($0) })
    await dictation.prepareModel()
    dictation.warmUp()
    #expect(apple.sessions.isEmpty)  // not while the mic only stands ready
    dictation.start()
    #expect(dictation.state == .listening)
    let session = try #require(try await apple.warmed())
    #expect(session.asked == [])
    dictation.coolDown()
  }

  @Test func aDictationInTheKeyboardWarmsItWithTheDictionaryWhileRecording() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-warm-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let words = PersonalDictionary(file: dir.appending(path: "dictionary.txt"))
    try words.save(PersonalDictionary.header + "Kubernetes\n")
    let defaults = UserDefaults(suiteName: "v2t-apple-warm-up-tests")!
    defaults.removePersistentDomain(forName: "v2t-apple-warm-up-tests")
    let apple = FakeApple()
    let d = LocalDictation(source: KeyboardMic(seconds: 1), speech: SpeechLoader(model: WordsSpeech(heard), language: { "en" }, defaults: defaults),
                           dictionary: words, cleaner: { apple.cleaner() }, inbox: dir.appending(path: "inbox.jsonl"),
                           audio: dir.appending(path: "audio"), language: { "en" }, microphoneChoice: { .iPhone })
    d.start()
    let session = try #require(try await apple.warmed())
    #expect(d.state == .listening)
    #expect(session.instructions.contains("Kubernetes"))
    d.cancel()
  }
}
