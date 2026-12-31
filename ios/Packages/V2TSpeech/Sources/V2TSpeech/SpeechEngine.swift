import FluidAudio
import Foundation

/// On-device speech to text through FluidAudio on the Neural Engine. The model is fetched once from Hugging
/// Face at a pinned revision, then loaded from the app's own storage; audio never leaves the phone.
public actor SpeechEngine {
  /// The minimum Parakeet accepts even when the recording will fit in one model window.
  public static var minimumInputSamples: Int { ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate) }

  public enum State: Equatable, Sendable {
    case notDownloaded, downloading(Double), loading, ready, failed(String)
    public var isPreparing: Bool {
      switch self {
      case .downloading, .loading: true
      default: false
      }
    }
    public var isFailed: Bool { if case .failed = self { true } else { false } }
  }

  /// Model repositories pinned to the revisions the phone benchmarks used.
  public static let pins = Dictionary(uniqueKeysWithValues: Model.allCases.map { ($0.backend.pin.repository, $0.backend.pin.revision) })

  public let speech: Model
  /// The folder FluidAudio downloads to and loads from, holding one folder per model; nil for FluidAudio's own
  /// default under this app's Application Support.
  public let modelsDirectory: URL?
  private let backend: any SpeechBackend.Type
  private var loaded: (any SpeechBackend)?
  public private(set) var state: State = .notDownloaded
  /// Bumped by unload(): work that awaited across it finds the number changed and drops its result.
  private var generation = 0
  private var languageLoad: (language: String, work: Task<any SpeechBackend, Error>)?
  private var lastUse = ContinuousClock.now
  private var firstDecode = true

  /// `modelsDirectory`: where the model's files live (see `modelsDirectory(appGroup:)` to share them between the
  /// apps of one App Group); nil keeps FluidAudio's default. `ModelStore.forDevice` takes the same folder. A
  /// named folder is kept out of device backups, as the model downloads again on request.
  public init(speech: Model, modelsDirectory: URL? = nil) {
    self.init(speech: speech, backend: speech.backend, modelsDirectory: modelsDirectory)
  }

  init(speech: Model, backend: any SpeechBackend.Type, modelsDirectory: URL?) {
    self.speech = speech
    self.backend = backend
    self.modelsDirectory = modelsDirectory
    ModelRegistry.revisionOverrides = Self.pins
  }

  /// Loads the model, downloading what is missing only when `allowDownload` (the user tapped Download or Try
  /// again). Otherwise FluidAudio runs offline: nothing is fetched, and a damaged copy is reported, never
  /// deleted and downloaded again. `progress` reports `.downloading` only while files actually download.
  public func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (State) -> Void) async throws {
    // deleting the model removes the folder, and with it the folder's exclusion from backups
    if let modelsDirectory { Self.keepOutOfBackups(modelsDirectory) }
    state = .loading
    do {
      loaded = try await load(language: language, allowDownload: allowDownload, progress: progress)
      lastUse = .now
      firstDecode = true
      state = .ready
    } catch {
      state = .failed(error.localizedDescription)
      throw error
    }
  }

  private func load(language: String, allowDownload: Bool, progress: @escaping @Sendable (State) -> Void) async throws -> any SpeechBackend {
    try await ModelLoads.shared.loading { [backend, speech, modelsDirectory] in
      // FluidAudio-wide, so loads must never overlap: the v2t app's DictationService runs one at a time
      ModelHub.offlineMode = !allowDownload
      return try await backend.load(
        from: Self.modelFolder(for: speech, in: modelsDirectory), modelsDirectory: modelsDirectory, language: language,
        allowDownload: allowDownload, progress: progress)
    }
  }

  /// Drops the loaded model, before its files are deleted.
  public func unload() {
    generation += 1  // a language reload already under way must not attach its model afterwards
    loaded = nil
    languageLoad = nil
    state = .notDownloaded
  }

  /// Whether `folder` holds every file the model loads.
  public static func isComplete(_ speech: Model) -> @Sendable (URL) -> Bool { { speech.backend.isComplete(in: $0) } }

  /// Where this model's downloaded files live: FluidAudio's folder for it inside `modelsDirectory`, or inside
  /// FluidAudio's default (`defaultModelsDirectory`) when that is nil.
  public static func modelFolder(for speech: Model, in modelsDirectory: URL? = nil) -> URL {
    // FluidAudio's path for the model's repository, two folders deep for Nemotron and Nano (`MLModelConfigurationUtils.
    // defaultModelsDirectory(for:)`, `AsrModels.defaultCacheDirectory(for: .v3)` at the pinned 7e73ea3)
    (modelsDirectory ?? defaultModelsDirectory).appending(path: speech.backend.repo.folderName, directoryHint: .isDirectory)
  }

  /// FluidAudio's own models folder, under this app's Application Support: where the model lives by default.
  public static var defaultModelsDirectory: URL { MLModelConfigurationUtils.defaultModelsDirectory() }

  /// `FluidAudio/Models` in the container of `appGroup`, an App Group this app belongs to: every app of the group
  /// that passes it downloads the model once and loads the same files. Created and kept out of device backups:
  /// the files download again on request, and Apple's storage guidelines ask for that. Nil when the app is not in
  /// the group.
  public static func modelsDirectory(appGroup: String) -> URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup).map(modelsDirectory(inContainer:))
  }

  static func modelsDirectory(inContainer container: URL) -> URL {
    let models = container.appending(path: "FluidAudio/Models", directoryHint: .isDirectory)
    keepOutOfBackups(models)
    return models
  }

  /// Creates `folder` and excludes it from device backups. On the folder, so it covers every file downloaded into
  /// it later; a failure leaves the files in backups.
  static func keepOutOfBackups(_ folder: URL) {
    var folder = folder
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
  }

  /// Moves this app's download of `speech` from `oldDirectory` (FluidAudio's default) into `modelsDirectory`, and
  /// returns the folder to give `init` and `ModelStore.forDevice`: `modelsDirectory`, or `oldDirectory` while the
  /// move fails and the download there is complete, so a failed move never costs a working model. Call it at every
  /// launch, before the model loads: once the old folder is gone it does nothing, and after an interruption it
  /// carries on (`ModelStore.moveDownload`).
  public static func moveDownload(of speech: Model, into modelsDirectory: URL, from oldDirectory: URL = defaultModelsDirectory) -> URL {
    let old = modelFolder(for: speech, in: oldDirectory)
    do {
      try ModelStore.moveDownload(from: old, to: modelFolder(for: speech, in: modelsDirectory), isComplete: isComplete(speech))
      return modelsDirectory
    } catch {
      return isComplete(speech)(old) ? oldDirectory : modelsDirectory
    }
  }

  /// Most models take any language. A language-specific model may still be loading for a live piece at Done.
  public func isLoaded(for language: String) async -> Bool { loaded?.isLoaded(for: language) == true }

  /// Join a language load already started by a live piece instead of compiling the same model twice.
  public func prepareLanguage(_ language: String) async throws {
    _ = try await model(for: language)
  }

  private func model(for language: String) async throws -> any SpeechBackend {
    guard state == .ready, let loaded else { throw EngineError.notReady }
    if loaded.isLoaded(for: language) { return loaded }
    let started = generation
    let work: Task<any SpeechBackend, Error>
    if let languageLoad, languageLoad.language == language {
      work = languageLoad.work
    } else {
      work = Task {
        guard started == generation else { throw EngineError.notReady }
        return try await load(language: language, allowDownload: false) { _ in }
      }
      languageLoad = (language, work)
    }
    defer { if languageLoad?.work == work { languageLoad = nil } }
    let model = try await work.value
    guard started == generation else { throw EngineError.notReady }
    if languageLoad?.work == work {
      self.loaded = model
      firstDecode = true
      lastUse = .now
    }
    return model
  }

  /// Timing of one prediction, excluding model loading. No audio or text.
  public struct DecodeTiming: Sendable {
    public let first: Bool
    public let idle: Duration
    public let elapsed: Duration
  }

  /// 16 kHz mono samples to text.
  public func transcribe(_ samples: [Float], language: String) async throws -> String {
    try await transcribe(samples, language: language, report: { _ in })
  }

  public func transcribe(_ samples: [Float], language: String, report: @Sendable (DecodeTiming) -> Void) async throws -> String {
    let model = try await model(for: language)
    let start = ContinuousClock.now, first = firstDecode, idle = start - lastUse
    firstDecode = false
    defer {
      let end = ContinuousClock.now
      lastUse = end
      report(DecodeTiming(first: first, idle: idle, elapsed: end - start))
    }
    return try await model.transcribe(samples, language: language)
  }

  /// FluidAudio's repo loads give the download the first half of `fractionCompleted` and compiling the
  /// rest (ProgressReporter, `downloadPhaseWeight: 0.5` at the pinned 7e73ea3), so the bar shows the
  /// download alone; a download by itself is all of it (`downloadShare: 1`). A cached model reports a download of
  /// zero files: nothing to download.
  static func state(for p: DownloadProgress, downloadShare: Double = 0.5) -> State {
    switch p.phase {
    case .listing: .downloading(0)
    case .downloading(_, let total) where total == 0: .loading
    case .downloading: .downloading(min(1, p.fractionCompleted / downloadShare))
    case .compiling: .loading
    }
  }

  public enum EngineError: LocalizedError {
    case notReady
    public var errorDescription: String? { "The speech model is not loaded yet." }
  }
}
