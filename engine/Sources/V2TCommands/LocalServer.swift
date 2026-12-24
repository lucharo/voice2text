import Foundation

/// HTTP/1.1 for programs on this Mac, on 127.0.0.1 only. Each connection has a thread, so one that waits for an answer holds
/// up no other.
final class LocalServer: Sendable {
  struct Request: Sendable {
    var method = "", path = ""
    /// By their names in lower case.
    var headers: [String: String] = [:]
    var body = Data()
  }
  struct Response: Sendable {
    var status: Int, type: String, body: Data, headers: [String: String] = [:]
  }
  /// Why a request is not answered. The connection ends with it.
  struct Refusal: Error { let status: Int, message: String }

  protocol Service: Sendable {
    /// Asked before the body is read. Nil to go on.
    func refusal(of request: Request) -> Response?
    func answer(_ request: Request) async -> Response
    /// For a body that could not be read.
    func answer(_ refusal: Refusal, to request: Request) -> Response
  }

  let port: UInt16
  private let listener: Int32

  struct Failure: Error, CustomStringConvertible {
    let description = String(cString: strerror(errno))
  }

  /// Port 0 takes a free one.
  init(port: UInt16) throws {
    #if canImport(Darwin)
      let listener = socket(AF_INET, SOCK_STREAM, 0)
    #else
      let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard listener >= 0 else { throw Failure() }
    _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
    var on: Int32 = 1, size = socklen_t(MemoryLayout<sockaddr_in>.size), address = sockaddr_in()
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let isUp = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(listener, $0, size) == 0 && listen(listener, 64) == 0 && getsockname(listener, $0, &size) == 0
      }
    }
    (self.listener, self.port) = (listener, UInt16(bigEndian: address.sin_port))
    guard isUp else {
      let error = Failure()
      close(listener)
      throw error
    }
  }

  func start(_ service: some Service) {
    Thread.detachNewThread { [listener] in
      while true {
        let client = accept(listener, nil, nil)
        if client >= 0 {
          Thread.detachNewThread { Connection(client).serve(service) }
        } else if errno == EMFILE || errno == ENFILE {
          usleep(100_000)  // until another connection ends
        } else if errno != EINTR, errno != ECONNABORTED {
          return  // stopped
        }
      }
    }
  }

  func stop() {
    shutdown(listener, Int32(SHUT_RDWR))
    close(listener)
  }
}

/// `send`, under a name that `Connection` does not use itself.
private func write(_ bytes: UnsafeRawPointer, _ count: Int, to socket: Int32) -> Int {
  #if canImport(Darwin)
    send(socket, bytes, count, 0)
  #else
    send(socket, bytes, count, Int32(MSG_NOSIGNAL))  // no SIGPIPE where the other end has gone
  #endif
}

private final class Connection {
  typealias Request = LocalServer.Request
  typealias Response = LocalServer.Response

  private static let limit = 100 << 20  // OpenAI takes 25 MB; ten minutes of 16 kHz WAV are 19 MB
  private struct Gone: Error {}
  private let socket: Int32
  private var unread = Data()

  init(_ socket: Int32) {
    self.socket = socket
    _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
    #if canImport(Darwin)
      var on: Int32 = 1
      setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    #endif
  }
  deinit { close(socket) }

  /// Answers one request after the other until the other end has had enough.
  func serve(_ service: some LocalServer.Service) {
    do {
      while var request = try head() {
        if let refusal = service.refusal(of: request) { return try end(refusal, to: request) }
        do { request.body = try body(of: request) } catch let refusal as LocalServer.Refusal {
          return try end(service.answer(refusal, to: request), to: request)
        }
        let isLast = request.headers["connection"]?.lowercased() == "close"
        try send(wait { [request] in await service.answer(request) }, to: request, isLast: isLast)
        if isLast { return }
      }
    } catch {}  // the other end has gone, or does not speak HTTP
  }

  // MARK: hearing

