import Foundation
import Testing
import V2TCore

@testable import V2TCommands
@testable import V2TStore

private typealias Row = [String: JSONValue]
private func pairs(_ all: (String, String)...) -> JSONValue { .list(all.map { .list([.text($0), .text($1)]) }) }

extension Desk {
  /// What `config --json` says of one of the app's pickers, and of a cleanup model of the user's own that is off.
  fileprivate func pickers(_ name: String) throws -> (rows: [Row], custom: JSONValue?) {
    let said = try run(["config", "--json"]).out
    guard case .object(let all)? = JSONValue(json: said), case .object(let models)? = all["models"], case .list(let rows)? = models[name] else {
      throw Broken(description: "no \(name) in \(said)")
    }
    return (rows.compactMap { if case .object(let row) = $0 { row } else { nil } }, models["cleanup_custom"])
  }
  fileprivate func row(_ name: String, _ id: String) throws -> Row {
    try #require(pickers(name).rows.first { $0["id"] == .text(id) })
  }
}

@Test func saysHowEachModelStandsOnThisMac() throws {
  let desk = try Desk(["ollama/manifests/registry.ollama.ai/library/qwen3/4b-instruct-2507-q4_K_M": ""]), folder = desk["hub/model"]
  desk.shelf.files = [
    OfferedSpeech.parakeet.name: ModelFiles(areThere: true, folder: folder, bytes: 480_000_000),
    OfferedCleanup.qwenLarge.name: ModelFiles(areThere: false, folder: folder, bytes: 3_020_000_000),
  ]
  desk.shelf.needs = [OfferedSpeech.nano.name: "needs macOS 15"]
  #expect(
    try desk.row("transcription", "parakeet-coreml") == [
      "id": "parakeet-coreml", "label": "Parakeet v3 (default)", "size_gb": 0.48, "downloaded": true, "available": true, "current": true,
      "chosen": true, "note": "0.48 GB, downloaded", "download_dir": .null, "requires": "",
      "set": pairs(("transcription.backend", "parakeet-coreml"), ("transcription.model", "")),
    ])
  let large = "mlx-community/Qwen3.5-4B-4bit"
  #expect(
    try desk.row("cleanup", "mlx:\(large)") == [
      "id": .text("mlx:\(large)"), "label": "Qwen3.5 4B", "size_gb": 3.02, "downloaded": false, "available": true, "current": false,
      "chosen": false, "note": "downloads 3 GB on first use", "download_dir": .text(folder.path), "requires": "",
      "set": pairs(("cleanup.enabled", "true"), ("cleanup.engine", "mlx"), ("cleanup.model", large)),
    ])
  let nano = try desk.row("transcription", "cohere-nano"), apple = try desk.row("cleanup", "apple"), ollama = try desk.row("cleanup", "ollama")
  #expect(nano["available"] == false && nano["note"] == "needs macOS 15" && nano["downloaded"] == .null)
  #expect(apple["available"] == true && apple["requires"] == "apple-intelligence")
  #expect(ollama["available"] == true && ollama["downloaded"] == true && ollama["note"] == "2.5 GB, downloaded")

  try FileManager.default.removeItem(at: desk["ollama"])
  let missing = try desk.row("cleanup", "ollama")
  #expect(missing["available"] == false && missing["note"] == "needs: ollama pull qwen3:4b-instruct-2507-q4_K_M")
  _ = try desk.run(["config", "set", "ollama.url", "http://attic.lan:11434"])
  let elsewhere = try desk.row("cleanup", "ollama")
  #expect(elsewhere["available"] == true && elsewhere["downloaded"] == .null && elsewhere["note"] == "on attic.lan")
}

@Test(arguments: ["transcription", "cleanup"]) func choosingARowIsWhatItSaysItSets(picker: String) throws {
  let desk = try Desk(), rows = try desk.pickers(picker).rows
  #expect(rows.count == (picker == "cleanup" ? 6 : 4))
  for row in rows.reversed() {
    guard case .list(let change)? = row["set"] else { throw Broken(description: "\(row)") }
    let words = change.flatMap { if case .list(let pair) = $0 { pair } else { [] } }.compactMap { if case .text(let word) = $0 { word } else { nil } }
    _ = try desk.run(["config", "set"] + words)
    let now = try desk.pickers(picker).rows
    #expect(now.filter { $0["current"] == true }.map { $0["id"] } == [row["id"]])
    #expect(now.filter { $0["chosen"] == true }.map { $0["id"] } == [row["id"] == "off" ? "mlx" : row["id"]], "cleanup turned off keeps its model")
  }
}

@Test func showsACleanupModelOfTheUsersOwn() throws {
  let desk = try Desk([".v2t/config.toml": "[cleanup]\nengine = \"ollama\"\nmodel = \"me/gemma:2b\"\n"])
  let (rows, custom) = try desk.pickers("cleanup"), last = try #require(rows.last)
  #expect(last["label"] == "gemma:2b" && last["current"] == true && last["available"] == false && last["set"] == .list([]) && custom == "")
  #expect(rows.filter { $0["current"] == true }.count == 1)
  _ = try desk.run(["config", "set", "cleanup.enabled", "false"])
  let off = try desk.pickers("cleanup")
  #expect(off.rows.count == 6 && off.rows[0]["current"] == true && off.custom == "gemma:2b")
}
