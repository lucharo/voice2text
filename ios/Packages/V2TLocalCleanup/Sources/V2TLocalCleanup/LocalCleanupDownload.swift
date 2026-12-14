import Foundation
import os

/// Downloads the model's archive into the store, reporting progress. A download that stops part way (an error, or
/// the task cancelled) keeps what URLSession needs to carry on, and the next one resumes from there; when the
/// server cannot resume it (the data is stale, or the signed link it pointed at has expired) it starts again from
/// the beginning, once.
public final class LocalCleanupDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  public enum Failure: Error, Equatable, LocalizedError {
    /// The server answered with this HTTP status instead of the file (404: the model is not published there yet).
    case http(Int)
    public var errorDescription: String? {
      switch self {
      case .http(404): "The model isn't available to download yet."
      case .http(let s): "The download failed (HTTP \(s)). Try again."
      }
    }
  }

  public let store: LocalCleanupStore
  private let progress: @Sendable (Double) -> Void
  private let state = OSAllocatedUnfairLock(initialState: State())
  private struct State {
    var session: URLSession?
    var task: URLSessionDownloadTask?
    var continuation: CheckedContinuation<Void, Error>?
    var resumed = false
    var cancelled = false
    /// Set once the file was moved into place; didCompleteWithError then only ends the run.
    var result: Result<Void, Error>?
  }

  /// `progress` gets the fraction downloaded, 0 to 1, on URLSession's queue.
  public init(store: LocalCleanupStore, progress: @escaping @Sendable (Double) -> Void) {
    self.store = store
    self.progress = progress
  }

  /// Downloads `store.model.url` to `store.archive`. Throws `CancellationError` when the task is cancelled, after
  /// keeping what a later run needs to resume.
  public func run() async throws {
    do {
      try await attempt(resume: true)
    } catch where state.withLock({ $0.resumed }) && Self.restartable(error) {
      try? FileManager.default.removeItem(at: store.resumeData)
      try await attempt(resume: false)
    }
  }

  /// Whether a resumed download that failed so should start again from the beginning: the server answered with an
  /// error page, or refused the resume. Not when it was cancelled or the network is down, which a later try resumes.
  static func restartable(_ error: Error) -> Bool {
    if error is Failure { return true }
    guard let e = error as? URLError else { return false }
    let transient: Set<URLError.Code> = [.cancelled, .notConnectedToInternet, .networkConnectionLost, .timedOut,
                                         .dataNotAllowed, .internationalRoamingOff, .callIsActive]
    return !transient.contains(e.code)
  }

  private func attempt(resume: Bool) async throws {
    try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
    let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    let data = resume ? try? Data(contentsOf: store.resumeData) : nil
    let task = data.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: store.model.url)
    defer { session.finishTasksAndInvalidate() }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        let cancelled = state.withLock { s -> Bool in
          s = State(session: session, task: task, continuation: c, resumed: data != nil, cancelled: s.cancelled)
          return s.cancelled
        }
        if cancelled { finish(.failure(CancellationError())) } else { task.resume() }
      }
    } onCancel: {
      let task = state.withLock { s -> URLSessionDownloadTask? in s.cancelled = true; return s.task }
      // a cancelled run ends only once what the next one resumes from is on disk (this callback comes after
      // didCompleteWithError, which therefore leaves the ending to it)
      task?.cancel(byProducingResumeData: { [store] data in
        if let data { try? data.write(to: store.resumeData, options: .atomic) }
        self.finish(.failure(CancellationError()))
      })
    }
  }

  private func finish(_ result: Result<Void, Error>) {
    let c = state.withLock { s -> CheckedContinuation<Void, Error>? in
      defer { s.continuation = nil }
      return s.continuation
    }
    c?.resume(with: result)
  }

  public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                         totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : store.model.archiveBytes
    progress(min(1, Double(totalBytesWritten) / Double(max(1, total))))
  }

  public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    // the file at `location` is deleted when this returns: move it now
    if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      state.withLock { $0.result = .failure(Failure.http(http.statusCode)) }
      return
    }
    do {
      try? FileManager.default.removeItem(at: store.archive)
      try FileManager.default.moveItem(at: location, to: store.archive)
      try? FileManager.default.removeItem(at: store.resumeData)
      state.withLock { $0.result = .success(()) }
    } catch {
      state.withLock { $0.result = .failure(error) }
    }
  }

  public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let (result, cancelled) = state.withLock { ($0.result, $0.cancelled) }
    if let error {
      // a cancel's resume data is written by the cancel's own callback, which also ends the run: writing it here
      // too could truncate the file just as the next run reads it
      if cancelled && (error as? URLError)?.code == .cancelled { return }
      if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
        try? data.write(to: store.resumeData, options: .atomic)
      }
      finish(.failure(cancelled ? CancellationError() : error))
    } else {
      finish(result ?? .failure(URLError(.unknown)))
    }
  }
}
