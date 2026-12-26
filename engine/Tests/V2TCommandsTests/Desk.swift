import ArgumentParser
import Foundation
import V2TCleanup
import V2TCore
import V2TDictation
import V2TPieces

@testable import V2TCommands
@testable import V2TStore

private struct Root: ParsableCommand {
  static let configuration = CommandConfiguration(subcommands: Commands.all)
}

/// A user's folder of the test's own, and the command line in it.
final class Desk: @unchecked Sendable {
  typealias Said = (out: String, err: String, status: Int32)
  let home = FileManager.default.temporaryDirectory.appendingPathComponent("v2t-\(UUID().uuidString.prefix(8))", isDirectory: true)
  var shelf = Shelf(), copy: (@Sendable (String) -> Bool)?
  /// Without them `config --json` is like that of Python, which has others.
  var hasModels = true
  /// What the commands fetch from the internet: nothing, unless the test says.
  var download: @Sendable (URL, URL) async throws -> Void = { from, _ in throw Broken(description: "asked for \(from)") }
  private let lock = NSLock()
  private var out = "", err = "", answers: [String] = []
  private(set) var launch: (folder: StoreFolder, fixed: Settings?)?
  var store: StoreFolder { StoreFolder(environment: ["HOME": home.path]) }
  /// What the command that runs has written to standard error so far.
  var errors: String { lock.withLock { err } }

  init(_ files: [String: String] = [:]) throws {
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    for (name, text) in files { try write(Data(text.utf8), to: name) }
  }
  deinit { try? FileManager.default.removeItem(at: home) }

  subscript(_ name: String) -> URL { home.appendingPathComponent(name) }
  func text(_ name: String) -> String? { (try? Data(contentsOf: self[name])).map { String(decoding: $0, as: UTF8.self) } }
  func write(_ data: Data, to name: String) throws {
    try FileManager.default.createDirectory(at: self[name].deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: self[name])
  }
  /// Puts a stand-in for ffmpeg where the commands look for one. It is given `-nostdin -i <file> …`.
  func putFfmpeg(_ script: String) throws { try putTool("bin/ffmpeg", script) }
  func putTool(_ name: String, _ script: String) throws {
    try write(Data("#!/bin/sh\n\(script)\n".utf8), to: name)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: self[name].path)
  }

  /// Runs one command. Text in both directions says `{home}` for this folder.
  func run(_ args: [String], given: String = "") throws -> Said {
    var status: Int32 = 0
    try Console.$current.withValue(console(given)) {
      var command = try Root.parseAsRoot(named(args))
      do { try command.run() } catch let end as ExitCode { status = end.rawValue }
    }
    return said(status)
  }

  /// The same for a command that takes its time.
  func finish(_ args: [String]) async throws -> Said {
    var status: Int32 = 0
    let parsed = try Root.parseAsRoot(named(args))
    guard var command = parsed as? any AsyncParsableCommand else { throw Broken(description: "\(args) does not take its time") }
    do { try await Console.$current.withValue(console()) { try await command.run() } } catch let end as ExitCode { status = end.rawValue }
    return said(status)
  }

  func console(_ given: String = "") -> Console {
    var console = Console()
    console.folder = store
    console.skills = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../v2t/skills").standardizedFileURL
    console.timeZone = TimeZone(identifier: "Asia/Kolkata")!
    if hasModels { console.models = { [shelf] _ in shelf } }
    console.ollama = self["ollama"]
    console.version = "1.2.3"
    console.toolFolders = [self["bin"].path]
    console.program = self["Applications/Voice2Text.app/Contents/Resources/v2t"]
    console.applications = [self["Applications"], self["My Applications"]]
    console.caskrooms = [self["Caskroom"].path]
    console.macTools = self["mac"]
    console.download = download
    console.copy = copy
    console.start = { folder, fixed in
      self.lock.withLock { self.launch = (folder, fixed) }
      return 0
    }
    answers = given.components(separatedBy: "\n")
    if given.hasSuffix("\n") || given.isEmpty { answers.removeLast() }
    console.answer = { self.lock.withLock { self.answers.isEmpty ? nil : self.answers.removeFirst() } }
    console.input = { Data(given.utf8) }
    console.output = { text in self.lock.withLock { self.out += text } }
    console.errors = { text in self.lock.withLock { self.err += text } }
    lock.withLock { (out, err) = ("", "") }
    return console
  }
  private func named(_ args: [String]) -> [String] { args.map { $0.replacingOccurrences(of: "{home}", with: home.path) } }
  private func said(_ status: Int32) -> Said {
    let (out, err) = lock.withLock { (self.out, self.err) }
    return (out.replacingOccurrences(of: home.path, with: "{home}"), err.replacingOccurrences(of: home.path, with: "{home}"), status)
  }
}

