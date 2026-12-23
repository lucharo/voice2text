import Foundation
import Testing

@testable import V2TMac

@Test func pinsFilesUpToItsLimitAndLetsGoOfThem() throws {
  // a folder named as Core ML names the one it keeps compiled weights in, so the mappings can be seen
  let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "v2t-pinned/e5bundlecache")
  try? FileManager.default.removeItem(at: folder)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
  func file(_ name: String, _ size: Int) throws -> String {
    let url = folder.appending(path: name)
    try Data(repeating: 1, count: size).write(to: url)
    return url.path
  }
  func mapped() -> Set<String> { Set(PinnedFiles.mappedByCoreML().filter { $0.contains("v2t-pinned") }.map { URL(fileURLWithPath: $0).lastPathComponent }) }
  let small = try file("small", 20_000), large = try file("large", 50_000), last = try file("last", 10_000), over = try file("over", 1)

  var pinned: PinnedFiles? = PinnedFiles([small, large, folder.path + "/gone", try file("empty", 0), last, over], limit: 30_000)
  #expect(pinned?.paths == [small, last])
  #expect(pinned?.bytes == 30_000)
  #expect(mapped() == ["small", "last"])
  pinned = nil
  #expect(mapped() == [])
}
