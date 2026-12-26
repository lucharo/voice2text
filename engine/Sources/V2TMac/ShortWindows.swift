import Foundation
import V2TCore

/// A length of audio an encoder can take beside its own 15 s: its name in the file, the longest audio it covers and what it
/// is fed, in frames of 10 ms.
struct ShortWindow {
  let name: String, covers: Int, takes: Int
  static let parakeet = [ShortWindow(name: "w5", covers: 501, takes: 501), ShortWindow(name: "w8", covers: 801, takes: 801)]
  static let bark = [ShortWindow(name: "short8", covers: 801, takes: 1501)]
}

/// Where Parakeet v3's encoder with the shorter windows comes from: it runs on the 15 s encoder's own weights.
/// 0.9.1's v2t/coreml_windows.py wrote them from the 15 s encoder; `short_windows.py` packed what that gave into
/// `short-windows.lzma`, all but the 594 MB of weights, which here are a link to the downloaded ones.
enum ShortWindows {
  /// `coreml_windows.source_fingerprint` of the downloaded encoder: the name of the folder, which Python's engine shares.
  static let fingerprint = "3767d0ed02446d44e241acb9bcb05d7cdf1303423a063de315a2cecd801cc98d"

  /// The encoder with the shorter windows for the models in `models`, made the first time under `root`, v2t's own folder
  /// for models. Nil for another version of the encoder, whose weights it would not fit.
  static func encoder(for models: URL, of model: HubModel = .parakeet, under root: URL) async throws -> URL? {
    let weights = models.appending(path: "Encoder_v2.mlmodelc/weights/weight.bin").resolvingSymlinksInPath()
    for file in model.files where file.path.hasPrefix("Encoder_v2.mlmodelc/") {
      // the weights by their size only: their hash takes a second, and they go with the program
      let isWeights = file.path.hasSuffix("weight.bin"), url = models.appending(path: file.path)
      guard try isWeights ? file.isWhole(at: url) : file.isIntact(at: url) else { return nil }
    }

    let files = FileManager.default
    let folder = root.appending(path: "parakeet-v3-short-windows/\(fingerprint)/Encoder_v2_short.mlmodelc")
    let ready = ["fingerprint", "coremldata.bin", "model.mil", "weights/weight.bin"]
    func isReady() -> Bool { ready.allSatisfy { files.fileExists(atPath: folder.appending(path: $0).path) } }
    if isReady() { return folder }

    // the lock Python's engine takes: whoever comes second must not take the first one's folder away while it is loaded
    let lock = try await FileLock(folder.appendingPathExtension("lock"))
    defer { lock.release() }
    if isReady() { return folder }

    let made = folder.deletingLastPathComponent().appending(path: "\(UUID().uuidString).mlmodelc")
    defer { try? files.removeItem(at: made) }
    for (path, data) in try unpacked() {
      let file = made.appending(path: path)
      try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file)
    }
    try files.createDirectory(at: made.appending(path: "weights"), withIntermediateDirectories: true)
    try files.createSymbolicLink(at: made.appending(path: "weights/weight.bin"), withDestinationURL: weights)
    try Data((fingerprint + "\n").utf8).write(to: made.appending(path: "fingerprint"))
    try? files.removeItem(at: folder)  // half of one, or one whose weights have gone
    try files.moveItem(at: made, to: folder)
    return folder
  }

  /// Refuses where the disk is nearly full. Preparing one window for the Neural Engine writes 1.2 to 1.5 GB at once and
  /// keeps 0.6 GB, which macOS then clears first. `spare` is what macOS says it can give to files it could do without, or nil.
  static func checkRoom(spare: Int64?) throws {
    guard let spare, spare < 1_500_000_000 else { return }
    throw EngineError("the disk is nearly full: macOS can spare \(spare / 1_000_000) MB and preparing a window takes 1500 MB")
  }

  static var spareDisk: Int64? {
    try? URL(filePath: "/Library/Caches").resourceValues(forKeys: [.volumeAvailableCapacityForOpportunisticUsageKey])
      .volumeAvailableCapacityForOpportunisticUsage
  }

  /// The packed files by their paths.
  static func unpacked() throws -> [String: Data] {
    let list = try NSData(data: Data(PackageResources.short_windows_lzma)).decompressed(using: .lzma) as Data
    return try PropertyListDecoder().decode([String: Data].self, from: list)
  }
}
