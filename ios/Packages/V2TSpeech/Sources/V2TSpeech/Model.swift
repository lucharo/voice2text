import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

extension SpeechEngine {
  /// The speech model a device runs. Each hardware class has one default, grounded in what was measured on an
  /// iPhone 16 Pro (#52, #85, #67) and on FluidAudio's known limits. The v2t app's `Recommendation` adds the other
  /// model it offers, the cleanup, the tier and the words the user sees.
  public enum Model: String, Sendable, CaseIterable {
    case nemotron, parakeet, cohereNano

    /// Cohere Transcribe 2 Nano on Apple Intelligence-compatible devices, for fewer mistakes than Nemotron, the default
    /// before it; Parakeet on the rest, because neither has run on an earlier chip, and FluidAudio reports its int8
    /// Unified encoders (Nemotron's kind) failing to load on the A16 (FluidAudio #828).
    public static func forDevice(appleIntelligenceCompatible: Bool) -> Model {
      appleIntelligenceCompatible ? .cohereNano : .parakeet
    }

    /// The model this device runs, from Apple's own Apple Intelligence eligibility check.
    public static var forThisDevice: Model { forDevice(appleIntelligenceCompatible: AppleIntelligenceStatus.current.compatible) }

    /// The model itself, and all that is particular to it.
    var backend: any SpeechBackend.Type {
      switch self {
      case .nemotron: NemotronBackend.self
      case .parakeet: ParakeetBackend.self
      case .cohereNano: CohereNanoBackend.self
      }
    }

    public var displayName: String { backend.displayName }
    public var downloadMB: Int { backend.downloadMB }
    /// The memory loading it adds to the process, in MB, measured on an iPhone 16 Pro.
    public var memoryMB: Int { backend.memoryMB }
  }
}

/// Apple Intelligence on this device, read from Apple's own runtime check so the model choice needs no device table.
public struct AppleIntelligenceStatus: Equatable, Sendable {
  /// Apple Intelligence's on-device model is available now.
  public var available: Bool
  /// An Apple Intelligence-compatible device (apple.com/apple-intelligence, 2026-11-02: iPhone 15 Pro and Pro Max,
  /// the iPhone 16 and 17 families, 18 Pro and Pro Max, 16e, 17e, Air and Duo; A17 Pro chips and later), whether or
  /// not the user has turned it on. SystemLanguageModel reports `.deviceNotEligible` for every other one.
  public var compatible: Bool

  public init(available: Bool, compatible: Bool) {
    self.available = available
    self.compatible = compatible
  }

  public static var current: AppleIntelligenceStatus {
    var status = AppleIntelligenceStatus(available: false, compatible: false)
    #if canImport(FoundationModels)
    guard #available(macOS 26, *) else { return status }
    switch SystemLanguageModel.default.availability {
    case .available: status = .init(available: true, compatible: true)
    case .unavailable(.deviceNotEligible): break
    case .unavailable: status.compatible = true  // not turned on, model still downloading, or language not supported
    }
    #endif
    return status
  }
}