struct Broken: Error, CustomStringConvertible { let description: String }

/// Models that take no time, under the names of the real ones.
struct Shelf: Models {
  var ear = Ear(), broom = Broom(), files: [String: ModelFiles] = [:], needs: [String: String] = [:]

  func speech(for settings: Settings) -> ModelChoice<any SpeechModel> {
    let (model, notice) = settings.offeredSpeech
    return ModelChoice(model.name, label: model.label, notice: notice, needs: needs[model.name], files: { files[model.name] }) {
      try await ear.load()
      return ear
    }
  }
  func cleanup(for settings: Settings) -> ModelChoice<any CleanupModel> {
    let (model, notice) = settings.offeredCleanup
    return ModelChoice(model.name, label: model.label, notice: notice, needs: needs[model.name], files: { files[model.name] }) {
      try await broom.load()
      return broom
    }
  }
}

/// Hears the same words in everything but silence.
actor Ear: SpeechModel {
  nonisolated let cutter = PieceCutter.mac
  var says = "hello there", problem: String?, isHeld = false, loadIsHeld = false
  private(set) var heard: [[Float]] = [], favoured: [[String]] = [], loads = 0, isBusy = false, hadTwoAtOnce = false

  func change(_ work: @Sendable (isolated Ear) -> Void) { work(self) }
  func load() async throws {
    loads += 1
    while loadIsHeld { try await Task.sleep(for: .milliseconds(5)) }
  }
  func favour(_ terms: [String]) { favoured.append(terms) }
  func transcribe(_ samples: [Float]) async throws -> String {
    if let problem { throw Broken(description: problem) }
    heard.append(samples)
    guard samples.contains(where: { $0 != 0 }) else { return "" }
    hadTwoAtOnce = hadTwoAtOnce || isBusy
    isBusy = true
    defer { isBusy = false }
    repeat { try await Task.sleep(for: .milliseconds(5)) } while isHeld
    return " \(says) "
  }
}

/// Starts with a capital and ends with a full stop, once it has loaded.
actor Broom: CleanupModel {
  private(set) var modes: [CleanupMode] = [], vocabulary: [String] = [], loads = 0
  private var problems: [String] = []

  func fail(_ problems: [String]) { self.problems = problems }
  func load() throws {
    loads += 1
    if !problems.isEmpty { throw Broken(description: problems.removeFirst()) }
  }
  func reply(to chunk: String, mode: CleanupMode, vocabulary: [String]) -> CleanupReply {
    modes.append(mode)
    self.vocabulary = vocabulary
    return CleanupReply(chunk.prefix(1).uppercased() + chunk.dropFirst() + ".")
  }
}

/// A WAV file of 16 bits.
func wav(_ samples: [Int16], rate: UInt32 = 16_000, channels: UInt16 = 1, before: Data = Data(), size: UInt32? = nil) -> Data {
  func bytes(_ value: some FixedWidthInteger) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
  let data = samples.reduce(into: Data()) { $0 += bytes($1) }, count = UInt32(data.count)
  var file = Data("RIFF".utf8) + bytes(36 + UInt32(before.count) + count) + Data("WAVE".utf8) + before
  file += Data("fmt ".utf8) + bytes(UInt32(16)) + bytes(UInt16(1)) + bytes(channels) + bytes(rate)
  file += bytes(rate * UInt32(channels) * 2) + bytes(channels * 2) + bytes(UInt16(16))
  return file + Data("data".utf8) + bytes(size ?? count) + data
}
/// 50 ms of it, loud enough to hear.
let spoken = wav([Int16](repeating: 900, count: 800))
