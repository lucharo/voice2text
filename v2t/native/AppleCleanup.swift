import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// Apple's on-device model (Apple Intelligence) as a Mac cleanup choice (#129). The engine runs it; the app only asks
// whether it can, to show its row. FoundationModels needs macOS 26 and this app runs from macOS 14, so every use is behind
// `#if canImport` (an older SDK builds without it) and `#available` (the framework is weak-linked).

/// Whether Apple's on-device model can run on this Mac.
enum AppleIntelligence {
    /// "available", or why not: the model's own reason (`deviceNotEligible`, `appleIntelligenceNotEnabled`,
    /// `modelNotReady`), "needs macOS 26", or "built without FoundationModels".
    static var availability: String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return "available"
            case .unavailable(let reason): return "\(reason)"
            @unknown default: return "unavailable"
            }
        }
        return "needs macOS 26"
        #else
        return "built without FoundationModels"
        #endif
    }

    static var isAvailable: Bool { availability == "available" }
}

/// The Cleanup picker's rows, as `v2t config --json` lists them under `models.cleanup`, filtered for this Mac.
enum CleanupRows {
    /// What a row's `requires` names when it runs only with Apple Intelligence on.
    static let appleIntelligence = "apple-intelligence"

    /// `rows` without the ones that need Apple Intelligence when it is unavailable (`availability` says why),
    /// except the one in use: it stays, ticked but not pickable, with the reason as its note, so the picker
    /// still says what config.toml asks for.
    static func visible(_ rows: [[String: Any]], availability: String) -> [[String: Any]] {
        guard availability != "available" else { return rows }
        return rows.compactMap { row in
            guard row["requires"] as? String == appleIntelligence else { return row }
            guard row["current"] as? Bool == true || row["chosen"] as? Bool == true else { return nil }
            var kept = row
            kept["available"] = false
            kept["note"] = "Apple Intelligence unavailable: \(availability)"
            return kept
        }
    }

    /// `models` (the `models` section of `v2t config --json`) with its cleanup rows filtered by `visible`.
    static func filtered(_ models: [String: Any], availability: () -> String) -> [String: Any] {
        guard let rows = models["cleanup"] as? [[String: Any]],
              rows.contains(where: { $0["requires"] as? String == appleIntelligence }) else { return models }
        var out = models
        out["cleanup"] = visible(rows, availability: availability())
        return out
    }
}
