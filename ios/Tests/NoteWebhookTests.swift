import Foundation
import Testing
@testable import V2T

/// Sending saved notes to an address (#364): what is posted, and what happens to a note when that fails.
@MainActor struct NoteWebhookTests {
  let folder = FileManager.default.temporaryDirectory.appending(path: "note-webhook-tests-\(UUID())")
  /// Each test talks to a host of its own, so tests running side by side never see each other's requests.
  let host = "\(UUID().uuidString.lowercased()).example"
  var address: String { "https://\(host)/notes" }

  private func webhook(_ store: NoteStore, on: Bool = true) throws -> NoteWebhook {
    let name = "note-webhook-tests-\(UUID())"
    let settings = Settings(defaults: try #require(UserDefaults(suiteName: name)))
    settings.defaults.removePersistentDomain(forName: name)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeAddress.self]
    let webhook = NoteWebhook(store: store, settings: settings,
                              outgoing: folder.appending(path: "Outgoing"), configuration: configuration)
    webhook.turn(on: on)
    webhook.set(address: address)
    return webhook
  }

  private func note(_ text: String = "Buy milk", sending: VoiceNote.Sending? = .waiting) -> VoiceNote {
    VoiceNote(id: UUID(), date: Date(timeIntervalSince1970: 1_700_000_000), text: text, sending: sending)
  }

