import Darwin
import Foundation

/// Speech and Faster cleanup use the same Core ML cache. Count loads across suspension points (including
/// language changes and lazy loads); the synchronous removal runs on this actor only when the last one ends.
public actor ModelLoads {
  public static let shared = ModelLoads()
  private let cutoff = Date()  // first access precedes the first load, even if that load fails
  private var active = 0
  private(set) var scheduled = false
  private(set) var deleting = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  private func wait() async { await withCheckedContinuation { waiting.append($0) } }
  private func wake() { for task in waiting { task.resume() }; waiting.removeAll() }

  public func loading<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
    while deleting { await wait() }
    active += 1
    defer {
      active -= 1
      if active == 0 { wake() }
    }
    return try await work()
  }

  /// Manual Delete also removes finished copies. Keep new loads out until the last user has released them
  /// and the cache is gone, including while the cleanup engine's queue drains.
  public func delete(_ store: ModelStore, unloadCleanup: @Sendable () async -> Void) async throws {
    while deleting { await wait() }
    deleting = true
    defer { deleting = false; wake() }
    while active > 0 { await wait() }
    await unloadCleanup()
    try store.delete()
  }

  /// Called from a background task after a successful speech load, never awaited by the load itself.
  public func tidyOnce(_ store: ModelStore) async -> Int64 {
    guard !scheduled, store.compiled != nil else { return 0 }
    scheduled = true
    // Another load can start between the resume and our next turn on this actor.
    while active > 0 || deleting { await wait() }
    return store.tidyCompiledCopies(before: cutoff, runningBuild: Self.runningBuild())
  }

  /// The build number (e.g. 26B131), not the marketing version or the Darwin kernel release.
  static func runningBuild() -> String? {
    var size = 0
    guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var bytes = [UInt8](repeating: 0, count: size)
    guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0, size == bytes.count, bytes.last == 0 else { return nil }
    return String(bytes: bytes.dropLast(), encoding: .utf8)
  }
}
