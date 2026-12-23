import Foundation
import V2TCore
import V2TMac

/// The command line shared by the speech-only tool and the one with MLX's models. `speech` loads a speech
/// model other than this package's own; `clean` turns a transcript into the fields to add to its line. See README.md for the flags and the lines printed.
public func runEngine(
  _ arguments: [String], speech: (() async throws -> any SpeechModel)? = nil, clean: ((String) async throws -> [String: Any])? = nil
) async throws {
  var nano = false, bark: URL?, models: URL?, short: URL?, terms: [String] = [], serve = false, files: [String] = []
  var rest = arguments[...]
  while let argument = rest.popFirst() {
    switch argument {
    case "--nano": nano = true
    case "--bark": bark = rest.popFirst().map { URL(fileURLWithPath: $0) }
    case "--models": models = rest.popFirst().map { URL(fileURLWithPath: $0) }
    case "--short": short = rest.popFirst().map { URL(fileURLWithPath: $0) }
    case "--favour": terms = try String(contentsOfFile: rest.popFirst() ?? "", encoding: .utf8).split(separator: "\n").map(String.init)
    case "--serve": serve = true
    default: files.append(argument)
    }
  }
  guard serve || !files.isEmpty else {
    throw EngineError("usage: [--nano | --bark FOLDER | [--models FOLDER] [--short ROOT]] [--favour TERMS] (--serve | FILE...)")
  }

  let loading = now()
  let model: any SpeechModel =
    if let speech { try await speech() } else if nano { try await CohereNano() } else if let bark { try await loadBark(under: bark) } else {
      try await loadParakeet(models: models)
    }
  let windows =
    if let parakeet = model as? Parakeet, let root = bark ?? short { await addShortWindows(to: parakeet, under: root) } else { 0 }
  await model.favour(terms)
  var loaded: [String: Any]? = ["load_s": now() - loading, "short_windows": windows]

  func answer(_ request: Request) async throws -> [String: Any] {
    var line: [String: Any] = [:], text = request.text ?? ""
    if let path = request.path {
      let audio = try readAudio(URL(fileURLWithPath: path))
      let started = now()
      text = try await model.transcribe(audio)
      line = ["path": path, "text": text, "decode_s": now() - started, "audio_s": Double(audio.count) / 16_000]
    }
    if let clean {
      let started = now()
      line.merge(try await clean(text)) { $1 }
      line["clean_s"] = now() - started
    }
    line.merge(loaded ?? [:]) { $1 }
    loaded = nil
    line["peak_mem_gb"] = peakMemoryGB()
    return line
  }

  for file in files { try await printLine(answer(Request(path: file))) }
  guard serve else { return }
  while let line = readLine() {
    do {
      try await printLine(answer(JSONDecoder().decode(Request.self, from: Data(line.utf8))), prefix: "@@ ")
    } catch {
      try printLine(["error": "\(error)"], prefix: "@@ ")
    }
  }
}

private func loadBark(under root: URL) async throws -> Parakeet {
  guard #available(macOS 15, *) else { throw EngineError("Bark 3.0 Pro needs macOS 15") }
  return try await Parakeet(bark: Parakeet.barkFolder(under: root))
}

private func loadParakeet(models: URL?) async throws -> Parakeet {
  let folder = if let models { models } else { try await Parakeet.folder() }
  return try Parakeet(models: folder)
}

/// How many shorter windows the model then has, 0 if one could not be added: without them it writes the same words.
private func addShortWindows(to parakeet: Parakeet, under root: URL) async -> Int {
  do { return try await parakeet.addShortWindows(under: root) } catch {
    FileHandle.standardError.write(Data("without the shorter windows: \(error)\n".utf8))
    return 0
  }
}

/// One line of `--serve`: an audio file to transcribe, or a text to clean as it is.
private struct Request: Decodable { var path: String?, text: String? }

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

private func printLine(_ fields: [String: Any], prefix: String = "") throws {
  let json = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
  FileHandle.standardOutput.write(Data(prefix.utf8) + json + Data("\n".utf8))
}

/// This process's highest physical footprint so far, the "Memory" Activity Monitor shows.
func peakMemoryGB() -> Double {
  var usage = rusage_info_v4()
  _ = withUnsafeMutablePointer(to: &usage) {
    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
  }
  return Double(usage.ri_lifetime_max_phys_footprint) / 1e9
}
