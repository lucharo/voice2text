import Foundation

#if canImport(CryptoKit)
  import CryptoKit
#else
  import Crypto
#endif
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// The files v2t takes from a model's Hugging Face repository, at one commit.
public struct HubModel: Sendable {
  /// `hash`: SHA-256 for the large files, git's own SHA-1 for the rest, as Hugging Face lists them and names its copies.
  public struct File: Sendable {
    public let path: String, size: Int, hash: String
    public init(_ path: String, _ size: Int, _ hash: String) { (self.path, self.size, self.hash) = (path, size, hash) }

    /// Whether the file at `url` is there at its full size.
    public func isWhole(at url: URL) -> Bool { V2TCore.size(of: url) == size }
    /// Whether it is this very file, by its hash.
    public func isIntact(at url: URL) throws -> Bool { try isWhole(at: url) && gitOrSHA256(of: url, like: hash) == hash }
  }
  public let repo: String, revision: String, files: [File]
  public init(repo: String, revision: String, files: [File]) {
    (self.repo, self.revision, self.files) = (repo, revision, files)
  }

  public var bytes: Int { files.reduce(0) { $0 + $1.size } }

  /// Whether `folder` holds every file, each at its full size.
  public func isWhole(in folder: URL) -> Bool { files.allSatisfy { $0.isWhole(at: folder.appendingPathComponent($0.path)) } }
}

/// Where a model is, or would be downloaded to.
public struct ModelFiles: Sendable {
  public let areThere: Bool, folder: URL, bytes: Int
  public init(areThere: Bool, folder: URL, bytes: Int) { (self.areThere, self.folder, self.bytes) = (areThere, folder, bytes) }
}

/// Hugging Face's cache on this machine, laid out as its Python library does, so a model downloaded by either is found by
/// both.
public struct HubCache: Sendable {
  public enum Failure: Error, Equatable {
    case http(Int)
    /// The file is not the one that was asked for, even fetched again from its start.
    case damaged(String)
  }

  public let root: URL
  let host: URL
  let session: @Sendable () -> URLSessionConfiguration

  public init(root: URL = Self.root(), host: URL = URL(string: "https://huggingface.co")!) {
    self.init(root: root, host: host) { .default }
  }

  init(root: URL, host: URL, session: @escaping @Sendable () -> URLSessionConfiguration) {
    (self.root, self.host, self.session) = (root, host, session)
  }

  /// Where Hugging Face's library keeps its models, by the same environment variables.
  public static func root(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
    func folder(_ name: String) -> URL? {
      environment[name].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
    }
    let caches = folder("XDG_CACHE_HOME") ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache")
    return folder("HF_HUB_CACHE") ?? (folder("HF_HOME") ?? caches.appendingPathComponent("huggingface")).appendingPathComponent("hub")
  }

  /// The model's folder when every file is there, else nil.
  public func folder(of model: HubModel) -> URL? {
    let folder = snapshot(of: model)
    return model.isWhole(in: folder) ? folder : nil
  }

  /// Whether the model is on this Mac, there or `elsewhere`, and the folder that grows while it is downloaded.
  public func files(of model: HubModel, elsewhere: URL? = nil) -> ModelFiles {
    ModelFiles(areThere: folder(of: model) != nil || elsewhere.map { has(model, at: $0) } == true, folder: home(of: model), bytes: model.bytes)
  }

  private func has(_ model: HubModel, at elsewhere: URL) -> Bool {
    model.files.allSatisfy { size(of: elsewhere.appendingPathComponent($0.path)) != nil }
  }

  /// `elsewhere`, another app's copy of the model, when every file is there; else this cache's folder, downloaded first
  /// if need be. `elsewhere` must be an app's that puts a file in place only once it is whole, as FluidAudio does (it
  /// compares the size, then moves the file). Its sizes are not compared here: it may have taken another commit.
  public func folder(
    of model: HubModel, elsewhere: URL, progress: @escaping @Sendable (Int) -> Void = { _ in }
  ) async throws -> URL {
    if has(model, at: elsewhere) { return elsewhere }
    return try await download(model, progress: progress)
  }

