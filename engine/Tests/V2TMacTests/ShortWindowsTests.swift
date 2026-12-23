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

private func withModel(program: String = "hello\n", _ body: (_ models: URL, _ root: URL) throws -> Void) throws {
  let folder = FileManager.default.temporaryDirectory.appending(path: "v2t-short-windows-\(program.prefix(5))")
  try? FileManager.default.removeItem(at: folder)
  defer { try? FileManager.default.removeItem(at: folder) }
  let encoder = folder.appending(path: "models/Encoder_v2.mlmodelc")
  try FileManager.default.createDirectory(at: encoder.appending(path: "weights"), withIntermediateDirectories: true)
  try Data(program.utf8).write(to: encoder.appending(path: "model.mil"))
  try Data("1234".utf8).write(to: encoder.appending(path: "weights/weight.bin"))
  try body(folder.appending(path: "models"), folder.appending(path: "v2t"))
}

@Test func makesTheShorterWindowsOnceOverTheDownloadedWeights() throws {
  try withModel { models, root in
    let made = try #require(try ShortWindows.encoder(for: models, of: model, under: root)), files = FileManager.default
    #expect(made.path.hasSuffix("v2t/parakeet-v3-short-windows/\(ShortWindows.fingerprint)/Encoder_v2_short.mlmodelc"))
    #expect(try files.subpathsOfDirectory(atPath: made.path).sorted() == [
      "analytics", "analytics/coremldata.bin", "coremldata.bin", "fingerprint", "model.mil", "weights", "weights/weight.bin",
    ])
    #expect(try String(contentsOf: made.appending(path: "fingerprint"), encoding: .utf8) == ShortWindows.fingerprint + "\n")
    let program = try String(contentsOf: made.appending(path: "model.mil"), encoding: .utf8)
    for window in ShortWindow.allCases {
      #expect(program.contains("func \(window.rawValue)<ios18>(tensor<fp32, [1, 128, \(window.frames)]> mel"))
    }
    let weights = made.appending(path: "weights/weight.bin")
    #expect(try Data(contentsOf: weights) == Data("1234".utf8))
    #expect(try files.contentsOfDirectory(atPath: made.deletingLastPathComponent().path) == ["Encoder_v2_short.mlmodelc"])

    // kept as it is while it is whole
    try Data("mine".utf8).write(to: made.appending(path: "coremldata.bin"))
    #expect(try ShortWindows.encoder(for: models, of: model, under: root) == made)
    #expect(try Data(contentsOf: made.appending(path: "coremldata.bin")) == Data("mine".utf8))

    // made again once the weights it points at have gone
    try files.removeItem(at: weights)
    try files.createSymbolicLink(atPath: weights.path, withDestinationPath: "/nowhere")
    #expect(try ShortWindows.encoder(for: models, of: model, under: root) == made)
    #expect(try Data(contentsOf: weights) == Data("1234".utf8))
  }
}

@Test func leavesAnotherVersionOfTheEncoderAlone() throws {
  try withModel(program: "hullo\n") { models, root in
    let made = try ShortWindows.encoder(for: models, of: model, under: root)
    #expect(made == nil)
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }
}
