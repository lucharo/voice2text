import Foundation
import Testing

@testable import V2TCommands
@testable import V2TStore

private let transcriptions = "/v1/audio/transcriptions"

/// `v2t serve` with the models of `desk`, for as long as `work` takes.
private func serving(
  _ desk: Desk, _ args: [String] = [], untilReady: Bool = true, _ work: (UInt16) async throws -> Void
) async throws {
  let server = Task { try await desk.finish(["serve", "--port", "0"] + args) }
  let port = try await eventually {
    desk.errors.split(separator: "\n").first { $0.contains(untilReady ? " ready · " : " · loading ") }
      .flatMap { $0.firstMatch(of: /127\.0\.0\.1:([0-9]+)\/v1/) }.flatMap { UInt16($0.1) }
  }
  let outcome: Result<Void, any Error>
  do { outcome = .success(try await work(port)) } catch { outcome = .failure(error) }
  server.cancel()
  _ = try await server.value
  try outcome.get()
}

/// Asks until there is an answer.
private func eventually<Value>(_ ask: () async throws -> Value?) async throws -> Value {
  let end = ContinuousClock.now + .seconds(20)
  while ContinuousClock.now < end {
    if let value = try await ask() { return value }
    try await Task.sleep(for: .milliseconds(5))
  }
  throw Broken(description: "it never came")
}

@Test func answersOpenAIsRequests() async throws {
  let desk = try Desk()
  try await serving(desk) { port in
    let answer = try await transcribe(port, spoken, fields: ["model": "whisper-1", "prompt": "Pi", "keywords[]": "fluide"])
    #expect(answer.status == 200 && answer.headers["Content-Type"] == "application/json")
    #expect(answer.json == ["text": "hello there"])
    #expect(await desk.shelf.ear.heard == [[Float](repeating: 0, count: 16_000), [Float](repeating: 900 / 32768, count: 800)])
    let plain = try await transcribe(port, spoken, fields: ["response_format": "text"])
    #expect(plain.headers["Content-Type"] == "text/plain; charset=utf-8" && plain.body == "hello there")
    let silence = try await transcribe(port, wav([]))
    #expect(silence.json == ["text": ""])
    #expect(await desk.shelf.ear.heard.count == 3, "nothing to hear, so the model is not asked")

    let model: JSONValue = [
      "id": "parakeet-coreml", "object": "model", "created": .int(0), "owned_by": "v2t", "root": "FluidInference/parakeet-tdt-0.6b-v3-coreml",
    ]
    #expect(try await call(port, "GET", "/v1/models").json == ["object": "list", "data": .list([model])])
    #expect(try await call(port, "GET", "/v1/models/parakeet-coreml?x=1").json == model)
  }
  #expect(try History(in: desk.store, version: "").records().isEmpty)
}

@Test func aChangedDictionaryAppliesToTheNextRequest() async throws {
  let desk = try Desk()
  await desk.shelf.ear.change { $0.says = "ask lucia about it" }
  try await serving(desk) { port in
    for written in ["Lucía", "LUCIA"] {
      try desk.write(Data("Anthropic\nlucia => \(written)\n".utf8), to: ".v2t/dictionary.txt")
      #expect(try await transcribe(port, spoken).json == ["text": .text("ask \(written) about it")])
    }
    #expect(await desk.shelf.ear.favoured == [["Anthropic", "Lucía"], ["Anthropic", "LUCIA"]])
  }
}

@Test func cleansARequestThatAsksForIt() async throws {
  let desk = try Desk()
  await desk.shelf.broom.fail(["offline"])
  try await serving(desk) { port in
    let plain = try await transcribe(port, spoken)
    #expect(plain.json == ["text": "hello there"])
    #expect(await desk.shelf.broom.loads == 0)
    // one that did not load is tried again, and one that did is kept
    for text in ["hello there", "Hello there.", "Hello there."] {
      #expect(try await transcribe(port, spoken, fields: ["cleanup": "true"]).json == ["text": .text(text)])
    }
    #expect(await desk.shelf.broom.loads == 2)
  }
}

