import Darwin
import Foundation

/// Speech and Faster cleanup use the same Core ML cache. Count loads across suspension points (including
/// language changes and lazy loads). Only the first load can clear finished copies, before letting Core ML in.
public actor ModelLoads {
  public static let shared = ModelLoads(cache: ModelStore.compiledCopies)
  private let cutoff: Date
  private let cache: URL
  private let path: String
  private let defaults: UserDefaults
  private static let installKey = "V2TSpeech.compiledCopies.install"
  private(set) var since: Date?
  private var removed = Tidy()
  private var active = 0
  private(set) var scheduled = false
  private(set) var deleting = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  /// Both passes' freed bytes, and the number of finished bundles cleared before loading.
  public struct Tidy: Sendable {
    public internal(set) var bytes: Int64 = 0
    public internal(set) var finished = 0
    var replaced = false
  }

  init(cache: URL, path: String = Bundle.main.bundleURL.path, suite: String? = nil, now: Date = Date()) {
    self.cache = cache
    self.path = path
    defaults = suite.map { UserDefaults(suiteName: $0)! } ?? .standard
    cutoff = now
  }

  /// The app and keyboard each use their own defaults and cache, not the App Group. Only a matching path
  /// can carry a mark across launches. Consume it synchronously before even a cleanup prewarm can load.
  private func start() {
    let record = defaults.dictionary(forKey: Self.installKey)
    let saved = record?["path"] as? String == path ? record?["since"] as? Date : nil
    since = saved ?? cutoff
    if let saved {
      guard record?["replaced"] as? Bool == true else { return }
      removed = ModelStore.tidyCompiledCopies(in: cache, runningBuild: Self.runningBuild(), pass: .beforeFirstLoad(saved))
    }
    remember(replaced: false)
  }

  private func remember(replaced: Bool) {
    guard let since else { return }
    let record: [String: Any] = ["path": path, "since": since, "replaced": replaced]
    defaults.set(record, forKey: Self.installKey)
  }

  private func wait() async { await withCheckedContinuation { waiting.append($0) } }
  private func wake() { for task in waiting { task.resume() }; waiting.removeAll() }

  public func loading<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
    while deleting { await wait() }
    if since == nil { start() }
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
  public func tidyOnce(_ store: ModelStore) async -> Tidy {
    guard !scheduled, let since, store.compiled?.standardizedFileURL.path == cache.standardizedFileURL.path else { return Tidy() }
    scheduled = true
    // Another load can start between the resume and our next turn on this actor.
    while active > 0 || deleting { await wait() }
    let result = ModelStore.tidyCompiledCopies(in: cache, shared: store.shared, runningBuild: Self.runningBuild(),
                                              pass: .afterLoad(cutoff: cutoff, since: since))
    if result.replaced { remember(replaced: true) }
    removed.bytes += result.bytes
    return removed
  }

  /// The build number (e.g. 26B131), not the marketing version or the Darwin kernel release.
  static func runningBuild() -> String? {
#if targetEnvironment(simulator)
    return ProcessInfo.processInfo.environment["SIMULATOR_RUNTIME_BUILD_VERSION"]  // kern.osversion is the Mac's there
#else
    var size = 0
    guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var bytes = [UInt8](repeating: 0, count: size)
    guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0, size == bytes.count, bytes.last == 0 else { return nil }
    return String(bytes: bytes.dropLast(), encoding: .utf8)
#endif
  }
}
