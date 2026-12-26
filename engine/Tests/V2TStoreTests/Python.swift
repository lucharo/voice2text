import Foundation
import Testing

@testable import V2TStore

/// v2t 0.9.1, the last version in Python, for the tests where it and Swift take turns on the same files, as they do when
/// someone updates from it or goes back to it: `V2T_PYTHON` names a Python with voice2text 0.9.1 and numpy. CI sets it;
/// without it those tests are skipped.
enum Python {
  static let path = ProcessInfo.processInfo.environment["V2T_PYTHON"]

  /// Starts `code` with `config` imported and v2t's folder at `home`.
  static func start(_ code: String, home: URL) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: try #require(path))
    process.arguments = ["-c", "from v2t import config\n" + code]
    process.environment = ["PYTHONDONTWRITEBYTECODE": "1", "HOME": home.path, "V2T_HOME": home.path]
    process.standardOutput = Pipe()
    try process.run()
    return process
  }

  /// What `code` prints.
  @discardableResult
  static func run(_ code: String, home: URL) throws -> String {
    let process = try start(code, home: home)
    let said = (process.standardOutput as! Pipe).fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
    return String(decoding: said, as: UTF8.self)
  }
}

/// A v2t folder of the test's own, never the user's. Its name is short, for the socket in it: macOS allows 103 bytes.
@discardableResult func withStore<T>(_ body: (StoreFolder) throws -> T) throws -> T {
  let home = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-\(UUID().uuidString.prefix(8))", isDirectory: true)
  try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: home) }
  return try body(StoreFolder(environment: ["V2T_HOME": home.path]))
}

func permissions(_ file: URL) throws -> Int? {
  try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
}
