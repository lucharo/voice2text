import Foundation
import Testing

@testable import V2TCore

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

private let weights = Data((0..<100_000).map { UInt8($0 * 31 % 251) })
private let model = HubModel(
  repo: "someone/a-model", revision: "abc123",
  files: [
    .init("vocab.json", 6, "ce013625030ba8dba906f756967f9e9ca394464a"),  // git hash-object, of "hello\n"
    .init("Encoder.mlmodelc/weights/weight.bin", 100_000, "df16f737bfaf0f61a2392de3cec784d57dabd77c8447add8991c37a1763edc4c"),  // shasum -a 256
  ])
private let small = model.files[0].hash, large = model.files[1].hash

/// A made-up Hugging Face, one per test, told apart by its host name.
private final class Hub: URLProtocol {
  struct Server {
    var weights = V2TCoreTests.weights
    var sends = [Int.max]  // how many bytes each answer for the weights gets out before the connection drops; the last repeats
    var takesRanges = true, status = 200
    var asked: [String] = []  // file and range
    var partial: URL?  // where the weights are written
  }
  private static let lock = NSLock()
  nonisolated(unsafe) private static var servers: [String: Server] = [:]
  static func with<T>(_ host: String, _ body: (inout Server) -> T) -> T { lock.withLock { body(&servers[host, default: Server()]) } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let url = request.url!, range = request.value(forHTTPHeaderField: "Range")
    let from = range.flatMap { Int($0.dropFirst("bytes=".count).dropLast()) } ?? 0
    let (server, sends) = Self.with(url.host!) { server in
      server.asked.append(url.path + (range.map { " " + $0 } ?? ""))
      let isWeights = url.path == "/someone/a-model/resolve/abc123/Encoder.mlmodelc/weights/weight.bin"
      let sends = !isWeights ? Int.max : server.sends.count > 1 ? server.sends.removeFirst() : server.sends[0]
      return (server, sends)
    }
    let whole = url.path.hasSuffix(".json") ? Data("hello\n".utf8) : server.weights
    let skipped = server.takesRanges ? from : 0
    let status = server.status == 200 && range != nil && server.takesRanges ? 206 : server.status
    client?.urlProtocol(
      self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!,
      cacheStoragePolicy: .notAllowed)
    let body = whole.dropFirst(skipped).prefix(sends)
    if !body.isEmpty { client?.urlProtocol(self, didLoad: Data(body)) }
    if skipped + body.count == whole.count {
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    // macOS throws away what it has not handed on yet when a made-up connection drops: wait until it is written
    nonisolated(unsafe) let connection = self
    let sent = skipped + body.count, deadline = Date.now + 10
    DispatchQueue.global().async {
      while !body.isEmpty, (try? Data(contentsOf: server.partial!).count) != sent, Date.now < deadline { usleep(1000) }
      connection.client?.urlProtocol(connection, didFailWithError: URLError(.networkConnectionLost))
    }
  }
}

/// A cache in a folder of its own, removed after `body`, talking to the server named `host`.
private func withCache(
  _ host: String, _ server: Hub.Server = Hub.Server(), _ body: (_ cache: HubCache, _ home: URL) async throws -> Void
) async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-hub-\(host)")
  try? FileManager.default.removeItem(at: root)
  defer { try? FileManager.default.removeItem(at: root) }
  let home = root.appendingPathComponent("models--someone--a-model")
  Hub.with(host) {
    $0 = server
    $0.partial = home.appendingPathComponent("blobs/\(large).incomplete")
  }
  let cache = HubCache(root: root, host: URL(string: "https://\(host)")!) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [Hub.self]
    return configuration
  }
  try await body(cache, home)
}

private let base = "/someone/a-model/resolve/abc123/"
private let vocabURL = base + "vocab.json", weightsURL = base + "Encoder.mlmodelc/weights/weight.bin"

/// Leaves the weights' first bytes as an earlier download would, and returns the file.
private func leave(_ data: Data, in home: URL) throws -> URL {
  let partial = home.appendingPathComponent("blobs/\(large).incomplete")
  try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
  try data.write(to: partial)
  return partial
}

