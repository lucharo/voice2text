import Foundation
import Testing
import V2TCleanup

@testable import V2TCore

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// A made-up Ollama, one per test, told apart by its host name: gives `answer` and keeps the last request.
private final class Ollama: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var servers: [String: (status: Int, answer: String, asked: (URL, Data)?)] = [:]
  static func asked(_ host: String) -> (URL, Data)? { lock.withLock { servers[host]?.asked } }

  static func cleanup(_ host: String, status: Int = 200, answer: String) -> OllamaCleanup {
    lock.withLock { servers[host] = (status, answer, nil) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [Ollama.self]
    return OllamaCleanup(model: "a-model", server: URL(string: "http://\(host):11434")!, session: URLSession(configuration: configuration))
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let url = request.url!, body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
    let (status, answer) = Self.lock.withLock {
      Self.servers[url.host!]!.asked = (url, body)
      return (Self.servers[url.host!]!.status, Self.servers[url.host!]!.answer)
    }
    client?.urlProtocol(
      self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(answer.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  private static func read(_ stream: InputStream) -> Data {
    stream.open()
    defer { stream.close() }
    var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
    return data
  }
}

struct OllamaCleanupTests {
  @Test func asksOllamaWhatPythonAsks() async throws {
    for asked in Golden.shared.ollama {
      let ollama = Ollama.cleanup("asks", answer: #"{"message": {"role": "assistant", "content": "Done."}, "done_reason": "stop"}"#)
      let mode = try #require(CleanupMode(rawValue: asked.mode))
      let reply = try await ollama.reply(to: asked.chunk, mode: mode, vocabulary: asked.vocabulary)
      #expect(reply == CleanupReply("Done."))
      let (url, body) = try #require(Ollama.asked("asks"))
      #expect(url.absoluteString == "http://asks:11434/api/chat")
      var sent = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
      #expect(sent.removeValue(forKey: "stream") as? Bool == false)
      let python = try #require(JSONSerialization.jsonObject(with: Data(asked.request.utf8)) as? [String: Any])
      #expect(NSDictionary(dictionary: sent) == NSDictionary(dictionary: python))
    }
  }

  @Test func saysWhenTheModelWasStillWritingAtItsLimit() async throws {
    let ollama = Ollama.cleanup("limited", answer: #"{"message": {"content": "On and on"}, "done_reason": "length"}"#)
    #expect(try await ollama.reply(to: "on", mode: .casual, vocabulary: []) == CleanupReply("On and on", limited: true))
  }

  @Test func givesOllamasOwnReasonWhenItRefuses() async {
    let ollama = Ollama.cleanup("refuses", status: 404, answer: #"{"error": "model 'a-model' not found"}"#)
    await #expect { try await ollama.reply(to: "hello", mode: .casual, vocabulary: []) } throws: {
      "\($0)" == "Ollama: model 'a-model' not found"
    }
  }

  @Test func givesTheStatusWhenAnotherServerAnswers() async {
    let other = Ollama.cleanup("other", status: 502, answer: "<html>")
    await #expect { try await other.reply(to: "hello", mode: .casual, vocabulary: []) } throws: { "\($0)" == "Ollama: status 502" }
  }
}
