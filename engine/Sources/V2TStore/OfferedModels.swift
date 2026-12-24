/// The speech models v2t offers. The settings name one with `transcription.backend` and `transcription.model`.
public enum OfferedSpeech: CaseIterable, Sendable {
  case parakeet, qwen, nano, bark

  public var backend: String {
    switch self {
    case .parakeet, .bark: "parakeet-coreml"
    case .qwen: "qwen3-asr"
    case .nano: "cohere-nano"
    }
  }
  /// What `transcription.model` says; blank for its backend's default.
  public var model: String { self == .bark ? name : "" }
  /// Its full name, which the history keeps.
  public var name: String {
    switch self {
    case .parakeet: "FluidInference/parakeet-tdt-0.6b-v3-coreml"
    case .qwen: "mlx-community/Qwen3-ASR-1.7B-8bit"
    case .nano: "FluidInference/cohere-transcribe-2.0-nano-coreml"
    case .bark: "ConwayResearch/Underdog-Bark-3.0-Pro"
    }
  }
  /// What the model pickers call it.
  public var title: String {
    switch self {
    case .parakeet: "Parakeet v3 (default)"  // the app looks for this ending
    case .qwen: "Qwen3-ASR 1.7B"
    case .nano: "Cohere Nano"
    case .bark: "Bark 3.0 Pro · English only"
    }
  }
  /// Its short name, for the menu and the log.
  public var label: String {
    switch self {
    case .parakeet: "parakeet-v3-coreml"
    case .qwen: "qwen3-asr"
    case .nano: "cohere-nano"
    case .bark: "bark-3.0-pro"
    }
  }
}

/// The models v2t offers to clean dictations. The settings name one with `cleanup.engine` and `cleanup.model`.
public enum OfferedCleanup: Equatable, Sendable {
  /// v2t's own: Qwen3.5 0.8B fine-tuned for its casual cleanup, the default (`MLX_CLEANUP_DEFAULT` in v2t/backends.py).
  case v2tSmall, qwenSmall, qwenMiddle, qwenLarge, apple
  /// One the user's own Ollama has, by its tag there.
  case ollama(String)

  static let onMLX = [v2tSmall, qwenSmall, qwenMiddle, qwenLarge]
  fileprivate static let ollamaDefault = ollama("qwen3:4b-instruct-2507-q4_K_M")
  /// Those the pickers list.
  public static let all = onMLX + [ollamaDefault, apple]

  /// What `cleanup.engine` says.
  public var engine: String {
    switch self {
    case .apple: "apple"
    case .ollama: "ollama"
    default: "mlx"
    }
  }
  /// What `cleanup.model` says; blank for its engine's default.
  public var model: String { self == .v2tSmall || self == .apple || self == Self.ollamaDefault ? "" : name }

  /// Its full name, which the history keeps.
  public var name: String {
    switch self {
    case .v2tSmall: "lucharo/v2t-cleanup-0.8B-4bit"
    case .qwenSmall: "mlx-community/Qwen3.5-0.8B-4bit"
    case .qwenMiddle: "mlx-community/Qwen3.5-2B-4bit"
    case .qwenLarge: "mlx-community/Qwen3.5-4B-4bit"
    case .apple: "apple-intelligence"
    case .ollama(let tag): tag
    }
  }
  /// What the model pickers call it.
  public var title: String {
    switch self {
    case .v2tSmall: "v2t cleanup 0.8B (default)"
    case .qwenSmall: "Qwen3.5 0.8B"
    case .qwenMiddle: "Qwen3.5 2B"
    case .qwenLarge: "Qwen3.5 4B"
    case .apple: "Apple Intelligence (on this Mac)"
    case .ollama: "Ollama · \(label)"
    }
  }
  /// Its short name, for the menu and the log.
  public var label: String {
    switch self {
    case .v2tSmall: "v2t-cleanup-0.8B"
    case .qwenSmall: "Qwen3.5-0.8B"
    case .qwenMiddle: "Qwen3.5-2B"
    case .qwenLarge: "Qwen3.5-4B"
    case .apple: "Apple Intelligence"
    case .ollama("qwen3:4b-instruct-2507"), .ollama("qwen3:4b-instruct-2507-q4_K_M"): "qwen3:4b"
    case .ollama(let tag): tag.split(separator: "/").last.map(String.init) ?? tag
    }
  }
}

extension Settings {
  /// The speech model to use, and what to tell a user whose settings name one v2t no longer has.
  public var offeredSpeech: (model: OfferedSpeech, notice: String?) {
    let isMeant = { (offered: OfferedSpeech) in
      offered.backend == backend && (offered.model == speechModel || offered.name == speechModel)
    }
    if let model = OfferedSpeech.allCases.first(where: isMeant) { return (model, nil) }
    let left = ["parakeet": "Parakeet on MLX", "whisper": "Whisper"]
    return (.parakeet, Self.notice(speechModel.isEmpty ? left[backend] ?? backend : speechModel, instead: "Parakeet v3"))
  }

  /// The same for cleanup.
  public var offeredCleanup: (model: OfferedCleanup, notice: String?) {
    switch cleanupEngine {
    case "apple": return (.apple, nil)
    case "ollama": return (cleanupModel.isEmpty ? OfferedCleanup.ollamaDefault : .ollama(cleanupModel), nil)
    default:
      if cleanupModel.isEmpty { return (.v2tSmall, nil) }
      if let model = OfferedCleanup.onMLX.first(where: { $0.name == cleanupModel }) { return (model, nil) }
      return (.v2tSmall, Self.notice(cleanupModel, instead: "v2t cleanup 0.8B"))
    }
  }

  private static func notice(_ asked: String, instead: String) -> String {
    let short = asked.split(separator: "/").last ?? ""
    return "v2t no longer has \(short), so it uses \(instead)."
  }
}