@Test func givesOtherKindsOfAudioToFfmpeg() async throws {
  let desk = try Desk()
  try await serving(desk) { port in
    let bare = try await transcribe(port, Data("webm bytes".utf8), name: "x.webm")
    #expect(bare.status == 500 && bare.message == "ffmpeg is not installed (brew install ffmpeg)")

    try desk.putFfmpeg("echo \"$3\" > '\(desk["asked"].path)'; cp \"$3\" '\(desk["given"].path)'; printf '\\000\\100'")
    #expect(try await transcribe(port, Data("webm bytes".utf8), name: "a; b.webm").json == ["text": "hello there"])
    let file = try #require(desk.text("asked")?.trimmingCharacters(in: .newlines))
    #expect(desk.text("given") == "webm bytes" && file.hasSuffix(".webm") && !FileManager.default.fileExists(atPath: file))
    #expect(await desk.shelf.ear.heard.last == [0.5])

    try desk.putFfmpeg("exit 1")
    let deaf = try await transcribe(port, Data("not audio".utf8), name: "x.webm")
    #expect(deaf.status == 400 && deaf.code == "invalid_request" && deaf.message == "could not decode the audio in x.webm")
  }
}

@Test func saysWhatIsWrongWithARequest() async throws {
  try await serving(try Desk()) { port in
    let odd = try await transcribe(port, spoken, fields: ["response_format": "verbose_json"])
    #expect(odd.status == 400 && odd.code == "invalid_request")
    let none = try await transcribe(port, nil)
    #expect(none.status == 400 && none.message.contains("multipart field `file`"))
    #expect(try await call(port, "POST", transcriptions, ["Content-Type": "application/json"], Data("{}".utf8)).status == 400)
    #expect(try await call(port, "GET", "/v1/nope").status == 404)
    #expect(try await call(port, "POST", "/v1/chat/completions", [:], Data("x".utf8)).status == 404)

    // refused by their length alone: nothing more is sent, and the connection ends
    for (length, status, message) in [
      ("Content-Length: 104857601", 413, "the body is larger than 100 MB"), ("Content-Length: -1", 400, "Content-Length is not a size"),
      ("Transfer-Encoding: chunked\r\n\r\n-1", 400, "a malformed chunk"), ("Transfer-Encoding: chunked\r\n\r\nno", 400, "a malformed chunk"),
      ("Transfer-Encoding: chunked\r\n\r\n7fffffffffffffff", 413, "the body is larger than 100 MB"),
    ] {
      let caller = try Caller(port)
      let end = length.contains("chunked") ? "\r\n" : "\r\n\r\n"
      try await caller.send("POST \(transcriptions) HTTP/1.1\r\nHost: localhost:\(port)\r\nOrigin: http://localhost\r\n\(length)\(end)")
      let answer = try await caller.answer()
      #expect(answer.status == status && answer.message == message && answer.headers["Connection"] == "close", Comment(rawValue: length))
      #expect(answer.headers["Access-Control-Allow-Origin"] == "http://localhost")
      await #expect(throws: (any Error).self) { try await caller.answer() }
    }
  }
}

