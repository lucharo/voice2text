import Foundation
import Testing
import V2TCore

@testable import V2TMac

/// A made-up model: only the two files of its encoder that matter here.
private let model = HubModel(
  repo: "someone/a-model", revision: "abc123",
  files: [
    .init("Encoder_v2.mlmodelc/model.mil", 6, "ce013625030ba8dba906f756967f9e9ca394464a"),  // git hash-object, of "hello\n"
    .init("Encoder_v2.mlmodelc/weights/weight.bin", 4, "not read"),
  ])

private func withModel(_ name: String = #function, program: String = "hello\n", _ body: (_ models: URL, _ root: URL) async throws -> Void) async throws {
  let folder = FileManager.default.temporaryDirectory.appending(path: "v2t-short-windows-\(name.prefix { $0 != "(" })")
  try? FileManager.default.removeItem(at: folder)
  defer { try? FileManager.default.removeItem(at: folder) }
  let encoder = folder.appending(path: "models/Encoder_v2.mlmodelc")
  try FileManager.default.createDirectory(at: encoder.appending(path: "weights"), withIntermediateDirectories: true)
  try Data(program.utf8).write(to: encoder.appending(path: "model.mil"))
  try Data("1234".utf8).write(to: encoder.appending(path: "weights/weight.bin"))
  try await body(folder.appending(path: "models"), folder.appending(path: "v2t"))
}

@Test func makesTheShorterWindowsOnceOverTheDownloadedWeights() async throws {
  try await withModel { models, root in
    let made = try #require(try await ShortWindows.encoder(for: models, of: model, under: root)), files = FileManager.default
    #expect(made.path.hasSuffix("v2t/parakeet-v3-short-windows/\(ShortWindows.fingerprint)/Encoder_v2_short.mlmodelc"))
    #expect(try files.subpathsOfDirectory(atPath: made.path).sorted() == [
      "analytics", "analytics/coremldata.bin", "coremldata.bin", "fingerprint", "model.mil", "weights", "weights/weight.bin",
    ])
    #expect(try String(contentsOf: made.appending(path: "fingerprint"), encoding: .utf8) == ShortWindows.fingerprint + "\n")
    let program = try String(contentsOf: made.appending(path: "model.mil"), encoding: .utf8)
    for window in ShortWindow.parakeet {
      #expect(program.contains("func \(window.name)<ios18>(tensor<fp32, [1, 128, \(window.takes)]> mel"))
    }
    let weights = made.appending(path: "weights/weight.bin")
    #expect(try Data(contentsOf: weights) == Data("1234".utf8))
    #expect(try files.contentsOfDirectory(atPath: made.deletingLastPathComponent().path).sorted() == [
      "Encoder_v2_short.mlmodelc", "Encoder_v2_short.mlmodelc.lock",
    ])

    // kept as it is while it is whole
    try Data("mine".utf8).write(to: made.appending(path: "coremldata.bin"))
    #expect(try await ShortWindows.encoder(for: models, of: model, under: root) == made)
    #expect(try Data(contentsOf: made.appending(path: "coremldata.bin")) == Data("mine".utf8))

    // made again once the weights it points at have gone
    try files.removeItem(at: weights)
    try files.createSymbolicLink(atPath: weights.path, withDestinationPath: "/nowhere")
    #expect(try await ShortWindows.encoder(for: models, of: model, under: root) == made)
    #expect(try Data(contentsOf: weights) == Data("1234".utf8))
  }
}

@Test func takesWhatAnotherProcessMadeMeanwhile() async throws {
  try await withModel { models, root in
    let folder = root.appending(path: "parakeet-v3-short-windows/\(ShortWindows.fingerprint)/Encoder_v2_short.mlmodelc")
    let other = try await FileLock(folder.appendingPathExtension("lock"))
    let made = Task { try await ShortWindows.encoder(for: models, of: model, under: root) }
    // long enough to make its own, about 0.1 s, were it not waiting
    for _ in 0..<20 where !FileManager.default.fileExists(atPath: folder.path) { try await Task.sleep(for: .milliseconds(50)) }
    #expect(!FileManager.default.fileExists(atPath: folder.path))

    try FileManager.default.createDirectory(at: folder.appending(path: "weights"), withIntermediateDirectories: true)
    for file in ["fingerprint", "coremldata.bin", "model.mil", "weights/weight.bin"] {
      try Data("theirs".utf8).write(to: folder.appending(path: file))
    }
    other.release()

    #expect(try await made.value == folder)
    #expect(try Data(contentsOf: folder.appending(path: "coremldata.bin")) == Data("theirs".utf8))
  }
}

@Test func preparesNoWindowOnANearlyFullDisk() throws {
  try ShortWindows.checkRoom(spare: 1_500_000_000)
  try ShortWindows.checkRoom(spare: nil)  // macOS does not say
  #expect { try ShortWindows.checkRoom(spare: 1_499_999_999) } throws: {
    "\($0)" == "the disk is nearly full: macOS can spare 1499 MB and preparing a window takes 1500 MB"
  }
  #expect(ShortWindows.spareDisk != nil)
}

@Test func leavesAnotherVersionOfTheEncoderAlone() async throws {
  try await withModel(program: "hullo\n") { models, root in
    let made = try await ShortWindows.encoder(for: models, of: model, under: root)
    #expect(made == nil)
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }
}
