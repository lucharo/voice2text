import Foundation

/// The cleanup model the app can download: what its archive holds, how big it is, its checksum and where it comes
/// from. There is one model and no catalogue, as for speech.
public struct LocalCleanupModel: Sendable, Equatable {
  /// What the user sees.
  public let displayName: String
  /// The folder at the archive's root, and the model's folder on the device.
  public let folder: String
  /// The compiled models, in the order the cleaner loads them: the embeddings, the FFN chunks (each with an
  /// `infer` and a `prefill` function sharing one KV state), then the LM head.
  public let embeddings: String
  public let chunks: [String]
  public let lmHead: String
  /// The tokenizer and its chat template, read by swift-transformers.
  public let tokenizerFiles: [String]
  /// The download's size in bytes and its SHA-256 (lowercase hex), from ios/tools/local_cleanup/make_archive.sh.
  public let archiveBytes: Int64
  public let sha256: String
  /// Bytes the extracted folder takes, as `du` counts them.
  public let installedBytes: Int64
  /// Where the archive is downloaded from.
  public let url: URL
  /// The context and prefill batch the model was converted with (meta.yaml); the loaded model must match.
  public let contextLength: Int
  public let batchSize: Int

  /// Every file and compiled model the cleaner needs in `folder`.
  public var files: [String] { [embeddings] + chunks + [lmHead] + tokenizerFiles }

  /// The archive's file name, the last part of `url`.
  public var archiveName: String { url.lastPathComponent }

  public func with(url: URL) -> LocalCleanupModel {
    LocalCleanupModel(displayName: displayName, folder: folder, embeddings: embeddings, chunks: chunks, lmHead: lmHead,
                      tokenizerFiles: tokenizerFiles, archiveBytes: archiveBytes, sha256: sha256,
                      installedBytes: installedBytes, url: url, contextLength: contextLength, batchSize: batchSize)
  }

  /// Qwen2.5-0.5B-Instruct (Apache-2.0) converted with ANEMLL 0.3.5: a 768-token context, two 12-layer chunks with
  /// 6-bit palettes, 128-token prefill and a 6-bit LM head split in 16. On an iPhone 16 Pro it cleaned #122's 188
  /// dictations in 1.13 s median against 2.53 s for Apple's model, but left 55% of fillers in against 23% (#343).
  /// Published as a release asset of lucharo/voice2text under the tag `models-qwen25-cleanup-1`.
  public static let qwen25 = LocalCleanupModel(
    displayName: "Qwen2.5 0.5B",
    folder: "qwen25-0.5b-cleanup-ctx768",
    embeddings: "qwen25_embeddings.mlmodelc",
    chunks: ["qwen25_FFN_PF_lut6_chunk_01of02.mlmodelc", "qwen25_FFN_PF_lut6_chunk_02of02.mlmodelc"],
    lmHead: "qwen25_lm_head_lut6.mlmodelc",
    tokenizerFiles: ["tokenizer.json", "tokenizer_config.json", "config.json"],
    archiveBytes: 583_932_956,
    sha256: "006bd7cab13fc6f4be818aaba732d77896d233893c3442658fe53b5d7aff80ce",
    installedBytes: 654_569_472,
    url: URL(string: "https://github.com/lucharo/voice2text/releases/download/models-qwen25-cleanup-1/qwen25-0.5b-cleanup-ctx768.aar")!,
    contextLength: 768,
    batchSize: 128)

  /// The download size in whole MB, for the words the user sees.
  public var downloadMB: Int { Int((Double(archiveBytes) / 1_000_000).rounded()) }
}