@Test func readsABodyHoweverItIsSent() async throws {
  try await serving(try Desk()) { port in
    let (body, type) = multipart([:], file: ("d.wav", spoken))
    var chunks = Data()
    for start in stride(from: 0, to: body.count, by: 300) {
      let chunk = body[start..<min(start + 300, body.count)]
      chunks += Data((String(chunk.count, radix: 16) + ";note=1\r\n").utf8) + chunk + Data("\r\n".utf8)
    }
    let caller = try Caller(port), head = "POST \(transcriptions) HTTP/1.1\r\nHost: localhost:\(port)\r\nContent-Type: \(type)\r\n"
    // on one connection: what follows a body belongs to the next request
    for _ in 1...2 {
      try await caller.send(Data("\(head)Transfer-Encoding: chunked\r\n\r\n".utf8) + chunks + Data("0\r\nAfter: all\r\n\r\n".utf8))
    }
    for _ in 1...2 { #expect(try await caller.answer().json == ["text": "hello there"]) }

    try await caller.send("\(head)Content-Length: \(body.count)\r\nExpect: 100-continue\r\n\r\n")
    #expect(try await caller.answer().status == 100)
    try await caller.send(body)
    #expect(try await caller.answer().json == ["text": "hello there"])

    try await caller.send("HEAD /health HTTP/1.1\r\nHost: localhost:\(port)\r\n\r\nGET /health HTTP/1.0\r\nHost: localhost:\(port)\r\n\r\n")
    #expect(try await caller.answer(isHead: true).status == 200)
    let last = try await caller.answer()
    #expect(last.json == ["status": "ok", "model": "FluidInference/parakeet-tdt-0.6b-v3-coreml"] && last.headers["Connection"] == "close")
  }
}

@Test func answersNoOtherHost() async throws {
  let desk = try Desk()
  try await serving(desk) { port in
    let elsewhere = ["Host": "attacker.example:\(port)"]
    for (method, path) in [("GET", "/"), ("GET", "/v1/models"), ("OPTIONS", transcriptions)] {
      let answer = try await call(port, method, path, elsewhere)
      #expect(answer.status == 403 && answer.code == "forbidden_host")
    }
    // the answer arrives although the server reads none of a body it does not want
    #expect(try await transcribe(port, Data(count: 5 << 20), headers: elsewhere).status == 403)
    #expect(await desk.shelf.ear.heard.count == 1, "only its own second of silence")
    for host in ["127.0.0.1", "localhost", "[::1]", "LocalHost"] {
      #expect(try await call(port, "GET", "/v1/models", ["Host": "\(host):\(port)"]).status == 200)
      #expect(try await call(port, "GET", "/v1/models", ["Host": host]).status == 403)
    }
  }
}

@Test func aHostMayLeaveOutHTTPsOwnPort() throws {
  let desk = try Desk(), transcriber = Transcriber(Settings(), desk.shelf, in: desk.store) { _ in }
  let service = TranscriptionAPI(transcriber: transcriber, port: 80, origins: [], toolFolders: []) { _ in }
  let isRefused = ["127.0.0.1", "localhost", "127.0.0.1:80", "evil.example", "127.0.0.1:8080", nil].map { host in
    service.refusal(of: LocalServer.Request(method: "GET", path: "/", headers: host.map { ["host": $0] } ?? [:])) != nil
  }
  #expect(isRefused == [false, false, false, true, true, true])
}

@Test func answersOnlyPagesThatMayAsk() async throws {
  try await serving(try Desk(), ["--allow-origin", "https://cards.example.com/"]) { port in
    for origin in ["https://evil.example", "null", "http://localhost.evil.example", "http://localhost:5173@evil.example"] {
      let answer = try await transcribe(port, spoken, headers: ["Origin": origin])
      #expect(answer.status == 403 && answer.headers["Access-Control-Allow-Origin"] == nil)
    }
    for origin in ["http://localhost:5173", "http://127.0.0.1:3000", "https://cards.example.com"] {
      let answer = try await transcribe(port, spoken, headers: ["Origin": origin])
      #expect(answer.status == 200 && answer.headers["Access-Control-Allow-Origin"] == origin && answer.headers["Vary"] == "Origin")
    }
    let asked = ["Origin": "https://cards.example.com", "Access-Control-Request-Headers": "authorization", "Access-Control-Request-Private-Network": "true"]
    let allowed = try await call(port, "OPTIONS", transcriptions, asked)
    #expect(allowed.status == 204)
    #expect(allowed.headers.filter { $0.key.hasPrefix("Access-Control") } == [
      "Access-Control-Allow-Origin": "https://cards.example.com", "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
      "Access-Control-Allow-Headers": "authorization", "Access-Control-Max-Age": "600", "Access-Control-Allow-Private-Network": "true",
    ])
    #expect(try await call(port, "OPTIONS", transcriptions, ["Origin": "https://evil.example"]).status == 403)
  }
}

