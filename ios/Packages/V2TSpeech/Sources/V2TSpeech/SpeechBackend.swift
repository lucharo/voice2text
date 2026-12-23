import FluidAudio
import Foundation

/// One speech model: everything about it that differs from the next, in one file. `SpeechEngine`, `ModelStore`, the app
/// and the keyboard know models only through this, so a new one is a type of this kind and a case in
/// `SpeechEngine.Model`. A value is the loaded model.
protocol SpeechBackend: Sendable {
  /// The name the user sees.
  static var displayName: String { get }
  static var downloadMB: Int { get }
  /// The memory loading it adds to the process, in MB, measured on a phone. The keyboard, which iOS ends when it uses
  /// too much, runs every model this leaves room for.
  static var memoryMB: Int { get }
  /// Its Hugging Face repository, and the revision the phone benchmarks used.
  static var pin: (repository: String, revision: String) { get }
  /// FluidAudio's entry for the repository, which names the folder its files go in.
  static var repo: Repo { get }
  /// Whether `folder` holds every file `load` reads.
  static func isComplete(in folder: URL) -> Bool

  /// Loads the model from `folder`, its own folder inside `modelsDirectory` (nil: FluidAudio's default), downloading
  /// what is missing first only when `allowDownload`.
  static func load(from folder: URL, modelsDirectory: URL?, language: String, allowDownload: Bool,
                   progress: @escaping @Sendable (SpeechEngine.State) -> Void) async throws -> Self
  /// Whether it can transcribe `language` as loaded; if not, the engine loads it again for that language.
  func isLoaded(for language: String) -> Bool
  /// 16 kHz mono samples to text.
  func transcribe(_ samples: [Float], language: String) async throws -> String
}

extension SpeechBackend {
  func isLoaded(for language: String) -> Bool { true }
}