  private func head() throws -> Request? {
    guard !unread.isEmpty || receive() else { return nil }
    let lines = try String(decoding: read(to: "\r\n\r\n", within: 1 << 16), as: UTF8.self).split(whereSeparator: \.isNewline)
    let first = (lines.first ?? "").split(separator: " ")
    guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { throw Gone() }
    var request = Request(method: String(first[0]), path: String(first[1].prefix { $0 != "?" }))
    for line in lines.dropFirst() {
      let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2 else { continue }
      let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
      if request.headers[name] == nil { request.headers[name] = parts[1].trimmingCharacters(in: .whitespaces) }
    }
    if first[2] == "HTTP/1.0" { request.headers["connection"] = "close" }
    return request
  }

  private func body(of request: Request) throws -> Data {
    func check(_ size: Int?, _ problem: String) throws -> Int {
      guard let size, size >= 0 else { throw LocalServer.Refusal(status: 400, message: problem) }
      guard size <= Self.limit else {
        throw LocalServer.Refusal(status: 413, message: "the body is larger than \(Self.limit >> 20) MB")
      }
      return size
    }
    let isChunked = request.headers["transfer-encoding"]?.lowercased().contains("chunked") == true
    let size = isChunked ? 0 : try check(Int(request.headers["content-length"] ?? "0"), "Content-Length is not a size")
    // curl asks this before a larger file, and waits a second for the answer
    if request.headers["expect"]?.lowercased() == "100-continue" { try send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
    guard isChunked else { return try read(size) }

    var body = Data()
    while true {
      let line = String(decoding: try read(to: "\r\n", within: 1 << 10), as: UTF8.self)
      let size = Int(line.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces), radix: 16)
      _ = try check(size.map { $0 < 0 ? $0 : body.count + min($0, Self.limit + 1) }, "a malformed chunk")
      if size == 0 { break }
      body += try read(size!)
      _ = try read(2)
    }
    while try !read(to: "\r\n", within: 1 << 16).isEmpty {}  // what may follow the last chunk
    return body
  }

  private func read(to end: String, within limit: Int) throws -> Data {
    while true {
      if let found = unread.range(of: Data(end.utf8)) {
        defer { unread = Data(unread[found.upperBound...]) }
        return Data(unread[..<found.lowerBound])
      }
      guard unread.count < limit, receive() else { throw Gone() }
    }
  }

  private func read(_ count: Int) throws -> Data {
    while unread.count < count { guard receive() else { throw Gone() } }
    defer { unread = Data(unread.dropFirst(count)) }
    return Data(unread.prefix(count))
  }

  /// Waits for more. False where nothing more comes.
  private func receive() -> Bool {
    withUnsafeTemporaryAllocation(byteCount: 1 << 18, alignment: 1) { bytes in
      var count = 0
      repeat { count = recv(socket, bytes.baseAddress!, bytes.count, 0) } while count < 0 && errno == EINTR
      if count > 0 { unread.append(contentsOf: bytes[..<count]) }
      return count > 0
    }
  }

  // MARK: answering

  private func send(_ response: Response, to request: Request, isLast: Bool) throws {
    let reasons = [200: "OK", 204: "No Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 413: "Content Too Large"]
    var lines = ["HTTP/1.1 \(response.status) \(reasons[response.status] ?? "Error")", "Server: v2t"]
    lines += ["Content-Type: \(response.type)", "Content-Length: \(response.body.count)"]
    lines += response.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
    if isLast { lines.append("Connection: close") }
    try send(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + (request.method == "HEAD" ? Data() : response.body))
  }

  private func send(_ data: Data) throws {
    try data.withUnsafeBytes { bytes in
      var sent = 0
      while sent < bytes.count {
        let count = write(bytes.baseAddress! + sent, bytes.count - sent, to: socket)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw Gone() }
        sent += count
      }
    }
  }

  /// The last answer, to a request that may still be on its way: closing at once would take the answer back.
  private func end(_ response: Response, to request: Request) throws {
    try send(response, to: request, isLast: true)
    shutdown(socket, Int32(SHUT_WR))
    var second = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &second, socklen_t(MemoryLayout<timeval>.size))
    let end = Date() + 2
    repeat { unread = Data() } while Date() < end && receive()
  }

  private func wait(for answer: @escaping @Sendable () async -> Response) -> Response {
    final class Box: @unchecked Sendable { var response: Response? }  // read once `done` says it is written
    let done = DispatchSemaphore(value: 0), box = Box()
    Task(priority: .userInitiated) {
      box.response = await answer()
      done.signal()
    }
    done.wait()
    return box.response!
  }
}
