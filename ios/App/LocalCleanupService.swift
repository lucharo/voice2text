import Foundation
import SwiftUI
import UIKit
import V2TCleanup
import V2TLocalCleanup
import V2TSpeech
import os

private let log = Logger(subsystem: "es.luischav.v2t", category: "local-cleanup")

/// The cleanup model the user can download in Settings instead of Apple's (#343): whether it is on the device, its
/// download and first load, picking it, deleting it, and the engine `Cleaner` runs through `LocalCleanupHook`.
/// Apple's model stays the default; the downloaded one runs only when picked, or on a device with no Apple
/// Intelligence to use instead.
@MainActor final class LocalCleanupService: ObservableObject {
  static let shared = LocalCleanupService()

  enum Phase: Equatable {
    case idle
    case downloading(Double)
    /// Checking the download and unpacking it.
    case installing
    /// The first load, which compiles the model for the Neural Engine (about 26 s on an iPhone 16 Pro).
    case preparing
    case failed(String)
  }

  @Published private(set) var phase = Phase.idle
  /// Every file the model needs is on the device.
  @Published private(set) var isReady = false { didSet { publishUsable() } }
  /// Bytes it takes on the device, a partial download included.
  @Published private(set) var bytes: Int64 = 0
  /// The user picked it over Apple's model (`Settings.localCleanupPicked`).
  @Published private(set) var picked: Bool
  /// Its last load failed: it is not used, picked or not, until a load succeeds (the user's Try again). Kept for
  /// this launch only.
  @Published private(set) var loadFailed = false { didSet { publishUsable() } }

  let store: LocalCleanupStore
  private let settings: Settings
  private var engine: LocalCleanupEngine?
  private var task: Task<Void, Never>?
  private var memoryWarning: NSObjectProtocol?

  var model: LocalCleanupModel { store.model }

