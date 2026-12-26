import ArgumentParser
import Foundation
import V2TCore
import V2TDictation
import V2TStore

#if os(macOS)
  import IOKit.ps
#endif

struct BenchCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "bench", abstract: "Compare speech and cleanup models on this Mac.",
    discussion: "Uses made-up samples and skips missing models unless you name them. The Markdown report goes to standard output and a file.")

  @Flag(help: "Measure speech only.") var stt = false
  @Flag(help: "Measure cleanup only.") var cleanup = false
  @Option(parsing: .upToNextOption, help: "Speech models: \(OfferedSpeech.allCases.map(\.label).joined(separator: ", ")).")
  var sttModels: [String] = []
  @Option(parsing: .upToNextOption, help: "Cleanup models: \(OfferedCleanup.all.map { $0.model.isEmpty ? $0.engine : $0.label }.joined(separator: ", ")).")
  var cleanupModels: [String] = []
  @Option(name: .customLong("repeat"), help: "Runs per sample, reporting the median.") var runs = 3
  @Option(help: "Where to save the report instead of ~/.v2t/benchmarks/results/.") var out: String?
  @Option(help: .hidden) var worker: String?
  @Flag(help: .hidden) var download = false

  func run() async throws {
    guard runs > 0 else { throw ValidationError("--repeat must be at least 1.") }
    let console = Console.current, models = try console.offeredModels()
    let speech = try pick(sttModels, from: OfferedSpeech.allCases.map(Trial.init), flag: "--stt-models")
    let cleaners = try pick(cleanupModels, from: OfferedCleanup.all.map(Trial.init), flag: "--cleanup-models")
    if let worker {
      guard sttModels.count + cleanupModels.count == 1, let trial = (sttModels.isEmpty ? cleaners : speech).first else {
        throw ValidationError("A worker needs one model.")
      }
      return try await measure(trial, in: console, to: URL(fileURLWithPath: worker))
    }
    guard !download else { throw ValidationError("Name models to download with --stt-models or --cleanup-models.") }

    let date = ISO8601DateFormatter().string(from: Date()), header = machine(console.version, date)
    var tables: [String] = []
    for group in [stt || !cleanup ? speech : [], cleanup || !stt ? cleaners : []] {
      var columns: [(String, Result)] = []
      for trial in group {
        let explicit = trial.speech ? !sttModels.isEmpty : !cleanupModels.isEmpty
        let (needs, installed) = trial.availability(models, console)
        if let reason = needs ?? (installed || explicit ? nil : "not downloaded") {
          console.warn("Skipped \(trial.title): \(reason)")
          continue
        }
        do {
          let row = try runWorker(trial, in: console, fetch: !installed)
          columns.append((trial.title, row))
        } catch let problem as Problem {
          console.warn("\(trial.title): \(problem.reason)")
        } catch { console.warn("\(trial.title): could not run the benchmark") }
      }
      if let trial = group.first, !columns.isEmpty { tables.append(table(columns, speech: trial.speech)) }
    }
    guard !tables.isEmpty else { throw console.end("No models ran. See v2t bench --help to choose one.") }
    let note = "Load is in a fresh process. macOS may have the files cached. Samples show the median of \(runs) runs (× real time for speech)."
    let report = ([header, note] + tables).joined(separator: "\n\n") + "\n"
    console.output(report)
    do {
      let name = date.replacingOccurrences(of: ":", with: "-") + ".md"
      let file = out.map(URL.init(typed:)) ?? console.folder.benchmarks.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try console.folder.write(Data(report.utf8), to: file)
    } catch { throw console.end("Could not save the benchmark report.") }
  }

  private func pick(_ names: [String], from offered: [Trial], flag: String) throws -> [Trial] {
    if names.isEmpty { return offered }
    var picked: [Trial] = []
    for name in names {
      guard let trial = offered.first(where: { $0.names.contains(name) }) else {
        throw ValidationError("Unknown model for \(flag). See v2t bench --help for the choices.")
      }
      if !picked.contains(where: { $0.name == trial.name }) { picked.append(trial) }
    }
    return picked
  }

  private struct Trial {
    let speech: Bool, title: String, name: String, names: [String]
    var settings = Settings()

    init(_ model: OfferedSpeech) {
      (speech, title, name) = (true, model.title, model.name)
      names = [model.name, model.label, "\(model.backend):\(model.name)"] + (model.model.isEmpty ? [model.backend] : [])
      (settings.backend, settings.speechModel) = (model.backend, model.model)
    }

    init(_ model: OfferedCleanup) {
      (speech, title, name) = (false, model.title, model.name)
      names = [model.name, model.label, "\(model.engine):\(model.name)"] + (model.model.isEmpty ? [model.engine] : [])
      (settings.cleanupEngine, settings.cleanupModel) = (model.engine, model.model)
    }

    func availability(_ models: any Models, _ console: Console) -> (needs: String?, installed: Bool) {
      if speech {
        let choice = models.speech(for: settings)
        return (choice.needs, choice.files()?.areThere == true)
      }
      if case .ollama(let tag) = settings.offeredCleanup.model {
        let rows = ModelRows(settings: settings, models: models, ollama: console.ollama)
        return (rows.hasPulled(tag) ? nil : "needs ollama pull \(tag)", true)
      }
      let choice = models.cleanup(for: settings)
      return (choice.needs, settings.cleanupEngine == "apple" || choice.files()?.areThere == true)
    }
  }

  /// Only numbers cross the process boundary. Model messages can name files in the user's home folder.
  private struct Result: Codable {
    var load = 0.0, peak: Double?, seconds: [[Double]] = [], audio: [Double]?
  }
  private struct Problem: Error { let reason: String }

  private func runWorker(_ trial: Trial, in console: Console, fetch: Bool) throws -> Result {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let args = ["bench", "--worker", file.path, "--repeat", String(runs), trial.speech ? "--stt-models" : "--cleanup-models", trial.name]
    // Keep a download out of both the load time and the peak memory of the measured process.
    if fetch {
      console.warn("Downloading \(trial.title)…")
      guard try run(console.program, args + ["--download"]) == 0 else { throw Problem(reason: "could not download and load the model") }
    }
    console.warn("Measuring \(trial.title)…")
    switch try run(console.program, args) {
    case 0: break
    case 2: throw Problem(reason: "could not make the speech samples")
    case 3: throw Problem(reason: "could not load the model")
    case 4: throw Problem(reason: "the model failed on a sample")
    case 5: throw Problem(reason: "the model files are missing")
    case let code: throw Problem(reason: "the worker stopped (\(code))")
    }
    let row = try JSONDecoder().decode(Result.self, from: Data(contentsOf: file))
    guard row.seconds.count == 3, row.seconds.allSatisfy({ !$0.isEmpty }), !trial.speech || row.audio?.count == 3 else {
      throw Problem(reason: "the worker returned an incomplete result")
    }
    return row
  }

  private func run(_ tool: URL, _ arguments: [String]) throws -> Int32 {
    let process = Process()
    process.executableURL = tool
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }

  private func measure(_ trial: Trial, in console: Console, to file: URL) async throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try console.folder.makePrivate(scratch)
    defer { try? FileManager.default.removeItem(at: scratch) }
    // The transcriber and MLX's prompt preparation both consult a dictionary. Give them an empty one.
    let empty = StoreFolder(environment: ["V2T_HOME": scratch.path])
    var local = console
    if !trial.speech { local.folder = empty }
    let models = try local.offeredModels(), availability = trial.availability(models, console)
    guard availability.needs == nil, download || availability.installed else { throw ExitCode(5) }
    let writer = Transcriber(trial.settings, models, in: empty) { _ in }
    var row = Result(), stage: Int32 = 3
    do {
      if trial.speech {
        stage = 2
        let clips = try download ? [] : samples(in: scratch, tools: console.macTools)
        stage = 3
        let start = now
        try await writer.load()
        if download { return }
        row.load = now - start
        row.audio = clips.map { Double($0.count) / 16_000 }
        stage = 4
        for clip in clips {
          _ = try await writer.write(clip, cleans: false)  // warm each input length before timing it
          var times: [Double] = []
          for _ in 0..<runs { times.append(try await writer.write(clip, cleans: false).speechSeconds) }
          row.seconds.append(times)
        }
      } else {
        let start = now, cleaner = try await writer.cleanup.load()
        if download { return }
        func clean(_ text: String) async throws {
          let (_, report) = await cleaner.clean(text, mode: .casual)
          if report.failed > 0 { throw ExitCode(4) }
        }
        try await clean("hi")  // Ollama loads its model on the first request
        row.load = now - start
        stage = 4
        for text in Self.cleanupTexts {
          var times: [Double] = []
          for _ in 0..<runs {
            let began = now
            try await clean(text)
            times.append(now - began)
          }
          row.seconds.append(times)
        }
      }
    } catch { throw ExitCode(stage) }
    if trial.speech || trial.settings.cleanupEngine != "ollama" { row.peak = peakGB }
    try JSONEncoder().encode(row).write(to: file, options: .atomic)
  }

  private var now: Double { ProcessInfo.processInfo.systemUptime }

  // v2t/bench.py in 0.9.1. The same words every time, never a recording of the user.
  private static let speechTexts = [
    "Hey, can you send me the report by end of day? Thanks a lot.",
    "So basically I was thinking we could try the other approach for the migration, move the read traffic over first, "
      + "watch the error rates for a day, and then cut the writes once we're confident nothing is on fire.",
    "Right, so the plan for next quarter. First, we finish the local transcription work, because the cloud dependency "
      + "keeps breaking behind the corporate VPN and it's just not worth fighting. Second, we ship the menu bar toggle "
      + "so it's one click to start and stop. Third, we benchmark every model on each machine, write the numbers down, "
      + "and stop guessing which one is fastest. None of this is hard, it just needs doing, and I'd rather spend the "
      + "time once than keep re-litigating it every single week in standup.",
  ]
  private static let cleanupTexts = [
    "ok so um can we move the standup to to 10 30 tomorrow no wait 11 is better",
    "yeah so the the thing is like we need to ship this by friday otherwise uh it slips again",
    "right um what I'd say is basically the migration went fine except uh the read replica lagged for like an hour",
  ]

  private func samples(in folder: URL, tools: URL) throws -> [[Float]] {
    try Self.speechTexts.enumerated().map { index, text in
      let aiff = folder.appendingPathComponent("\(index).aiff"), wav = folder.appendingPathComponent("\(index).wav")
      guard try run(tools.appendingPathComponent("say"), ["-v", "Samantha", "-o", aiff.path, text]) == 0,
        try run(tools.appendingPathComponent("afconvert"), ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path]) == 0,
        let clip = AudioFile.wav(try Data(contentsOf: wav)), clip.count >= 16_000, clip.contains(where: { $0 != 0 })
      else { throw ExitCode(2) }
      return clip
    }
  }

  private func table(_ columns: [(String, Result)], speech: Bool) -> String {
    func line(_ name: String, _ cells: [String]) -> String { "| \(name) | " + cells.joined(separator: " | ") + " |" }
    func seconds(_ value: Double) -> String { String(format: "%.3f s", value) }
    var lines = [
      line(speech ? "Speech" : "Cleanup", columns.map { $0.0 }), "|---|" + String(repeating: "---:|", count: columns.count),
      line("Load", columns.map { seconds($0.1.load) }),
      line("Peak memory", columns.map { $0.1.peak.map { String(format: "%.2f GB", $0) } ?? "-" }),
    ]
    for index in 0..<3 {
      let name = speech ? ["Short", "Medium", "Long"][index] : "Sample \(index + 1)"
      lines.append(line(name, columns.map { _, row in
        let times = row.seconds[index].sorted()
        let median = (times[(times.count - 1) / 2] + times[times.count / 2]) / 2
        guard speech, let audio = row.audio, median > 0 else { return seconds(median) }
        return seconds(median) + String(format: " (%.1f×)", audio[index] / median)
      }))
    }
    return lines.joined(separator: "\n")
  }

  private func machine(_ version: String, _ date: String) -> String {
    let info = ProcessInfo.processInfo
    var chip = "Unknown chip", power = "Power unknown", system = info.operatingSystemVersionString
    #if os(macOS)
      var size = 0
      if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 {
        var bytes = [UInt8](repeating: 0, count: size)
        if sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 { chip = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
      }
      if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() {
        power = source as String
      }
      power += " · Low Power Mode " + (info.isLowPowerModeEnabled ? "on" : "off")
      system = "macOS " + system
    #endif
    return "# v2t \(version) · \(date)\n\n\(chip) · \(info.processorCount) cores · \(info.physicalMemory >> 30) GiB · \(system) · \(power)"
  }

  private var peakGB: Double? {
    #if os(macOS)
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
      let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
      }
      guard result == KERN_SUCCESS else { return nil }
      return max(Double(info.phys_footprint), Double(info.ledger_phys_footprint_peak)) / 1e9
    #else
      return nil
    #endif
  }
}
