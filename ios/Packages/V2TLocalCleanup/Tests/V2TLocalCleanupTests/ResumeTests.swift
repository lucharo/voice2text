import CryptoKit
import Foundation
import Network
import Testing
@testable import V2TLocalCleanup

/// A download stopped part way, over real HTTP: the next one resumes from the bytes already there, and one the server
/// refuses to resume (as an expired signed link answers) starts again from the beginning, once.
@Suite(.serialized) struct ResumeTests {
  let root = FileManager.default.temporaryDirectory.appending(path: "v2t-local-cleanup-resume-\(UUID().uuidString)")
  let body = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })

  func store(_ server: RangeServer) -> LocalCleanupStore {
    LocalCleanupStore(model: .qwen25.with(url: URL(string: "http://127.0.0.1:\(server.port)/model.aar")!), root: root)
  }

  /// Starts a download and cancels it once a fifth has arrived.
  func stopPartWay(_ s: LocalCleanupStore) async {
    let box = TaskBox()
    let t = Task { try await LocalCleanupDownload(store: s) { p in if p > 0.2 { box.cancel() } }.run() }
    box.set(t)
    await #expect(throws: CancellationError.self) { try await t.value }
  }

  @Test func aStoppedDownloadResumesWhereItStopped() async throws {
    let server = try await RangeServer.start(serving: body)
    defer { server.stop() }
    let s = store(server)

    await stopPartWay(s)
    let held = s.downloadedBytes
    #expect(held > 0 && held < Int64(body.count),
            "resume data on disk: \((try? Data(contentsOf: s.resumeData))?.count ?? -1) bytes, requests \(server.ranges)")
    try await LocalCleanupDownload(store: s) { _ in }.run()

    #expect(try Data(contentsOf: s.archive) == body)
    #expect(server.ranges == ["", "bytes=\(held)-"])
    #expect(!FileManager.default.fileExists(atPath: s.resumeData.path))
  }

  /// Deleting a paused download also deletes the bytes URLSession holds for it in its own temporary file.
  @Test func deletingAPausedDownloadDeletesItsBytes() async throws {
    let server = try await RangeServer.start(serving: body)
    defer { server.stop() }
    let s = store(server)

    await stopPartWay(s)
    let partial = try #require(s.partialDownload, "the resume data names URLSession's temporary file")
    #expect(LocalCleanupStore.bytes(in: partial) >= s.downloadedBytes)
    #expect(s.bytes >= LocalCleanupStore.bytes(in: partial))
    try s.delete()

    #expect(!FileManager.default.fileExists(atPath: partial.path))
    #expect(s.bytes == 0)
  }

  @Test func aRefusedResumeStartsAgainOnce() async throws {
    let server = try await RangeServer.start(serving: body)
    defer { server.stop() }
    let s = store(server)

    await stopPartWay(s)
    let held = s.downloadedBytes
    #expect(held > 0, "resume data on disk: \((try? Data(contentsOf: s.resumeData))?.count ?? -1) bytes, requests \(server.ranges)")
    server.refuseRanges = true
    try await LocalCleanupDownload(store: s) { _ in }.run()

    #expect(try Data(contentsOf: s.archive) == body)
    #expect(server.ranges == ["", "bytes=\(held)-", ""])
  }
}

/// Lets a progress callback cancel the task it reports for, even before the task is handed over.
final class TaskBox: @unchecked Sendable {
  private let lock = NSLock()
  private var task: Task<Void, Error>?
  private var cancelled = false
  func set(_ t: Task<Void, Error>) {
    lock.lock(); task = t; let c = cancelled; lock.unlock()
    if c { t.cancel() }
  }
  func cancel() {
    lock.lock(); cancelled = true; let t = task; lock.unlock()
    t?.cancel()
  }
}

