import Foundation
import V2TCleanup

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Cleanup by an Ollama server that is already running (`OllamaCleanup` in v2t/backends.py).
public struct OllamaCleanup: CleanupModel {
  public static let defaultModel = "qwen3:4b-instruct-2507-q4_K_M"
  let model: String, chat: URL, session: URLSession

  public init(model: String = defaultModel, server: URL = URL(string: "http://localhost:11434")!) {
    self.init(model: model, server: server, session: .shared)
  }

  init(model: String, server: URL, session: URLSession) {
    (self.model, self.session) = (model, session)
    chat = server.appendingPathComponent("api/chat")
  }

  /// Why Ollama did not answer, in its own words when it gave any.
  public struct Failure: Error, CustomStringConvertible { public let description: String }

  public func reply(to chunk: String, mode: CleanupMode, vocabulary: [String]) async throws -> CleanupReply {
    var request = URLRequest(url: chat, timeoutInterval: 120)  // for the whole chunk, with the model still to load
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let messages = CleanupPrompt.messages(for: chunk, mode: mode, vocabulary: vocabulary)
    request.httpBody = try JSONEncoder().encode(
      Chat(
        model: model, messages: messages.map { ["role": $0.role, "content": $0.content] },
        options: .init(num_predict: 2 * outputWords(chunk) + 64)))
    let (data, response) = try await session.data(for: request)
    let answer = try? JSONDecoder().decode(Answer.self, from: data)
    guard let message = answer?.message else {
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      throw Failure(description: "Ollama: \(answer?.error ?? "status \(status)")")
    }
    return CleanupReply(message.content, limited: answer?.done_reason == "length")
  }

  private struct Chat: Encodable {
    struct Options: Encodable {
      var temperature = 0, num_predict: Int
      var num_ctx = 4096  // Ollama's own 32k doubles its memory, and a chunk with its prompt needs about 1,300
    }
    let model: String, messages: [[String: String]]
    var stream = false
    var think = false  // or a thinking model spends the limit on its thoughts
    let options: Options
  }

  private struct Answer: Decodable {
    struct Message: Decodable { let content: String }
    let message: Message?, done_reason: String?, error: String?
  }
}