  init(store: LocalCleanupStore = LocalCleanupStore(model: LocalCleanupService.model), settings: Settings = .shared) {
    self.store = store
    self.settings = settings
    picked = settings.localCleanupPicked
    refresh()
    publishUsable()  // also when isReady did not change from its default (a model deleted outside the app)
    // iOS warns before it ends an app for its memory: the model's ~800 MB go first, and load again when next needed
    memoryWarning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.engine?.unload() }
    }
  }

  /// The model to download. A Simulator or test run can point the download at another place, such as the archive
  /// as a file on the Mac (V2T_LOCAL_CLEANUP_URL).
  nonisolated static var model: LocalCleanupModel {
    if let s = ProcessInfo.processInfo.environment["V2T_LOCAL_CLEANUP_URL"], let url = URL(string: s) { return .qwen25.with(url: url) }
    return .qwen25
  }

  /// The cleanup the app runs on a device whose own is `recommendation.cleanup`.
  func cleanup(for recommendation: Recommendation) -> Recommendation.Cleanup {
    switch CleanupEngine.effective(localPicked: picked, appleIntelligence: recommendation.cleanup == .appleIntelligence,
                                   localReady: isReady && !loadFailed) {
    case .localModel: .localModel
    case .appleIntelligence: .appleIntelligence
    case .none: .dictionaryOnly
    }
  }

  /// What tidies dictations, as the user picks it in Settings.
  enum Tidy: CaseIterable {
    case off, apple, faster
    var name: String {
      switch self {
      case .off: "Off"
      case .apple: "Apple Intelligence"
      case .faster: Recommendation.localCleanupName
      }
    }
  }

  /// The one in use, or Faster cleanup from the moment it is picked. Off where nothing can clean.
  func tidy(for recommendation: Recommendation) -> Tidy {
    guard settings.cleanupEnabled else { return .off }
    if picked { return .faster }
    return switch cleanup(for: recommendation) {
    case .appleIntelligence: .apple
    case .localModel: .faster
    case .dictionaryOnly: .off
    }
  }

  func setTidy(_ tidy: Tidy) {
    settings.cleanupEnabled = tidy != .off
    if tidy == .faster { pick() } else { unpick() }
  }

  /// Picks the downloaded model: it runs from the next dictation when it is on the device (loaded now, so a model
  /// that cannot load says so here and Apple's model stays in use), otherwise once its download, which starts now,
  /// has finished.
  func pick() {
    setPicked(true)
    // the download or load of an earlier pick is still stopping (Apple's model was picked in between): start this
    // one once it has, unless the pick has changed again by then
    if let stopping = task, stopping.isCancelled {
      Task {
        await stopping.value
        if picked { isReady ? prepare() : download() }
      }
      return
    }
    if isReady { prepare() } else { download() }
  }

  /// Goes back to Apple's model (or none): stops a download under way (a later one resumes it), drops why the last
  /// one failed and frees the model's memory. Its files stay until deleted.
  func unpick() {
    setPicked(false)
    if case .failed = phase { phase = .idle }
    task?.cancel()
    engine?.unload()
  }

  /// Tells the keyboard whether the model is on the device and loads (`Settings.localCleanupUsable`), so it keeps
  /// Apple's cleanup while the picked model still downloads.
  private func publishUsable() {
    let usable = isReady && !loadFailed
    if settings.localCleanupUsable != usable { settings.localCleanupUsable = usable }
  }

  private func setPicked(_ value: Bool) {
    picked = value
    settings.localCleanupPicked = value
  }

  /// Loads the model ahead of a dictation that will use it (the microphone session warming up), so the first
  /// cleanup does not wait for the load. Not while cleanup is off: then nothing would use its ~800 MB.
  func prewarm(for recommendation: Recommendation) {
    guard isReady, settings.cleanupEnabled, cleanup(for: recommendation) == .localModel, let engine else { return }
    Task {
      do { _ = try await Self.load(engine) } catch is CancellationError {} catch {
        log.error("prewarm failed: \(String(describing: error), privacy: .public)")
        failLoad()
      }
    }
  }

  private static func load(_ engine: LocalCleanupEngine) async throws -> Bool {
    try await ModelLoads.shared.loading { try await engine.load() }
  }

  /// Loads the model on the device, showing it as getting ready; a model that cannot load shows why and gives the
  /// cleanup back to Apple's model (or none). Its first load after a download compiles it for the Neural Engine.
  func prepare() {
    guard task == nil else { return }
    task = Task {
      defer { task = nil }
      phase = .preparing
      do {
        let t0 = ContinuousClock.now
        if try await Self.load(installEngine()) { log.info("loaded in \((ContinuousClock.now - t0).seconds, privacy: .public) s") }
        loadFailed = false
        phase = .idle
      } catch is CancellationError {
        phase = .idle  // Apple's model was picked, or the model deleted, while it loaded
      } catch {
        log.error("load failed: \(String(describing: error), privacy: .public)")
        failLoad()
      }
    }
  }

  /// The download, install or load under way, for tests to wait on.
  var work: Task<Void, Never>? { task }

  /// Downloads, checks and unpacks the model, then loads it once so the Neural Engine compile happens here and not
  /// during a dictation. Cancelling or a failure clears the pick, so Apple's model (or none) stays in use.
  func download() {
    guard task == nil else { return }
    phase = .downloading(0)
    let store = store
    task = Task {
      defer { task = nil; refresh() }
      do {
        let needed = store.spaceNeeded(downloadedBytes: store.downloadedBytes)
        if let free = Self.freeBytes(), free < needed {
          throw Failure.space(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file))
        }
        let percent = OSAllocatedUnfairLock(initialState: -1)
        try await LocalCleanupDownload(store: store) { p in
          // URLSession reports every few kilobytes: pass on each whole percent once
          let whole = Int(p * 100)
          guard percent.withLock({ last in defer { last = whole }; return last != whole }) else { return }
          Task { @MainActor in if case .downloading = self.phase { self.phase = .downloading(p) } }
        }.run()
        phase = .installing
        try await Task.detached(priority: .userInitiated) { try store.install(from: store.archive) }.value
        refresh()
        // Apple's model picked while it unpacked: keep the files for later, but do not load ~800 MB now
        try Task.checkCancellation()
        phase = .preparing
        let t0 = ContinuousClock.now
        do {
          _ = try await Self.load(installEngine())
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          // the model stays on the device: Try again loads it again (prepare)
          log.error("first load failed: \(String(describing: error), privacy: .public)")
          failLoad()
          return
        }
        loadFailed = false
        log.info("first load took \((ContinuousClock.now - t0).seconds, privacy: .public) s")
        phase = .idle
      } catch is CancellationError {
        // whoever cancelled it set the pick (Apple's picked, Cancel, delete), and may have picked it again since
        phase = .idle
      } catch {
        log.error("download failed: \(error.localizedDescription, privacy: .public)")
        phase = .failed(Self.message(for: error))
        setPicked(false)
      }
    }
  }

  /// The model would not load, whichever load it was (picking it, after its download, the mic warming up, or a
  /// dictation): say so in Settings, unpick it (the keyboard reads the pick) and stop using it, so Apple's model (or
  /// none) cleans instead until a Try again loads it.
  private func failLoad() {
    loadFailed = true
    phase = .failed(Self.loadFailedMessage)
    setPicked(false)
  }

  func cancelDownload() {
    setPicked(false)
    task?.cancel()
  }

  /// ModelLoads holds off new loads. Both operations run on the same serial queue, so the read waits for unload.
  func unloadBeforeCacheDeletion() async {
    guard let engine else { return }
    engine.unload()
    _ = await engine.isLoaded()
  }

  /// Deletes the model and any partial download; Apple's model (or none) is used from the next dictation.
  func delete() {
    task?.cancel()
    LocalCleanupHook.run = nil
    engine?.unload()
    engine = nil
    setPicked(false)
    loadFailed = false
    do {
      try store.delete()
      phase = .idle
    } catch {
      phase = .failed("Couldn't delete it: \(error.localizedDescription)")
    }
    refresh()
  }

  private func refresh() {
    isReady = store.isReady
    bytes = store.bytes
    if isReady, engine == nil { installEngine() }
  }

  /// The engine for the model on the device, handed to `Cleaner`.
  @discardableResult
  private func installEngine() -> LocalCleanupEngine {
    if let engine { return engine }
    let e = LocalCleanupEngine(model: store.model, folder: store.folder)
    engine = e
    LocalCleanupHook.run = { [weak self] chunk, mode in
      do {
        // clean() itself can load the model, including after a memory warning.
        let r = try await ModelLoads.shared.loading { try await e.clean(chunk, mode: mode) }
        return (r.text, r.capped)
      } catch LocalCleanupEngine.Failure.loadFailed {
        // a load from a dictation (a recovered one, before any prewarm) failed: the same as any failed load
        await MainActor.run { self?.failLoad() }
        throw LocalCleanupEngine.Failure.loadFailed
      }
    }
    return e
  }

  enum Failure: Error { case space(String) }

  static var loadFailedMessage: String {
    "It couldn't load on this \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"). Try again, or delete it in Advanced and download it again."
  }

  static func message(for error: Error) -> String {
    switch error {
    case Failure.space(let needed): "Not enough space: it needs about \(needed) free while it downloads."
    case let e as LocalizedError where e.errorDescription != nil: e.errorDescription!
    case let e as URLError where e.code == .notConnectedToInternet: "You're offline. Try again when you're connected."
    default: "The download stopped. Try again to carry on."
    }
  }

  static func freeBytes() -> Int64? {
    try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
      .volumeAvailableCapacityForImportantUsage
  }
}