/// One file over HTTP/1.1 on 127.0.0.1, with byte ranges, an ETag and Last-Modified (what URLSession needs to make
/// resume data), sent 16 KB at a time every 5 ms so a download can be stopped part way. `refuseRanges` answers a
/// range request with 403.
final class RangeServer: @unchecked Sendable {
  let body: Data
  private let listener: NWListener
  private let queue = DispatchQueue(label: "v2t.range-server")
  private let lock = NSLock()
  private var _ranges: [String] = []
  private var _refuse = false

  /// The Range header of each request, "" for none, in order.
  var ranges: [String] { lock.lock(); defer { lock.unlock() }; return _ranges }
  var refuseRanges: Bool {
    get { lock.lock(); defer { lock.unlock() }; return _refuse }
    set { lock.lock(); _refuse = newValue; lock.unlock() }
  }
  var port: UInt16 { listener.port?.rawValue ?? 0 }

  private init(body: Data) throws {
    self.body = body
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: params)
  }

  static func start(serving body: Data) async throws -> RangeServer {
    let s = try RangeServer(body: body)
    s.listener.newConnectionHandler = { [weak s] c in s?.serve(c) }
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      let once = OnceFlag()
      s.listener.stateUpdateHandler = { state in
        switch state {
        case .ready: if once.take() { c.resume() }
        case .failed(let e): if once.take() { c.resume(throwing: e) }
        default: break
        }
      }
      s.listener.start(queue: s.queue)
    }
    return s
  }

  func stop() { listener.cancel() }

  private func serve(_ c: NWConnection) {
    c.start(queue: queue)
    readHeader(c, Data())
  }

  private func readHeader(_ c: NWConnection, _ buffer: Data) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
      var buf = buffer
      if let data { buf.append(data) }
      if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
        self.respond(c, String(decoding: buf[..<end.lowerBound], as: UTF8.self))
      } else if !done, error == nil {
        self.readHeader(c, buf)
      } else {
        c.cancel()
      }
    }
  }

  private func respond(_ c: NWConnection, _ header: String) {
    let range = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("range:") }
      .map { $0.dropFirst("range:".count).trimmingCharacters(in: .whitespaces) } ?? ""
    lock.lock(); _ranges.append(range); let refuse = _refuse; lock.unlock()
    if !range.isEmpty && refuse {
      let page = Data("forbidden".utf8)
      send(c, "HTTP/1.1 403 Forbidden\r\nContent-Length: \(page.count)\r\nConnection: close\r\n\r\n", page)
      return
    }
    // "bytes=N-", the only form URLSession sends to resume
    let start = range.isEmpty ? 0 : Int(range.dropFirst("bytes=".count).split(separator: "-").first ?? "0") ?? 0
    let part = body.subdata(in: start..<body.count)
    var head = "HTTP/1.1 \(start > 0 ? "206 Partial Content" : "200 OK")\r\nContent-Length: \(part.count)\r\n"
      + "Accept-Ranges: bytes\r\nETag: \"v1\"\r\nLast-Modified: Mon, 14 Dec 2026 10:00:00 GMT\r\n"
      + "Content-Type: application/octet-stream\r\nConnection: close\r\n"
    if start > 0 { head += "Content-Range: bytes \(start)-\(body.count - 1)/\(body.count)\r\n" }
    send(c, head + "\r\n", part)
  }

  private func send(_ c: NWConnection, _ head: String, _ part: Data) {
    c.send(content: Data(head.utf8), completion: .contentProcessed { _ in self.trickle(c, part, from: 0) })
  }

  private func trickle(_ c: NWConnection, _ part: Data, from offset: Int) {
    guard offset < part.count else {
      c.send(content: nil, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
      return
    }
    let end = min(offset + 16_384, part.count)
    c.send(content: part.subdata(in: offset..<end), completion: .contentProcessed { error in
      guard error == nil else { c.cancel(); return }
      self.queue.asyncAfter(deadline: .now() + .milliseconds(5)) { self.trickle(c, part, from: end) }
    })
  }
}

final class OnceFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var used = false
  func take() -> Bool { lock.lock(); defer { lock.unlock() }; if used { return false }; used = true; return true }
}
