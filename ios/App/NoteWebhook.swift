import Foundation
import Observation
import Security

/// Posts each saved note to an address the person chose (#364). Off until they turn it on.
///
/// A note is saved first, marked as waiting in the same write, and sent second through a background upload, which iOS
/// carries on with the phone locked, with v2t closed, or once there is signal again. The mark goes only after the
/// address has answered, so a note can arrive twice (always with the same id) but is never lost.
@MainActor @Observable final class NoteWebhook: NSObject {
  struct Payload: Codable, Equatable {
    let id: UUID
    let date: Date
    let text: String
    /// Only in what Send a test posts.
    var test: Bool?

    func json() throws -> Data {
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      return try encoder.encode(self)
    }
  }

  /// One per app: iOS hands a relaunched app its unfinished uploads by this name.
  static let sessionID = "es.luischav.v2t.notes"

  private let store: NoteStore
  private let settings: Settings
  private let keychain: KeychainItem
  private let outgoing: URL
  @ObservationIgnored private var session: URLSession!
  /// Why the last try of a waiting note failed. Kept in memory only: every waiting note is tried again after a launch.
  private(set) var problems: [UUID: String] = [:]
  private(set) var isOn: Bool
  private(set) var address: String
  /// iOS's handler to call once it has delivered what finished while v2t was not running.
  @ObservationIgnored var eventsDelivered: (() -> Void)?

  init(store: NoteStore, settings: Settings = .shared, keychain: KeychainItem = .noteWebhookSecret,
       outgoing: URL = URL.applicationSupportDirectory.appending(path: "Outgoing Notes"),
       configuration: URLSessionConfiguration = .background(withIdentifier: NoteWebhook.sessionID)) {
    self.store = store
    self.settings = settings
    self.keychain = keychain
    self.outgoing = outgoing
    isOn = settings.noteWebhookOn
    address = settings.noteWebhookAddress
    super.init()
    // the keychain outlives a deleted app, the settings do not: a new install starts without the old secret
    if address.isEmpty { keychain.value = nil }
    session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
  }

  // MARK: Settings

  var url: URL? { Self.url(from: address) }
  /// On, with somewhere to send to.
  var isSending: Bool { isOn && url != nil }
  var secret: String { keychain.value ?? "" }

  /// `https` only, with a host.
  nonisolated static func url(from address: String) -> URL? {
    guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
          url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty else { return nil }
    return url
  }

  /// Off, the notes still waiting stay on the device for good, unless sent one by one after turning it on again.
  func turn(on: Bool) {
    isOn = on
    settings.noteWebhookOn = on
    if !on { for note in waiting() { keepHere(note.id) } }
  }

  /// Waiting notes go to the new address, with the new secret; with no address left they stay here.
  func set(address: String, secret: String) {
    let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard address != self.address || secret != self.secret else { return }
    self.address = address
    settings.noteWebhookAddress = address
    keychain.value = secret.isEmpty ? nil : secret
    for note in waiting() { if url == nil { keepHere(note.id) } else { send(note) } }
  }

  // MARK: Sending

  private func waiting() -> [VoiceNote] {
    store.load()
    return store.notes.filter { $0.sending == .waiting }
  }

  /// At launch and whenever v2t opens: a waiting note iOS has no upload for (v2t was force-quit, say) gets one.
  func sendWaiting() async {
    let underway = Set(await session.allTasks.compactMap { Upload($0)?.note })
    for note in waiting() where !underway.contains(note.id) { send(note) }
  }

  /// From the note's own page: now, rather than when its next try is due.
  func sendNow(_ id: UUID) {
    guard isSending, let note = store.notes.first(where: { $0.id == id }) else { return }
    do { try store.setSending(.waiting, for: id) } catch { return }
    send(note)
  }

  func send(_ note: VoiceNote, attempt: Int = 0) {
    guard isOn, let url else { return }
    do {
      let body = try write(note)
      let task = session.uploadTask(with: request(to: url), fromFile: body)
      task.taskDescription = Upload(note: note.id, attempt: attempt).description
      if attempt > 0 { task.earliestBeginDate = Date(timeIntervalSinceNow: Self.delay(before: attempt)) }
      task.resume()
      cancelUploads(of: note.id, except: task.taskIdentifier)
    } catch {
      problems[note.id] = "Couldn't prepare the note."  // still waiting: tried again when v2t opens
    }
  }

  /// A deleted note is not sent.
  func forget(_ id: UUID) {
    cancelUploads(of: id)
    problems[id] = nil
    removeBody(id)
  }

  /// One minute, then 4, 16, and an hour from there on.
  nonisolated static func delay(before attempt: Int) -> TimeInterval { min(60 * pow(4, Double(attempt - 1)), 3600) }

  private func keepHere(_ id: UUID) {
    forget(id)
    try? store.setSending(nil, for: id)
  }