  /// Downloads what is missing, checks each file and returns the model's folder. `progress` gets the bytes there so far,
  /// out of `model.bytes`. A download that stops is carried on by the next call; another process on the same file is
  /// waited for.
  public func download(_ model: HubModel, progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> URL {
    let folder = snapshot(of: model), blobs = home(of: model).appendingPathComponent("blobs"), files = FileManager.default
    try files.createDirectory(at: blobs, withIntermediateDirectories: true)
    var done = 0
    for file in model.files {
      let blob = blobs.appendingPathComponent(file.hash), link = folder.appendingPathComponent(file.path)
      if size(of: link) != file.size {
        // held until the link is there too: another process may be making the same one
        let lock = try await FileLock(root.appendingPathComponent(".locks/\(home(of: model).lastPathComponent)/\(file.hash).lock"))
        defer { lock.release() }
        if size(of: blob) != file.size {
          let before = done
          try await fetch(file, of: model, to: blob) { progress(before + $0) }
        }
        if size(of: link) != file.size {
          try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
          try? files.removeItem(at: link)  // a link to a file that has gone, or a damaged copy
          let up = String(repeating: "../", count: 2 + file.path.filter { $0 == "/" }.count)
          try files.createSymbolicLink(atPath: link.path, withDestinationPath: up + "blobs/" + file.hash)
        }
      }
      done += file.size
      progress(done)
    }
    // the commit Python's library reads as "main" when it is offline
    let main = home(of: model).appendingPathComponent("refs/main")
    if !files.fileExists(atPath: main.path) {
      try files.createDirectory(at: main.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(model.revision.utf8).write(to: main, options: .atomic)
    }
    return folder
  }

  private func home(of model: HubModel) -> URL {
    root.appendingPathComponent("models--" + model.repo.replacingOccurrences(of: "/", with: "--"))
  }

  /// Marked as a folder, so it is the same URL before and after the folder exists.
  private func snapshot(of model: HubModel) -> URL {
    home(of: model).appendingPathComponent("snapshots/\(model.revision)", isDirectory: true)
  }

  /// Brings `blob` in through `blob.incomplete`, from where that stopped, and keeps it only when its hash is right.
  private func fetch(_ file: HubModel.File, of model: HubModel, to blob: URL, progress: @escaping @Sendable (Int) -> Void) async throws {
    let partial = blob.appendingPathExtension("incomplete"), files = FileManager.default
    let url = host.appendingPathComponent("\(model.repo)/resolve/\(model.revision)/\(file.path)")
    while true {
      var held = size(of: partial) ?? 0
      let resumed = held > 0
      while held < file.size {
        do {
          try await Fetch.run(url, from: held, to: partial, session: session(), progress: progress)
          break
        } catch let error as URLError where error.code != .cancelled {
          // a connection that drops is taken up again for as long as each try brings something
          let now = size(of: partial) ?? 0
          if now <= held { throw error }
          held = now
        }
      }
      if try file.isIntact(at: partial) { break }
      try? files.removeItem(at: partial)
      if !resumed { throw Failure.damaged(file.path) }
    }
    try? files.removeItem(at: blob)
    try files.moveItem(at: partial, to: blob)
  }
}

/// A file's size, following links; nil when it is not there.
private func size(of url: URL) -> Int? {
  let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
  return (attributes?[.size] as? NSNumber)?.intValue
}

/// The file's hash as lowercase hex, of the kind `hash` is: SHA-256, or git's SHA-1 of a file's contents.
private func gitOrSHA256(of file: URL, like hash: String) throws -> String {
  func hex(_ start: some HashFunction) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var running = start
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { running.update(data: chunk) }
    return running.finalize().map { String(format: "%02x", $0) }.joined()
  }
  if hash.count == 64 { return try hex(SHA256()) }
  var git = Insecure.SHA1()
  git.update(data: Data("blob \(size(of: file) ?? 0)\0".utf8))
  return try hex(git)
}

/// One request's bytes, written to a file as they come.
private final class Fetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  // read and written on the session's own serial queue only, once the request has started
  private let handle: FileHandle, progress: @Sendable (Int) -> Void
  private var held: Int, failure: Error?, ended: CheckedContinuation<Void, Error>?

  private init(_ handle: FileHandle, held: Int, progress: @escaping @Sendable (Int) -> Void) {
    (self.handle, self.held, self.progress) = (handle, held, progress)
  }

  /// Adds what `file` lacks of `url` after its first `held` bytes; from the start when the server sends it all.
  static func run(
    _ url: URL, from held: Int, to file: URL, session configuration: URLSessionConfiguration,
    progress: @escaping @Sendable (Int) -> Void
  ) async throws {
    if held == 0 { _ = FileManager.default.createFile(atPath: file.path, contents: nil) }
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    let fetch = Fetch(handle, held: held, progress: progress)
    let session = URLSession(configuration: configuration, delegate: fetch, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    if held > 0 { request.setValue("bytes=\(held)-", forHTTPHeaderField: "Range") }
    let task = session.dataTask(with: request)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        fetch.ended = $0
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    do {
      if status == 200 {
        try handle.truncate(atOffset: 0)
        held = 0
      } else if status != 206 {
        throw HubCache.Failure.http(status)
      }
      completionHandler(.allow)
    } catch {
      failure = error
      completionHandler(.cancel)
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard failure == nil else { return }
    do {
      try handle.write(contentsOf: data)
      held += data.count
      progress(held)
    } catch {  // the disk is full
      failure = error
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let failure = failure ?? ((error as? URLError)?.code == .cancelled ? CancellationError() : error) {
      ended?.resume(throwing: failure)
    } else {
      ended?.resume()
    }
    ended = nil
  }
}

/// A lock file held by one process at a time, the kind Python's engine and Hugging Face's library take.
package struct FileLock {
  private let descriptor: Int32

  package init(_ url: URL) async throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    descriptor = open(url.path, O_RDWR | O_CREAT, 0o644)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
    do {
      while flock(descriptor, LOCK_EX | LOCK_NB) != 0 { try await Task.sleep(nanoseconds: 200_000_000) }
    } catch {
      close(descriptor)
      throw error
    }
  }

  package func release() { close(descriptor) }
}
