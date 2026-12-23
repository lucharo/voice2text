import Foundation
import V2TCleanup

/// What a cleanup model wrote for one chunk. `limited`: it was still writing at its limit, so it was looping.
public struct CleanupReply: Equatable, Sendable {
  public let text: String, limited: Bool
  public init(_ text: String, limited: Bool = false) { (self.text, self.limited) = (text, limited) }
}

/// A language model that cleans dictations, ready to use.
public protocol CleanupModel: Sendable {
  /// The most words it is given at once.
  var chunkWords: Int { get }
  /// The model's own words for one chunk; `clean` holds them to what was said.
  func reply(to chunk: String, mode: CleanupMode, vocabulary: [String]) async throws -> CleanupReply
}

/// What `clean` did, in chunks and words. A limited, guarded or failed chunk keeps the words as heard.
public struct CleanupReport: Equatable, Sendable {
  public var chunks = 0, limited = 0, guarded = 0, failed = 0
  public var words = SpokenWordCounts()

  public init(chunks: Int = 0, limited: Int = 0, guarded: Int = 0, failed: Int = 0, words: SpokenWordCounts = SpokenWordCounts()) {
    (self.chunks, self.limited, self.guarded, self.failed, self.words) = (chunks, limited, guarded, failed, words)
  }

  public static func += (all: inout CleanupReport, part: CleanupReport) {
    all.chunks += part.chunks
    all.limited += part.limited
    all.guarded += part.guarded
    all.failed += part.failed
    all.words += part.words
  }
}

extension SpokenWordCounts {
  static func += (all: inout SpokenWordCounts, part: SpokenWordCounts) {
    all.restored += part.restored
    all.reverted += part.reverted
    all.removed += part.removed
  }
}

extension CleanupModel {
  public var chunkWords: Int { V2TCleanup.chunkWords }

  /// The dictation cleaned chunk by chunk, each held to the length guard and, in casual mode, to the words that were
  /// said (`_ChunkedCleanup` in v2t/backends.py). Once the task is cancelled the model is not asked again.
  public func clean(
    _ text: String, mode: CleanupMode, vocabulary: [String] = []
  ) async -> (text: String, report: CleanupReport) {
    var parts: [String] = [], report = CleanupReport()
    for chunk in chunkText(text, maxWords: chunkWords) {
      report.chunks += 1
      guard !Task.isCancelled, let reply = try? await reply(to: chunk, mode: mode, vocabulary: vocabulary) else {
        report.failed += 1
        parts.append(chunk)
        continue
      }
      let written = reply.text.trimmingCharacters(in: .whitespacesAndNewlines), casual = mode == .casual
      if reply.limited {
        report.limited += 1
        parts.append(chunk)
      } else if written.isEmpty || !withinLengthGuard(raw: chunk, clean: written, mode: mode, disfluencies: casual) {
        report.guarded += 1
        parts.append(chunk)
      } else if casual {
        let kept = keepSpokenWords(raw: chunk, clean: written, vocabulary: vocabulary, disfluencies: true)
        parts.append(kept.text)
        report.words += kept.counts
      } else {
        parts.append(written)
      }
    }
    return (parts.joined(separator: " "), report)
  }
}
