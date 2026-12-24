import Foundation
import V2TCore
import V2TDictation
import V2TMLXCleanup
import V2TMLXSpeech
import V2TMac
import V2TStore

/// The models v2t offers, each downloaded and loaded when it is first chosen.
struct Shelf: Models {
  private let folder: StoreFolder
  init(in folder: StoreFolder) { self.folder = folder }

  func speech(for settings: Settings) -> ModelChoice<any SpeechModel> {
    let (offered, notice) = settings.offeredSpeech, models = folder.home.appendingPathComponent("models", isDirectory: true)
    return ModelChoice(
      offered.name, label: offered.label, previews: offered != .qwen, notice: notice,
      needs: offered == .bark && !hasMacOS15 ? "needs macOS 15" : nil,
      files: {
        switch offered {
        case .parakeet: Parakeet.files
        case .bark: Parakeet.barkFiles(under: models)
        case .qwen: HubCache().files(of: .qwenASR)
        case .nano: CohereNano.files
        }
      },
      wake: { model in
        guard let parakeet = model as? Parakeet, let time = try? await parakeet.warmIfIdle() else { return }
        log("The speech model had not run for a while: woken in \(time)")
      },
      load: {
        switch offered {
        case .parakeet: return withShortWindows(try await Parakeet(models: Parakeet.folder()), in: models)
        case .bark:
          guard #available(macOS 15, *) else { throw EngineError("Bark 3.0 Pro needs macOS 15 or later") }
          return withShortWindows(try await Parakeet(bark: Parakeet.barkFolder(under: models)), in: models)
        case .qwen: return try await QwenSpeech(model: HubCache().download(.qwenASR))
        case .nano: return try await CohereNano()
        }
      })
  }

  func cleanup(for settings: Settings) -> ModelChoice<any CleanupModel> {
    let (offered, notice) = settings.offeredCleanup, folder = folder, files: HubModel
    switch offered {
    case .v2tSmall: files = .v2tCleanup
    case .qwenSmall: files = .qwen35
    case .qwenMiddle: files = .qwen35_2B
    case .qwenLarge: files = .qwen35_4B
    case .ollama(let tag):
      let id = "\(offered.name) at \(settings.ollamaURL)"
      return ModelChoice(offered.name, label: offered.label, notice: notice, id: id) {
        guard let server = URL(string: settings.ollamaURL) else { throw EngineError("ollama.url is not an address: \(settings.ollamaURL)") }
        return OllamaCleanup(model: tag, server: server)
      }
    case .apple:
      return ModelChoice(offered.name, label: offered.label, notice: notice) {
        guard #available(macOS 26, *) else { throw EngineError("Apple Intelligence needs macOS 26 or later") }
        return try AppleCleanup()
      }
    }
    return ModelChoice(
      offered.name, label: offered.label, notice: notice,
      files: { HubCache().files(of: files) },
      wake: { _ = await ($0 as? MLXCleanup)?.bringBack() },
      load: {
        let model = try await MLXCleanup(model: HubCache().download(files))
        try await model.prepare(mode: settings.cleanupMode, vocabulary: (try? UserDictionary.read(in: folder))?.terms ?? [])
        return model
      })
  }
}

private var hasMacOS15: Bool { if #available(macOS 15, *) { true } else { false } }

/// The shorter windows make a short dictation quicker. macOS can take a minute to prepare them, so they come once the model
/// is in use, and stop coming once it is not: another model may need its memory.
private func withShortWindows(_ model: Parakeet, in models: URL) -> Parakeet {
  let used: @Sendable () -> Parakeet? = { [weak model] in model }
  Task.detached(priority: .utility) {
    do { try await Parakeet.addShortWindows(to: used, under: models) } catch {
      log("Dictations go on without the shorter windows: \(error)")
    }
  }
  return model
}