@Test func downloadsAModelOnceIntoHuggingFacesOwnLayout() async throws {
  try await withCache("whole") { cache, home in
    #expect(cache.folder(of: model) == nil)
    let seen = Seen()
    let folder = try await cache.download(model) { seen.add($0) }
    #expect(folder == home.appendingPathComponent("snapshots/abc123"))
    #expect(cache.folder(of: model) == folder)
    #expect(try Data(contentsOf: folder.appendingPathComponent("vocab.json")) == Data("hello\n".utf8))
    #expect(try Data(contentsOf: folder.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin")) == weights)
    let files = FileManager.default
    #expect(try files.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("vocab.json").path) == "../../blobs/" + small)
    #expect(try files.contentsOfDirectory(atPath: home.appendingPathComponent("blobs").path).sorted() == [small, large].sorted())
    #expect(try String(contentsOf: home.appendingPathComponent("refs/main"), encoding: .utf8) == "abc123")
    #expect(seen.values.suffix(2) == [model.bytes, model.bytes])  // as the last file's end came in, and once it was kept
    #expect(seen.values == seen.values.sorted())

    _ = try await cache.download(model)
    #expect(Hub.with("whole") { $0.asked } == [vocabURL, weightsURL])
  }
}

private final class Seen: @unchecked Sendable {
  private let lock = NSLock()
  private var all: [Int] = []
  var values: [Int] { lock.withLock { all } }
  func add(_ value: Int) { lock.withLock { all.append(value) } }
}

@Test func carriesOnFromWhereADownloadStopped() async throws {
  try await withCache("resume") { cache, home in
    _ = try leave(weights.prefix(40_000), in: home)
    let folder = try await cache.download(model)
    #expect(try Data(contentsOf: folder.appendingPathComponent(model.files[1].path)) == weights)
    #expect(Hub.with("resume") { $0.asked } == [vocabURL, weightsURL + " bytes=40000-"])
  }
}

@Test func takesTheWholeFileFromAServerThatCannotCarryOn() async throws {
  try await withCache("no-ranges", .init(takesRanges: false)) { cache, home in
    _ = try leave(weights.prefix(40_000), in: home)
    let folder = try await cache.download(model)
    #expect(try Data(contentsOf: folder.appendingPathComponent(model.files[1].path)) == weights)
    #expect(Hub.with("no-ranges") { $0.asked } == [vocabURL, weightsURL + " bytes=40000-"])
  }
}

@Test func takesUpADroppedConnectionWhileItBringsSomething() async throws {
  try await withCache("drops", .init(sends: [30_000, 30_000, .max])) { cache, _ in
    let folder = try await cache.download(model)
    #expect(try Data(contentsOf: folder.appendingPathComponent(model.files[1].path)) == weights)
    #expect(
      Hub.with("drops") { $0.asked }
        == [vocabURL, weightsURL, weightsURL + " bytes=30000-", weightsURL + " bytes=60000-"])
  }
  try await withCache("dead", .init(sends: [30_000, 0])) { cache, home in
    await #expect(throws: URLError.self) { try await cache.download(model) }
    #expect(cache.folder(of: model) == nil)
    let left = try Data(contentsOf: home.appendingPathComponent("blobs/\(large).incomplete"))
    #expect(left == weights.prefix(30_000))
  }
}

@Test func startsAgainWhereWhatWasLeftIsDamaged() async throws {
  for (host, left) in [("bad-start", Data(repeating: 1, count: 40_000)), ("bad-whole", Data(repeating: 1, count: 100_000))] {
    try await withCache(host) { cache, home in
      _ = try leave(left, in: home)
      let folder = try await cache.download(model)
      #expect(try Data(contentsOf: folder.appendingPathComponent(model.files[1].path)) == weights)
      #expect(Hub.with(host) { $0.asked.last } == weightsURL)
    }
  }
}

@Test func keepsNothingOfAFileThatIsNotTheOneAskedFor() async throws {
  try await withCache("damaged", .init(weights: Data(repeating: 1, count: 100_000))) { cache, home in
    await #expect(throws: HubCache.Failure.damaged(model.files[1].path)) { try await cache.download(model) }
    #expect(cache.folder(of: model) == nil)
    let kept = try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("blobs").path)
    #expect(kept == [small])
  }
}

