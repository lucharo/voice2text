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

  /// Model repositories pinned to the revisions the phone benchmarks used (checked 2026-11-02; Cohere's 2026-12-22).
  public static let pins = [
    "FluidInference/nemotron-labs-unified-asr-0.6b-coreml": "bd13ddde81d3134719c520845346b3252daf3175",
    "FluidInference/parakeet-tdt-0.6b-v3-coreml": "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe",
    "FluidInference/cohere-transcribe-2.0-nano-coreml": "e7abe35295a4d6e7cea3d8c81655f7223f10b31f",
  ]

  public let speech: Model
  /// The folder FluidAudio downloads to and loads from, holding one folder per model; nil for FluidAudio's own
  /// default under this app's Application Support.
  public let modelsDirectory: URL?
  private var nemotron: UnifiedAsrManager?
  private var nemotronLanguage: NemotronUnifiedLanguage?
  private var parakeet: AsrManager?
  private var cohereNano: CoherePipeline.LoadedModels?
  /// The language given to a model that cannot detect one, when asked for "auto".
  private let mainLanguage: @Sendable () -> String
  public private(set) var state: State = .notDownloaded
  /// Bumped by unload(): work that awaited across it finds the number changed and drops its result.
  private var generation = 0

  /// `modelsDirectory`: where the model's files live (see `modelsDirectory(appGroup:)` to share them between the
  /// apps of one App Group); nil keeps FluidAudio's default. `ModelStore.forDevice` takes the same folder. A
  /// named folder is kept out of device backups, as the model downloads again on request. `mainLanguage`: what
  /// Cohere Nano hears when asked for "auto", since it has to be told the language.
  public init(speech: Model, modelsDirectory: URL? = nil, mainLanguage: @escaping @Sendable () -> String = { "en" }) {
    self.speech = speech
    self.modelsDirectory = modelsDirectory
    self.mainLanguage = mainLanguage
    ModelRegistry.revisionOverrides = Self.pins
  }

  /// Loads the model, downloading what is missing only when `allowDownload` (the user tapped Download or Try
  /// again). Otherwise FluidAudio runs offline: nothing is fetched, and a damaged copy is reported, never
  /// deleted and downloaded again. `progress` reports `.downloading` only while files actually download.
  public func prepare(language: String, allowDownload: Bool, progress: @escaping @Sendable (State) -> Void) async throws {
    // FluidAudio-wide, so preparations must never overlap: the v2t app's DictationService runs one at a time
    ModelHub.offlineMode = !allowDownload
    // deleting the model removes the folder, and with it the folder's exclusion from backups
    if let modelsDirectory { Self.keepOutOfBackups(modelsDirectory) }
    state = .loading
    let handler: ProgressHandler = { p in progress(Self.state(for: p)) }
    do {
      switch speech {
      case .nemotron:
        let lang = Self.nemotronLanguage(language)
        let m = UnifiedAsrManager(config: UnifiedConfig(family: .nemotronMultilingual(lang)), encoderPrecision: .int8)
        // Nemotron takes the folder that holds the model's folder, Parakeet the model's folder itself
        try await m.loadModels(to: modelsDirectory, configuration: nil, progressHandler: handler)
        nemotron = m
        nemotronLanguage = lang
      case .parakeet:
        let models = try await AsrModels.downloadAndLoad(
          to: modelsDirectory.map { Self.modelFolder(for: .parakeet, in: $0) }, version: .v3, encoderPrecision: .int8V2,
          progressHandler: handler)
        let m = AsrManager(config: .default)
        try await m.loadModels(models)
        parakeet = m
      case .cohereNano:
        let folder = Self.modelFolder(for: .cohereNano, in: modelsDirectory)
        if allowDownload, !Self.isComplete(.cohereNano)(folder) {
          // file by file rather than FluidAudio's own set, which adds 55 MB of word timings; the repository's paths
          // start with the precision's folder, the last part of `folder`
          try await ModelHub.download(
            .cohereTranscribe2NanoCoreml, subdirectory: folder.lastPathComponent, to: folder.deletingLastPathComponent(),
            progressHandler: { p in progress(Self.state(for: p, downloadShare: 1)) }, shouldSkip: { !Self.cohereNanoLoads($0) })
        }
        progress(.loading)
        cohereNano = try await CoherePipeline.loadModels(
          encoderDir: folder, decoderDir: folder, vocabDir: folder, model: .transcribe2Nano, wordTimestamps: false)
      }
      state = .ready
    } catch {
      state = .failed(error.localizedDescription)
      throw error
    }
  }

  /// Drops the loaded model, before its files are deleted.
  public func unload() {
    generation += 1  // a language reload already under way must not attach its model afterwards
    nemotron = nil
    nemotronLanguage = nil
    parakeet = nil
    cohereNano = nil
    state = .notDownloaded
  }

  /// Whether `folder` holds every file the model loads (FluidAudio's own lists at the pinned 7e73ea3).
  public static func isComplete(_ speech: Model) -> @Sendable (URL) -> Bool {
    switch speech {
    case .nemotron:
      let family = UnifiedConfig(family: .nemotronMultilingual(.en)).family
      let names = [family.offlineEncoderFile(precision: .int8), family.decoderFile, family.jointDecisionFile, family.vocab]
      return { ModelStore.hasAll(names, in: $0) }
    case .parakeet:
      // modelsExist only checks that the paths exist; also reject half-downloaded bundles
      return { AsrModels.modelsExist(at: $0, version: .v3, encoderPrecision: .int8V2) && ModelStore.allBundlesLoadReady(in: $0) }
    case .cohereNano:
      return { ModelStore.hasAll(cohereNanoFiles, in: $0) }
    }
  }

  /// The files `CoherePipeline.loadModels` picks for Nano without word timings: the encoder whose squares are safe on
  /// every Neural Engine (FluidAudio #1242), and the int8 decoder with the per-window half of its work split off (#1237).
  static let cohereNanoFiles = [
    ModelNames.CohereTranscribe.encoderV3CompiledFile, ModelNames.CohereTranscribe.crossKVCompiledFile,
    ModelNames.CohereTranscribe.decoderCacheExternalV5Int8CompiledFile, ModelNames.CohereTranscribe.vocab,
  ]

  /// Whether a path in Nano's repository ("q8/vocab.json", "q8/<model>/weights/weight.bin") belongs to those files.
  static func cohereNanoLoads(_ path: String) -> Bool {
    let parts = path.split(separator: "/")
    return parts.count > 1 && cohereNanoFiles.contains(String(parts[1]))
  }

  /// Where this model's downloaded files live: FluidAudio's folder for it inside `modelsDirectory`, or inside
  /// FluidAudio's default (`defaultModelsDirectory`) when that is nil.
  public static func modelFolder(for speech: Model, in modelsDirectory: URL? = nil) -> URL {
    // FluidAudio's path for the model's repository, two folders deep for Nemotron and Nano (`MLModelConfigurationUtils.
    // defaultModelsDirectory(for:)`, `AsrModels.defaultCacheDirectory(for: .v3)` at the pinned 7e73ea3)
    let repo: Repo = switch speech {
    case .nemotron: UnifiedConfig(family: .nemotronMultilingual(.en)).family.repo
    case .parakeet: .parakeetV3
    case .cohereNano: .cohereTranscribe2NanoCoreml
    }
    return (modelsDirectory ?? defaultModelsDirectory).appending(path: repo.folderName, directoryHint: .isDirectory)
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

  /// 16 kHz mono samples to text.
  public func transcribe(_ samples: [Float], language: String) async throws -> String {
    switch speech {
    case .nemotron:
      guard state == .ready else { throw EngineError.notReady }  // unloaded (deleted): never reload from files
      let lang = Self.nemotronLanguage(language)
      if lang != nemotronLanguage {
        let started = generation
        // the language prompt is fixed per manager: reload with the new one from the local files, offline
        ModelHub.offlineMode = true
        let m = UnifiedAsrManager(config: UnifiedConfig(family: .nemotronMultilingual(lang)), encoderPrecision: .int8)
        try await m.loadModels(to: modelsDirectory, configuration: nil, progressHandler: nil)
        guard started == generation else { throw EngineError.notReady }  // unloaded meanwhile
        nemotron = m
        nemotronLanguage = lang
      }
      guard let m = nemotron else { throw EngineError.notReady }
      return try await m.transcribe(samples)
    case .parakeet:
      guard let m = parakeet else { throw EngineError.notReady }
      var st = TdtDecoderState.make()
      return try await m.transcribe(samples, decoderState: &st).text
    case .cohereNano:
      guard let m = cohereNano else { throw EngineError.notReady }
      let lang = CohereAsrConfig.Language(rawValue: language == "auto" ? mainLanguage() : language) ?? .english
      // verbatim, as the other models write: its clean mode, which leaves out fillers and repeats, did worse on the
      // maintainer's own dictations (internal/faq-evidence.md)
      return try await CoherePipeline().transcribeLong(
        audio: samples, models: m, language: lang, transcriptMode: .verbatim, skipSilentWindows: true).text
    }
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

  /// "auto" lets Nemotron pick, which measured slightly worse on Spanish (FLEURS 3.60% vs 3.38% told, #85).
  static func nemotronLanguage(_ code: String) -> NemotronUnifiedLanguage {
    NemotronUnifiedLanguage(rawValue: code) ?? .en
  }
}