@Test func aRequestWaitsForTheModel() async throws {
  let desk = try Desk()
  await desk.shelf.ear.change { $0.loadIsHeld = true }
  try await serving(desk, untilReady: false) { port in
    let early = try await call(port, "GET", "/health")
    #expect(early.status == 503 && early.json == ["status": "loading", "model": "FluidInference/parakeet-tdt-0.6b-v3-coreml"])
    async let answer = transcribe(port, spoken)
    await desk.shelf.ear.change { $0.loadIsHeld = false }
    #expect(try await answer.json == ["text": "hello there"])
    #expect(try await call(port, "GET", "/health").status == 200)
    #expect(await desk.shelf.ear.loads == 1)
  }
}

@Test func writesOneRecordingAtATimeAndStillAnswers() async throws {
  let desk = try Desk()
  try await serving(desk) { port in
    await desk.shelf.ear.change { $0.isHeld = true }
    try await withThrowingTaskGroup(of: Int.self) { group in
      for _ in 1...6 { group.addTask { try await transcribe(port, spoken).status } }
      _ = try await eventually { await desk.shelf.ear.isBusy ? true : nil }
      #expect(try await call(port, "GET", "/health").status == 200)
      await desk.shelf.ear.change { $0.isHeld = false }
      #expect(try await group.reduce(into: []) { $0.append($1) } == [Int](repeating: 200, count: 6))
    }
    #expect(await desk.shelf.ear.hadTwoAtOnce == false)
  }
}

@Test func endsWithAReasonWhenItCannotServe() async throws {
  let desk = try Desk(), other = try LocalServer(port: 0)
  defer { other.stop() }
  let taken = try await desk.finish(["serve", "--port", "\(other.port)"])
  #expect(taken.err.hasPrefix("v2t serve: cannot listen on 127.0.0.1:\(other.port): ") && taken.status == 1)
  await desk.shelf.ear.change { $0.problem = "weights are missing" }
  let broken = try await desk.finish(["serve", "--port", "0"])
  #expect(broken.err.hasSuffix("v2t serve: the model did not load: weights are missing\n") && broken.status == 1)
}