@Test func fetchesAFileCutShortAgain() async throws {
  try await withCache("short") { cache, home in
    let folder = try await cache.download(model)
    try weights.dropLast().write(to: home.appendingPathComponent("blobs/\(large)"))
    #expect(cache.folder(of: model) == nil)
    _ = try await cache.download(model)
    #expect(try Data(contentsOf: folder.appendingPathComponent(model.files[1].path)) == weights)
    #expect(Hub.with("short") { $0.asked } == [vocabURL, weightsURL, weightsURL])
  }
}

@Test func takesAnotherAppsWholeCopyOnly() async throws {
  try await withCache("elsewhere") { cache, home in
    let other = cache.root.appendingPathComponent("other-app"), files = FileManager.default
    try files.createDirectory(
      at: other.appendingPathComponent("Encoder.mlmodelc/weights"), withIntermediateDirectories: true)
    try Data("another commit's".utf8).write(to: other.appendingPathComponent("vocab.json"))
    let ours = try await cache.folder(of: model, elsewhere: other)
    #expect(ours == home.appendingPathComponent("snapshots/abc123"))  // its weights are not there yet
    #expect(Hub.with("elsewhere") { $0.asked } == [vocabURL, weightsURL])

    try weights.write(to: other.appendingPathComponent(model.files[1].path))
    let theirs = try await cache.folder(of: model, elsewhere: other)
    #expect(theirs == other)
  }
}

@Test func saysWhatTheServerAnswered() async throws {
  try await withCache("missing", .init(status: 404)) { cache, _ in
    await #expect(throws: HubCache.Failure.http(404)) { try await cache.download(model) }
  }
}

@Test func waitsForAnotherProcessOnTheSameFile() async throws {
  try await withCache("busy") { cache, home in
    let locks = cache.root.appendingPathComponent(".locks/models--someone--a-model")
    try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
    let held = open(locks.appendingPathComponent(large + ".lock").path, O_RDWR | O_CREAT, 0o644)
    #expect(flock(held, LOCK_EX | LOCK_NB) == 0)
    let seen = Seen()
    let download = Task { try await cache.download(model) { seen.add($0) } }
    while seen.values.isEmpty { await Task.yield() }  // the first file is in, the second is being waited for
    for _ in 0..<50 where Hub.with("busy", { $0.asked.count }) == 1 { try await Task.sleep(nanoseconds: 10_000_000) }
    try weights.write(to: home.appendingPathComponent("blobs/\(large)"), options: .atomic)
    close(held)
    let folder = try await download.value
    #expect(cache.folder(of: model) == folder)
    #expect(Hub.with("busy") { $0.asked } == [vocabURL])
  }
}

@Test func leavesALinkAnotherProcessIsMaking() async throws {
  try await withCache("linking") { cache, _ in
    let link = try await cache.download(model).appendingPathComponent(model.files[1].path), files = FileManager.default
    let target = try files.destinationOfSymbolicLink(atPath: link.path)
    try files.removeItem(at: link)  // the file itself is there
    let held = open(cache.root.appendingPathComponent(".locks/models--someone--a-model/\(large).lock").path, O_RDWR)
    #expect(flock(held, LOCK_EX | LOCK_NB) == 0)
    let seen = Seen()
    let download = Task { try await cache.download(model) { seen.add($0) } }
    while seen.values.isEmpty { await Task.yield() }
    for _ in 0..<50 where seen.values.count == 1 { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(seen.values.count == 1)  // it waits, and makes no link of its own
    try files.createSymbolicLink(atPath: link.path, withDestinationPath: target)
    close(held)
    #expect(try await cache.folder(of: model) == download.value)
  }
}

@Test func looksWhereHuggingFacesLibraryLooks() {
  let home = FileManager.default.homeDirectoryForCurrentUser.path
  #expect(HubCache.root([:]).path == home + "/.cache/huggingface/hub")
  #expect(HubCache.root(["XDG_CACHE_HOME": "/c"]).path == "/c/huggingface/hub")
  #expect(HubCache.root(["XDG_CACHE_HOME": "/c", "HF_HOME": "~/hf"]).path == home + "/hf/hub")
  #expect(HubCache.root(["HF_HOME": "/hf", "HF_HUB_CACHE": "/models"]).path == "/models")
  #expect(HubCache.root(["HF_HUB_CACHE": ""]).path == home + "/.cache/huggingface/hub")
}
