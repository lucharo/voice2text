import Testing

@testable import V2TStore

private func settings(_ change: (inout Settings) -> Void) -> Settings {
  var settings = Settings()
  change(&settings)
  return settings
}

@Test func theSettingsNameEverySpeechModel() {
  for model in OfferedSpeech.allCases {
    for name in [model.model, model.name] {
      let offered = settings { ($0.backend, $0.speechModel) = (model.backend, name) }.offeredSpeech
      #expect(offered.model == model && offered.notice == nil)
    }
  }
  #expect(Settings().offeredSpeech.model == .parakeet)
}

@Test(arguments: [
  ("parakeet", "", "Parakeet on MLX"), ("whisper", "", "Whisper"),
  ("parakeet", "littlebearlabs/parakeet-unified-en-0.6b-mlx", "parakeet-unified-en-0.6b-mlx"),
  ("qwen3-asr", "mlx-community/Qwen3-ASR-1.7B-bf16", "Qwen3-ASR-1.7B-bf16"),
])
func parakeetStandsInForASpeechModelThatIsGone(backend: String, model: String, called: String) {
  let offered = settings { ($0.backend, $0.speechModel) = (backend, model) }.offeredSpeech
  #expect(offered.model == .parakeet && offered.notice == "v2t no longer has \(called), so it uses Parakeet v3.")
}

@Test func theSettingsNameEveryCleanupModel() {
  func offered(_ engine: String, _ model: String = "") -> OfferedCleanup? {
    let offered = settings { ($0.cleanupEngine, $0.cleanupModel) = (engine, model) }.offeredCleanup
    return offered.notice == nil ? offered.model : nil
  }
  #expect(offered("mlx") == .v2tSmall)
  for model in OfferedCleanup.onMLX { #expect(offered("mlx", model.name) == model) }
  #expect(offered("apple", "mlx-community/Qwen3.5-4B-4bit") == .apple, "a model left over from another engine")
  #expect(offered("ollama") == .ollama("qwen3:4b-instruct-2507-q4_K_M"))
  #expect(offered("ollama", "me/gemma:2b")?.label == "gemma:2b")

  let gone = settings { $0.cleanupModel = "mlx-community/Qwen2.5-1.5B-Instruct-4bit" }.offeredCleanup
  #expect(gone.model == .v2tSmall && gone.notice == "v2t no longer has Qwen2.5-1.5B-Instruct-4bit, so it uses v2t cleanup 0.8B.")
}

/// The history and the menu go on calling a model what Python calls it.
@Test func pythonCallsThemTheSame() {
  let speech = OfferedSpeech.allCases.filter { $0 != .nano }.map { ($0.name, $0.label) }  // which only Swift has
  let cleanup = (OfferedCleanup.onMLX + [settings { $0.cleanupEngine = "ollama" }.offeredCleanup.model, .apple]).map { ($0.name, $0.label) }
  #expect(Dictionary(uniqueKeysWithValues: speech + cleanup) == Golden.shared.models)
}