  private func wait(until done: () -> Bool) async throws {
    for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(25)) }
    try #require(done())
  }

  @Test func aSavedNoteIsPostedToTheLinkAndMarkedSent() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NoteStore(directory: folder), webhook = try webhook(store), note = note()
    defer { webhook.set(address: "") }
    try store.save(note)
    webhook.send(note)
    try await wait { store.notes.first?.sending == .sent }

    let request = try #require(FakeAddress.requests(to: host).first)
    #expect(request.method == "POST")
    #expect(request.authorization == nil)  // a key travels inside the link
    #expect(request.contentType == "application/json")
    let reopened = NoteStore(directory: folder)
    reopened.load()
    #expect(reopened.notes.first?.sending == .sent)
  }

  @Test func whatIsPostedIsTheTextDateAndIdOnly() throws {
    let note = note()
    let json = try NoteWebhook.Payload(id: note.id, date: note.date, text: note.text).json()
    #expect(String(decoding: json, as: UTF8.self)
      == #"{"date":"2023-11-14T22:13:20Z","id":"\#(note.id.uuidString)","text":"Buy milk"}"#)
  }

  @Test func aNoteThatFailsWaitsWithTheReasonAndIsSentOnATryLater() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NoteStore(directory: folder), webhook = try webhook(store), note = note()
    defer { webhook.set(address: "") }
    FakeAddress.answer(host, with: 503)
    try store.save(note)
    webhook.send(note)
    try await wait { webhook.problems[note.id] != nil }
    #expect(webhook.problems[note.id] == "The link answered 503.")
    #expect(store.notes.first?.sending == .waiting)

    FakeAddress.answer(host, with: 200)
    webhook.sendNow(note.id)
    try await wait { store.notes.first?.sending == .sent }
    #expect(webhook.problems[note.id] == nil)
  }

  @Test func aNoteLeftWaitingWhenTheAppClosedIsSentAtTheNextLaunch() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    try NoteStore(directory: folder).save(note())
    let store = NoteStore(directory: folder), webhook = try webhook(store)
    defer { webhook.set(address: "") }
    await webhook.sendWaiting()
    try await wait { store.notes.first?.sending == .sent }
    #expect(FakeAddress.requests(to: host).count == 1)
  }

  @Test func notesSavedWhileItIsOffAreNeverSent() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let dictation = try fixture.service(StubSpeech(), loadedBefore: true, recorder: StoppedAudio())
    let store = NoteStore(directory: folder), webhook = try webhook(store, on: false)
    defer { webhook.set(address: "") }
    let capture = NoteCapture(dictation: dictation, store: store, webhook: webhook)
    try await capture.start(requireActivity: false)
    await capture.stopInApp()
    #expect(store.notes.count == 1)
    #expect(store.notes.first?.sending == nil)

    webhook.turn(on: true)
    await webhook.sendWaiting()
    try await Task.sleep(for: .milliseconds(200))
    #expect(FakeAddress.requests(to: host).isEmpty)
  }

  @Test func aNoteRecordedWhileItIsOnIsSavedThenSent() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let fixture = DictationEndTests()
    defer { try? FileManager.default.removeItem(at: fixture.dir) }
    let dictation = try fixture.service(StubSpeech(), loadedBefore: true, recorder: StoppedAudio())
    let store = NoteStore(directory: folder), webhook = try webhook(store)
    defer { webhook.set(address: "") }
    FakeAddress.answer(host, with: 503)
    let capture = NoteCapture(dictation: dictation, store: store, webhook: webhook)
    try await capture.start(requireActivity: false)
    await capture.stopInApp()
    let note = try #require(store.notes.first)
    #expect(note.sending == .waiting)

    FakeAddress.answer(host, with: 200)
    webhook.sendNow(note.id)
    try await wait { store.notes.first?.sending == .sent }
  }

  @Test func turningItOffKeepsWaitingNotesHere() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NoteStore(directory: folder), webhook = try webhook(store), note = note()
    defer { webhook.set(address: "") }
    FakeAddress.answer(host, with: 503)
    try store.save(note)
    webhook.send(note)
    try await wait { webhook.problems[note.id] != nil }
    webhook.turn(on: false)
    #expect(store.notes.first?.sending == nil)
    #expect(webhook.problems.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Outgoing").path).isEmpty)
  }

  @Test func aDeletedNoteStaysDeleted() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NoteStore(directory: folder), webhook = try webhook(store), note = note()
    defer { webhook.set(address: "") }
    try store.save(note)
    webhook.send(note)
    try store.delete(note.id)
    webhook.forget(note.id)
    try await Task.sleep(for: .milliseconds(300))
    #expect(store.notes.isEmpty)
  }

  @Test func notesFromBeforeThisStillOpen() throws {
    let old = #"[{"id":"\#(UUID().uuidString)","date":700000000,"text":"Old note"}]"#
    let notes = try JSONDecoder().decode([VoiceNote].self, from: Data(old.utf8))
    #expect(notes.first?.sending == nil)
  }

  @Test(arguments: [
    ("v2t://send-notes?link=https%3A%2F%2Fexample.com%2Fring%2Fv2t%2Fk3y", "https://example.com/ring/v2t/k3y"),
    ("v2t://send-notes?link=https://example.com/ring/v2t/k3y", "https://example.com/ring/v2t/k3y"),
    ("v2t://send-notes?link=http%3A%2F%2Fexample.com", nil), ("v2t://send-notes", nil),
    ("v2t://notes?link=https%3A%2F%2Fexample.com", nil), ("https://send-notes?link=https%3A%2F%2Fexample.com", nil),
  ] as [(String, String?)]) func aSetupLinkGivesAnHttpsLinkOnly(url: String, link: String?) throws {
    #expect(NoteWebhook.setupLink(from: try #require(URL(string: url)))?.absoluteString == link)
  }

  @Test(arguments: [
    ("https://example.com/notes", true), (" https://example.com ", true), ("HTTPS://example.com", true),
    ("http://example.com/notes", false), ("example.com/notes", false), ("https://", false), ("", false),
  ]) func onlyHttpsAddressesCount(address: String, valid: Bool) {
    #expect((NoteWebhook.url(from: address) != nil) == valid)
  }

  @Test(arguments: [
    (200, "POST", nil), (204, "POST", nil),
    (200, "GET", "The link redirects to https://a.example/n. Use that one."),
    (401, "POST", "The link was refused (401). Copy it again in full."),
    (500, "POST", "The link answered 500."),
  ] as [(Int, String, String?)]) func aNoteArrivedOnlyIfThePostWasAnswered(status: Int, method: String, problem: String?) throws {
    let response = HTTPURLResponse(url: try #require(URL(string: "https://a.example/n")), statusCode: status, httpVersion: nil, headerFields: nil)
    #expect(NoteWebhook.problem(response: response, method: method, error: nil) == problem)
  }

  @Test func aLateAnswerFromAnOldAddressChangesNothing() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NoteStore(directory: folder), webhook = try webhook(store), note = note()
    defer { webhook.set(address: "") }
    try store.save(note)
    let upload = NoteWebhook.Upload(note: note.id, attempt: 0)
    webhook.finished(upload, from: URL(string: "https://old.example/notes"), problem: nil)
    #expect(store.notes.first?.sending == .waiting)
    webhook.finished(upload, from: URL(string: address), problem: nil)
    #expect(store.notes.first?.sending == .sent)
  }

  @Test func triesSpreadOutToAnHour() {
    #expect((1...5).map(NoteWebhook.delay(before:)) == [60, 240, 960, 3600, 3600])
  }
}

/// Answers for any host, 200 unless told otherwise, and keeps what it was asked.
private final class FakeAddress: URLProtocol, @unchecked Sendable {
  struct Request { let method: String?, authorization: String?, contentType: String? }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var statuses: [String: Int] = [:]
  nonisolated(unsafe) private static var seen: [String: [Request]] = [:]

  static func answer(_ host: String, with status: Int) { lock.withLock { statuses[host] = status } }
  static func requests(to host: String) -> [Request] { lock.withLock { seen[host] ?? [] } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url, let host = url.host() else { return }
    let status = Self.lock.withLock {
      Self.seen[host, default: []].append(Request(method: request.httpMethod,
        authorization: request.value(forHTTPHeaderField: "Authorization"), contentType: request.value(forHTTPHeaderField: "Content-Type")))
      return Self.statuses[host] ?? 200
    }
    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!,
                        cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