  private func request(to url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !secret.isEmpty { request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
    return request
  }

  /// iOS lists the uploads a moment later, so the one that replaces them is named rather than cancelled with them.
  private func cancelUploads(of id: UUID, except kept: Int? = nil) {
    session.getAllTasks { tasks in
      for task in tasks where Upload(task)?.note == id && task.taskIdentifier != kept { task.cancel() }
    }
  }

  private func write(_ note: VoiceNote) throws -> URL {
    try FileManager.default.createDirectory(at: outgoing, withIntermediateDirectories: true)
    var folder = outgoing
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try folder.setResourceValues(values)
    let file = body(note.id)
    try Payload(id: note.id, date: note.date, text: note.text).json()
      .write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    return file
  }

  private func body(_ id: UUID) -> URL { outgoing.appending(path: "\(id.uuidString).json") }
  private func removeBody(_ id: UUID) { try? FileManager.default.removeItem(at: body(id)) }

  // MARK: Answers

  /// What an answer says about the note, nil when it arrived. `method` is that of the request the answer is to. iOS
  /// always follows redirects in a background upload: a 307 or 308 carries the note on, which is the address's own
  /// doing, but a 301, 302 or 303 makes it a GET without the note, and the page behind that answers 200 all the same.
  nonisolated static func problem(response: URLResponse?, method: String?, error: (any Error)?) -> String? {
    if let error { return error.localizedDescription }
    guard let http = response as? HTTPURLResponse else { return "No answer." }
    if method != "POST" { return "The address redirects to \(http.url?.absoluteString ?? "another"). Use that one." }
    switch http.statusCode {
    case 200..<300: return nil
    case 300..<400: return "The address redirects (\(http.statusCode))."
    case 401, 403: return "The address refused it (\(http.statusCode)). Check the secret."
    case 404: return "Nothing at this address (404)."
    default: return "The address answered \(http.statusCode)."
    }
  }

  /// An answer from an address the person has since changed says nothing about the note's way to the new one.
  func finished(_ upload: Upload, from address: URL?, problem: String?) {
    guard address == url else { return }
    guard let problem else {
      problems[upload.note] = nil
      removeBody(upload.note)
      try? store.setSending(.sent, for: upload.note)
      return
    }
    store.load()
    guard isSending, let note = store.notes.first(where: { $0.id == upload.note }), note.sending == .waiting else { return }
    problems[upload.note] = problem
    send(note, attempt: upload.attempt + 1)
  }

  /// Posts a made-up note and says how the address took it. In the foreground, so the answer is here in seconds.
  func test(address: String, secret: String, configuration: URLSessionConfiguration = .ephemeral) async -> String? {
    guard let url = Self.url(from: address) else { return "Enter an address that starts with https://." }
    var request = request(to: url)
    request.setValue(secret.isEmpty ? nil : "Bearer \(secret)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 15
    let session = URLSession(configuration: configuration)
    defer { session.finishTasksAndInvalidate() }
    do {
      let body = try Payload(id: UUID(), date: .now, text: "A test note from v2t.", test: true).json()
      let sent = SentTask()
      let (_, response) = try await session.upload(for: request, from: body, delegate: sent)
      return Self.problem(response: response, method: sent.task?.currentRequest?.httpMethod, error: nil)
    } catch { return Self.problem(response: nil, method: nil, error: error) }
  }

  /// The async upload's task, for the request it ended on.
  private final class SentTask: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private(set) var task: URLSessionTask?
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { self.task = task }
  }

  /// Which note an upload carries and how often it has failed, kept in its task so it outlives the app's process.
  struct Upload: CustomStringConvertible {
    let note: UUID, attempt: Int
    init(note: UUID, attempt: Int) { self.note = note; self.attempt = attempt }
    init?(_ task: URLSessionTask) {
      let parts = (task.taskDescription ?? "").split(separator: " ")
      guard parts.count == 2, let note = UUID(uuidString: String(parts[0])), let attempt = Int(parts[1]) else { return nil }
      self.init(note: note, attempt: attempt)
    }
    var description: String { "\(note.uuidString) \(attempt)" }
  }
}

// the session's delegate queue is the main queue, so these run there in the order iOS sends them
extension NoteWebhook: URLSessionTaskDelegate {
  nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    // replaced, deleted, or stopped by a force-quit: `sendWaiting` starts a new one if the note still waits
    if (error as? URLError)?.code == .cancelled { return }
    guard let upload = Upload(task) else { return }
    let problem = Self.problem(response: task.response, method: task.currentRequest?.httpMethod, error: error)
    let address = task.originalRequest?.url
    MainActor.assumeIsolated { finished(upload, from: address, problem: problem) }
  }

  nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    MainActor.assumeIsolated {
      eventsDelivered?()
      eventsDelivered = nil
    }
  }
}

/// One secret string in this device's keychain, readable with the phone locked once it has been unlocked since a restart
/// (a note recorded from the Action button is sent then), and never in a backup or iCloud Keychain.
struct KeychainItem: Sendable {
  static let noteWebhookSecret = KeychainItem(service: "es.luischav.v2t.note-webhook")
  let service: String

  private var query: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "secret"] }

  var value: String? {
    get {
      var found: CFTypeRef?
      let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
      guard status == errSecSuccess, let data = found as? Data else { return nil }
      return String(data: data, encoding: .utf8)
    }
    nonmutating set {
      SecItemDelete(query as CFDictionary)
      guard let newValue else { return }
      let item: [CFString: Any] = [kSecValueData: Data(newValue.utf8),
                                   kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
      SecItemAdd(query.merging(item) { $1 } as CFDictionary, nil)
    }
  }
}