@Test func readsAFormsHeaders() throws {
  let read = Multipart.parameters(of: #"form-data; NAME = "file"; filename="a; \"b\".wav"; name=second"#)
  #expect(read == ["name": "file", "filename": #"a; "b".wav"#])
  let data = Data([13, 10, 45, 45, 0, 255])  // a new line and dashes, but no boundary
  let (body, type) = multipart(["model": ""], file: ("x", data))
  let form = try Multipart(Data("before\r\n".utf8) + body, type: type)
  #expect(form.parts["file"]?.data == data && form.text("model") == "" && form.parts.count == 2)
}

// MARK: a program that asks

private struct Answer {
  var status = 0, headers: [String: String] = [:], body = ""
  var json: JSONValue? { JSONValue(json: body) }
  var message: String { problem("message") }
  var code: String { problem("code") }
  private func problem(_ field: String) -> String {
    guard case .object(let all)? = json, case .object(let error)? = all["error"], case .text(let text)? = error[field] else { return "" }
    return text
  }
}

/// One connection to a server on this Mac. It waits on threads of its own: the server's answers need the tests' few.
private final class Caller: @unchecked Sendable {
  private let socket: Int32
  private var unread = Data()

  init(_ port: UInt16) throws {
    #if canImport(Darwin)
      socket = Foundation.socket(AF_INET, SOCK_STREAM, 0)
    #else
      socket = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    var address = sockaddr_in(), limit = timeval(tv_sec: 20, tv_usec: 0)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    #if canImport(Darwin)
      var on: Int32 = 1
      setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    #endif
    let isUp = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
    }
    guard isUp else { throw Broken(description: "no server on \(port)") }
  }
  deinit { close(socket) }

  func send(_ text: String) async throws { try await send(Data(text.utf8)) }
  func send(_ data: Data) async throws {
    try await aside {
      try data.withUnsafeBytes { bytes in
        var sent = 0
        while sent < bytes.count {
          #if canImport(Darwin)
            let count = Foundation.send(self.socket, bytes.baseAddress! + sent, bytes.count - sent, 0)
          #else
            let count = Glibc.send(self.socket, bytes.baseAddress! + sent, bytes.count - sent, Int32(MSG_NOSIGNAL))
          #endif
          guard count > 0 else { throw Broken(description: "the server took no more") }
          sent += count
        }
      }
    }
  }

  func answer(isHead: Bool = false) async throws -> Answer {
    try await aside {
      var answer = Answer(), end = self.unread.range(of: Data("\r\n\r\n".utf8))
      while end == nil {
        try self.receive()
        end = self.unread.range(of: Data("\r\n\r\n".utf8))
      }
      let lines = String(decoding: self.unread[..<end!.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
      self.unread = Data(self.unread[end!.upperBound...])
      guard lines[0].hasPrefix("HTTP/1.1 ") else { throw Broken(description: "more than was announced came before \(lines[0])") }
      answer.status = Int(lines[0].split(separator: " ")[1]) ?? 0
      for line in lines.dropFirst() {
        let sides = line.components(separatedBy: ": ")
        answer.headers[sides[0]] = sides.dropFirst().joined(separator: ": ")
      }
      let count = isHead ? 0 : Int(answer.headers["Content-Length"] ?? "0")!
      while self.unread.count < count { try self.receive() }
      answer.body = String(decoding: self.unread.prefix(count), as: UTF8.self)
      self.unread = Data(self.unread.dropFirst(count))
      return answer
    }
  }

  private func receive() throws {
    var bytes = [UInt8](repeating: 0, count: 1 << 16)
    let count = recv(socket, &bytes, bytes.count, 0)
    guard count > 0 else { throw Broken(description: "no answer") }
    unread += bytes[..<count]
  }
  private func aside<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
    try await withCheckedThrowingContinuation { done in
      Thread.detachNewThread { done.resume(with: Result(catching: work)) }
    }
  }
}

private func call(
  _ port: UInt16, _ method: String, _ path: String, _ headers: [String: String] = [:], _ body: Data = Data()
) async throws -> Answer {
  let all = ["Host": "127.0.0.1:\(port)", "Content-Length": "\(body.count)"].merging(headers) { _, given in given }
  let caller = try Caller(port)
  try await caller.send(Data("\(method) \(path) HTTP/1.1\r\n\(all.map { "\($0): \($1)\r\n" }.joined())\r\n".utf8) + body)
  return try await caller.answer()
}

private func transcribe(
  _ port: UInt16, _ audio: Data?, name: String = "dictation.wav", fields: [String: String] = [:], headers: [String: String] = [:]
) async throws -> Answer {
  let (body, type) = multipart(fields, file: audio.map { (name, $0) })
  return try await call(port, "POST", transcriptions, headers.merging(["Content-Type": type]) { given, _ in given }, body)
}

/// A form as a browser writes one.
private func multipart(_ fields: [String: String], file: (name: String, data: Data)?) -> (body: Data, type: String) {
  let boundary = "----v2tTestBoundary7MA4YWxk"
  var body = Data()
  for (name, value) in fields { body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8) }
  if let file {
    let about = "Content-Disposition: form-data; name=\"file\"; filename=\"\(file.name)\"\r\nContent-Type: application/octet-stream"
    body += Data("--\(boundary)\r\n\(about)\r\n\r\n".utf8) + file.data + Data("\r\n".utf8)
  }
  return (body + Data("--\(boundary)--\r\n".utf8), "multipart/form-data; boundary=\(boundary)")
}
