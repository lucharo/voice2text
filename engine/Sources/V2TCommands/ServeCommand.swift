import ArgumentParser
import Foundation
import V2TStore

struct ServeCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "serve", abstract: "Keep the speech model ready for other programs, behind OpenAI's transcription API.",
    discussion: """
      It answers on 127.0.0.1 only. POST audio as the multipart field `file` to /v1/audio/transcriptions, with \
      response_format json or text, and cleanup=true to clean it. /health says whether the model is loaded.
      """)

  @Option(help: "The port; 0 takes a free one.") var port: UInt16 = 8178
  @Option(
    name: .customLong("allow-origin"), help: "A web page that may call it besides those on this Mac, such as https://cards.example.com.")
  var origins: [String] = []
  @OptionGroup var options: ModelOptions

  func run() async throws {
    let console = Console.current, models = try console.offeredModels()
    let (folder, settings) = try options.settings(console)
    let say: @Sendable (String) -> Void = { console.warn("v2t serve\($0)") }
    let transcriber = Transcriber(settings, models, in: folder) { say(": \($0)") }
    let server: LocalServer
    do { server = try LocalServer(port: port) } catch {
      throw console.end("v2t serve: cannot listen on 127.0.0.1:\(port): \(error)")
    }
    defer { server.stop() }
    let label = transcriber.speech.label, address = "http://127.0.0.1:\(server.port)/v1"
    if let notice = transcriber.speech.notice { console.warn(notice) }
    say(" · loading \(label) · \(address)")
    server.start(
      TranscriptionAPI(transcriber: transcriber, port: server.port, origins: origins, toolFolders: console.toolFolders) { say(": \($0)") })
    do { try await transcriber.load() } catch {
      throw console.end("v2t serve: the model did not load: \(error)")
    }
    say(" · \(label) ready · \(address)")
    while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
  }
}

/// OpenAI's transcription API, for the one model (`Handler` in v2t/serve.py).
struct TranscriptionAPI: LocalServer.Service {
  typealias Request = LocalServer.Request
  typealias Response = LocalServer.Response

  private let transcriber: Transcriber, hosts: Set<String>, origins: Set<String>, toolFolders: [String], log: @Sendable (String) -> Void

  init(transcriber: Transcriber, port: UInt16, origins: [String], toolFolders: [String], log: @escaping @Sendable (String) -> Void) {
    (self.transcriber, self.toolFolders, self.log) = (transcriber, toolFolders, log)
    self.origins = Set(origins.map(Self.plain))
    let names = ["127.0.0.1", "localhost", "[::1]"]
    hosts = Set(names.map { "\($0):\(port)" } + (port == 80 ? names : []))  // only HTTP's own port may be left out
  }

  /// Listening on 127.0.0.1 alone does not keep web pages out: one can point its own name there. So the request has to name
  /// this server, and a page that sends it has to be one of this Mac's or allowed.
  func refusal(of request: Request) -> Response? {
    let host = (request.headers["host"] ?? "").lowercased()
    if !hosts.contains(host) { return Self.error(403, "Host \(host.isEmpty ? "(none)" : host) is not this server", "forbidden_host") }
    guard let origin = request.headers["origin"], !isAllowed(origin) else { return nil }
    return Self.error(403, "Origin \(origin) may not call this server", "forbidden_origin")
  }

  func answer(_ refusal: LocalServer.Refusal, to request: Request) -> Response {
    shared(Self.error(refusal.status, refusal.message, "invalid_body"), with: request)
  }

