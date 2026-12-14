import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// Apple's on-device model (Apple Intelligence) as a Mac cleanup choice (#129).
//
// The engine is Python and cannot call FoundationModels, so this app's own executable doubles as the helper:
// `Voice2Text --apple-cleanup` reads one JSON request per line on stdin and answers one JSON line per request on
// stdout. The engine (v2t/backends.py, AppleCleanup) builds the prompt from its own cleanup prompt, the one source
// of truth, and applies the same length guard and keep-spoken-words rules as for the other cleanup models; the
// helper only runs the model, set up as the iPhone app's Cleaner.swift and utils/mac_afm: the permissive content
// guardrails, greedy decoding, a new session per chunk, at most `max_tokens`, 30 s per chunk.
//
//   first line out: {"ready": true}, or {"unavailable": "<reason>"} and exit 3
//   request:        {"instructions": "...", "prompt": "...", "max_tokens": 360}
//   answer:         {"text": "...", "seconds": 1.19}, or {"error": "timeout30s" | "<what failed>"}
//
// FoundationModels needs macOS 26 and this app runs from macOS 13, so every use is behind `#if canImport` (an
// older SDK builds without it) and `#available` (the framework is weak-linked).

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

/// The `--apple-cleanup` helper's loop, with the model passed in so tests can stand in for it.
struct AppleCleanupServer {
    typealias Respond = @Sendable (_ instructions: String, _ prompt: String, _ maxTokens: Int) async throws -> String

    let respond: Respond
    var timeout: Duration = .seconds(30)

    struct TimedOut: Error {}

    /// One answer line (no newline) for one request line.
    func answer(_ line: String) async -> String {
        guard let data = line.data(using: .utf8),
              let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instructions = request["instructions"] as? String, let prompt = request["prompt"] as? String,
              let maxTokens = request["max_tokens"] as? Int, maxTokens > 0
        else { return Self.json(["error": "bad request: needs instructions, prompt and max_tokens"]) }
        let started = ContinuousClock.now
        let respond = self.respond
        let timeout = self.timeout
        do {
            let text = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { try await respond(instructions, prompt, maxTokens) }
                group.addTask { try await Task.sleep(for: timeout); throw TimedOut() }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
            let elapsed = ContinuousClock.now - started
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            return Self.json(["text": text, "seconds": (seconds * 1000).rounded() / 1000])
        } catch is TimedOut {
            return Self.json(["error": "timeout\(timeout.components.seconds)s"])
        } catch {
            return Self.json(["error": "\(error)"])
        }
    }

    /// Answers every line of `input` in turn, writing each answer as it is ready.
    func serve(lines input: () -> String?, write: (String) -> Void) async {
        while let line = input() {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            write(await answer(line))
        }
    }

    static func json(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// `Voice2Text --apple-cleanup`: says whether the model can run, then answers stdin until it closes.
    static func runMain() -> Never {
        func emit(_ line: String) {
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }
        let availability = AppleIntelligence.availability
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), availability == "available" {
            let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
            let server = AppleCleanupServer { instructions, prompt, maxTokens in
                let session = LanguageModelSession(model: model, instructions: instructions)
                let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: maxTokens)
                return try await session.respond(to: prompt, options: options).content
            }
            emit(json(["ready": true]))
            Task {
                await server.serve(lines: { readLine() }, write: emit)
                exit(0)
            }
            dispatchMain()
        }
        #endif
        emit(json(["unavailable": availability]))
        exit(3)
    }
}
