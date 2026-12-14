import Foundation
import FoundationModels

// Runs Apple's Foundation Model over cleanup inputs the way the iPhone app does (ios/App/Cleaner.swift): a prompt
// file's instructions, each chunk framed as dictation, the permissive guardrails, greedy, at most cap x the chunk's
// words (min_cap at least), 30 s per chunk. Writes one row per item in the iPhone bench's shape, so
// utils/phone_bench/phone_to_bench.py applies the app's guards and cleanup_eval.py / cleanup_judge.py score it.
//
//   swift run -c release mac-afm <inputs.jsonl> <prompt.json> <out.jsonl>
//
// inputs: one {"id": "<set>/<clip>", "chunks": [...], "chunks_by": {"120": [...]}} per line (the iPhone bench's
// cleanup inputs); prompt: {"instructions", "frame" with {text}, "cap", "min_cap", "chunk_words"}. A row already in
// <out.jsonl> is kept and its item skipped, so a stopped run resumes.

struct Prompt: Decodable { let instructions: String; let frame: String; var cap: Int?; var min_cap: Int?; var chunk_words: Int? }
struct BenchError: Error, CustomStringConvertible { let description: String }

func die(_ message: String) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }

let args = CommandLine.arguments
guard args.count == 4 else { die("usage: mac-afm <inputs.jsonl> <prompt.json> <out.jsonl>") }
let prompt: Prompt
do { prompt = try JSONDecoder().decode(Prompt.self, from: Data(contentsOf: URL(fileURLWithPath: args[2]))) } catch { die("\(args[2]): \(error)") }
let outURL = URL(fileURLWithPath: args[3])

var items: [(id: String, chunks: [String])] = []
for (n, line) in ((try? String(contentsOfFile: args[1], encoding: .utf8)) ?? "").split(separator: "\n").enumerated() {
  guard let d = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let id = d["id"] as? String,
        let chunks = d["chunks"] as? [String] else { die("\(args[1]) line \(n + 1): needs a string id and a list of chunks") }
  let by = (d["chunks_by"] as? [String: [String]]) ?? [:]
  items.append((id, prompt.chunk_words.flatMap { by[String($0)] } ?? chunks))
}
guard !items.isEmpty else { die("\(args[1]): no items") }

let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
guard case .available = model.availability else { die("Apple's Foundation Model is unavailable on this Mac: \(model.availability)") }

var done = Set<String>()
var needsLeadingNewline = false
if FileManager.default.fileExists(atPath: outURL.path) {
  let bytes: Data
  do { bytes = try Data(contentsOf: outURL) } catch { die("\(outURL.path): \(error)") }
  needsLeadingNewline = !bytes.isEmpty && bytes.last != UInt8(ascii: "\n")
  // split raw bytes on '\n' so a truncated UTF-8 sequence in an interrupted tail row cannot discard earlier rows
  for lineBytes in bytes.split(separator: UInt8(ascii: "\n")) {
    if let d = try? JSONSerialization.jsonObject(with: Data(lineBytes)) as? [String: Any], let id = d["id"] as? String {
      done.insert(id)
    }
  }
} else {
  do {
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
  } catch {
    die("\(outURL.deletingLastPathComponent().path): \(error)")
  }
  guard FileManager.default.createFile(atPath: outURL.path, contents: nil) else {
    die("\(outURL.path): could not create output file")
  }
}

func frame(_ c: String) -> String { prompt.frame.replacingOccurrences(of: "{text}", with: c) }

func respond(_ chunk: String) async -> (String, String?) {
  let words = chunk.split(separator: " ").count
  let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: max(prompt.min_cap ?? 64, words * (prompt.cap ?? 3)))
  let session = LanguageModelSession(model: model, instructions: prompt.instructions)
  let input = frame(chunk)
  do {
    let r: String = try await withThrowingTaskGroup(of: String.self) { g in
      g.addTask { try await session.respond(to: input, options: options).content }
      g.addTask { try await Task.sleep(for: .seconds(30)); throw CancellationError() }
      let first = try await g.next()!
      g.cancelAll()
      return first
    }
    return (r, nil)
  } catch {
    return (chunk, error is CancellationError ? "timeout30s" : "\(error)")
  }
}

let out = try FileHandle(forWritingTo: outURL)
out.seekToEndOfFile()
if needsLeadingNewline { out.write(Data("\n".utf8)) }
// one warm call first, as the app's session is warm by the time a dictation ends
_ = await respond("this is a warm up")
let todo = items.filter { !done.contains($0.id) }
print("mac-afm: \(items.count) items, \(done.count) already done, \(todo.count) to go")
let clock = ContinuousClock()
for (k, item) in todo.enumerated() {
  var outs: [String] = [], secs: [Double] = [], errs: [String] = []
  for c in item.chunks {
    let t = clock.now
    let (r, e) = await respond(c)
    let d = clock.now - t
    secs.append(Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
    outs.append(r)
    if let e { errs.append(e) }
  }
  let row: [String: Any] = ["event": "clean", "arm": "afm-mac", "id": item.id, "clean": outs.joined(separator: " "),
                            "chunk_in": item.chunks, "chunk_out": outs, "chunk_s": secs, "errors": errs,
                            "thermal": ProcessInfo.processInfo.thermalState.rawValue]
  var lineData = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
  lineData.append(UInt8(ascii: "\n"))
  out.write(lineData)
  if (k + 1) % 25 == 0 { print("mac-afm: \(k + 1) of \(todo.count)") }
}
try out.close()
print("mac-afm: done, \(outURL.path)")
