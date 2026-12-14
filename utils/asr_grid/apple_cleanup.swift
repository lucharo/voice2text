// Run cleanup prompts through Apple's on-device model on a Mac, for cleanup_hillclimb.py (#253, #129).
//
//     swiftc -O utils/asr_grid/apple_cleanup.swift -o /tmp/apple_cleanup
//     /tmp/apple_cleanup < apple-in.jsonl > apple-out.jsonl
//
// Each input line is {"key", "instructions", "prompt", "max_tokens"}, one chunk as cleanup_hillclimb.py's
// apple-export wrote it; each output line is {"key", "text", "seconds"} or {"key", "error"}. Set up as the
// iPhone app's Cleaner.swift: permissive content guardrails, greedy, a new session per chunk, 30 s each.
// Needs macOS 26 with Apple Intelligence turned on.
import Foundation
import FoundationModels

struct Item: Decodable { let key: String; let instructions: String; let prompt: String; let max_tokens: Int }

let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
guard case .available = model.availability else {
  FileHandle.standardError.write("Apple's model is unavailable: \(model.availability)\n".data(using: .utf8)!)
  exit(1)
}

func emit(_ object: [String: Any]) {
  let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  FileHandle.standardOutput.write(data + "\n".data(using: .utf8)!)
}

var count = 0
while let line = readLine() {
  guard let item = try? JSONDecoder().decode(Item.self, from: Data(line.utf8)) else { continue }
  let started = Date()
  let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: item.max_tokens)
  do {
    let text = try await withThrowingTaskGroup(of: String.self) { group in
      group.addTask {
        let session = LanguageModelSession(model: model, instructions: item.instructions)
        return try await session.respond(to: item.prompt, options: options).content
      }
      group.addTask { try await Task.sleep(for: .seconds(30)); throw CancellationError() }
      let first = try await group.next()!
      group.cancelAll()
      return first
    }
    emit(["key": item.key, "text": text, "seconds": Date().timeIntervalSince(started)])
  } catch {
    emit(["key": item.key, "error": "\(error)", "seconds": Date().timeIntervalSince(started)])
  }
  count += 1
  if count % 25 == 0 { FileHandle.standardError.write("\(count) chunks\n".data(using: .utf8)!) }
}