  func answer(_ request: Request) async -> Response {
    let response: Response
    switch (request.method, request.path) {
    case ("OPTIONS", _): response = Self.permissions(for: request)
    case ("GET", "/"), ("HEAD", "/"), ("GET", "/health"), ("HEAD", "/health"):
      let isReady = await transcriber.isReady
      response = Self.json(isReady ? 200 : 503, ["status": isReady ? "ok" : "loading", "model": .text(transcriber.speech.name)])
    case ("GET", "/v1/models"), ("HEAD", "/v1/models"): response = Self.json(200, ["object": "list", "data": .list([model])])
    case ("GET", "/v1/models/\(backend)"), ("HEAD", "/v1/models/\(backend)"): response = Self.json(200, model)
    case ("POST", "/v1/audio/transcriptions"): response = await transcribe(request)
    default: response = Self.error(404, "no route \(request.method) \(request.path)", "not_found")
    }
    return shared(response, with: request)
  }

  private var backend: String { transcriber.settings.offeredSpeech.model.backend }
  private var model: JSONValue {
    ["id": .text(backend), "object": "model", "created": 0, "owned_by": "v2t", "root": .text(transcriber.speech.name)]
  }

  private func transcribe(_ request: Request) async -> Response {
    do {
      let form = try Multipart(request.body, type: request.headers["content-type"] ?? "")
      guard let (name, data) = form.parts["file"] else { throw Multipart.Problem(description: "no audio: send it as the multipart field `file`") }
      let format = form.text("response_format") ?? "json"
      guard ["json", "text"].contains(format) else {
        throw Multipart.Problem(description: "response_format '\(format)' is not supported: use json or text")
      }
      let cleans = ["true", "1", "yes"].contains((form.text("cleanup") ?? "").trimmingCharacters(in: .whitespaces).lowercased())
      let began = ProcessInfo.processInfo.systemUptime
      let samples = try await AudioFile.samples(of: data, named: name, folders: toolFolders)
      let text = try await transcriber.write(samples, cleans: cleans).text
      log(String(format: "%.1f s of audio in %.2f s", Double(samples.count) / 16_000, ProcessInfo.processInfo.systemUptime - began))
      return format == "json" ? Self.json(200, ["text": .text(text)]) : Response(status: 200, type: "text/plain; charset=utf-8", body: Data(text.utf8))
    } catch let problem as Multipart.Problem {
      return Self.error(400, problem.description, "invalid_request")
    } catch let problem as AudioFile.Problem where problem.isTheAudio {
      return Self.error(400, problem.description, "invalid_request")
    } catch {
      return Self.error(500, "\(error)", "transcription_failed")
    }
  }

  // MARK: web pages

  private static func plain(_ origin: String) -> String { origin.lowercased().trimmingCharacters(in: ["/", " "]) }

  private func isAllowed(_ origin: String) -> Bool {
    let origin = Self.plain(origin)
    return origins.contains(origin) || origin.wholeMatch(of: /https?:\/\/(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?/) != nil
  }

  /// Lets the page that asked read the answer.
  private func shared(_ response: Response, with request: Request) -> Response {
    guard let origin = request.headers["origin"] else { return response }
    var response = response
    response.headers["Access-Control-Allow-Origin"] = origin
    response.headers["Vary"] = "Origin"
    return response
  }

  /// What a browser asks before it sends a page's request.
  private static func permissions(for request: Request) -> Response {
    var headers = [
      "Access-Control-Allow-Methods": "GET, POST, OPTIONS", "Access-Control-Max-Age": "600",
      "Access-Control-Allow-Headers": request.headers["access-control-request-headers"] ?? "Authorization, Content-Type",
    ]
    if request.headers["access-control-request-private-network"] == "true" { headers["Access-Control-Allow-Private-Network"] = "true" }
    return Response(status: 204, type: "text/plain", body: Data(), headers: headers)
  }

  private static func json(_ status: Int, _ value: JSONValue) -> Response {
    Response(status: status, type: "application/json", body: Data(((try? value.json()) ?? "{}").utf8))
  }
  private static func error(_ status: Int, _ message: String, _ code: String) -> Response {
    let kind = status < 500 ? "invalid_request_error" : "server_error"
    return json(status, ["error": ["message": .text(message), "type": .text(kind), "code": .text(code)]])
  }
}
