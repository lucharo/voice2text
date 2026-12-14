// A phone check of the downloadable cleanup model (#343), run by run.sh. On launch it installs the model from the
// archive copied into Documents (checksum and extraction, as the v2t app does after a download), loads a speech
// model through V2TSpeech (downloading it on the phone the first time), transcribes 3 s of silence so its buffers exist, loads the cleanup model
// (its first load compiles it for the Neural Engine), then cleans the chunks in Documents/chunks.json
// ([{"in": ..., "out": ...}], "out" being what the phone bench wrote) and writes Documents/result.json: the app's
// memory (phys_footprint) after each step and its peak, the load times, seconds per chunk, and how many chunks came
// out as the bench's did.
import Darwin
import Foundation
import SwiftUI
import V2TLocalCleanup
import V2TSpeech

@main struct CheckApp: App {
  @State private var status = "starting"
  var body: some Scene {
    WindowGroup {
      Text(status).padding().task { status = await Check.run { status = $0 } }
    }
  }
}

enum Check {
  static func megabytes() -> (now: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    guard kr == KERN_SUCCESS else { return (-1, -1) }
    return (Double(info.phys_footprint) / 1e6, Double(info.ledger_phys_footprint_peak) / 1e6)
  }

  @MainActor static func run(_ say: @escaping @MainActor (String) -> Void) async -> String {
    let docs = URL.documentsDirectory
    // run.sh's id for this run, so it never takes an earlier run's result for this one
    let run = (try? String(contentsOf: docs.appending(path: "run.txt"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var result: [String: Any] = ["run": run, "device": Recommendation.hardware, "start_mb": megabytes().now]
    func mark(_ step: String) { let m = megabytes(); result["\(step)_mb"] = m.now; result["peak_mb"] = m.peak; say("\(step): \(Int(m.now)) MB") }
    func write() {
      if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: docs.appending(path: "result.json"))
        print(String(decoding: d, as: UTF8.self))
      }
    }
    do {
      let store = LocalCleanupStore()
      let archive = docs.appending(path: store.model.archiveName)
      if !store.isReady, FileManager.default.fileExists(atPath: archive.path) {
        let t0 = ContinuousClock.now
        try await Task.detached { try store.install(from: archive) }.value
        result["install_s"] = (ContinuousClock.now - t0).s
      }
      result["model_ready"] = store.isReady
      guard store.isReady else { throw CheckError("no model: copy \(store.model.archiveName) into Documents") }

      // Parakeet by default: the speech model of the phones without Apple Intelligence, where this model is the only
      // cleanup there is; Documents/speech.txt can name another ("nemotron")
      let named = (try? String(contentsOf: docs.appending(path: "speech.txt"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
      let model = named.flatMap(SpeechEngine.Model.init(rawValue:)) ?? .parakeet
      result["speech"] = model.rawValue
      let speech = SpeechEngine(speech: model)
      var t0 = ContinuousClock.now
      try await speech.prepare(language: "en", allowDownload: true) { _ in }
      result["speech_load_s"] = (ContinuousClock.now - t0).s
      _ = try await speech.transcribe([Float](repeating: 0, count: 48_000), language: "en")
      mark("speech")

      let engine = LocalCleanupEngine(folder: store.folder)
      t0 = ContinuousClock.now
      try await engine.load()
      result["cleanup_load_s"] = (ContinuousClock.now - t0).s
      mark("both_loaded")
      write()

      let chunks = (try? JSONSerialization.jsonObject(with: Data(contentsOf: docs.appending(path: "chunks.json")))) as? [[String: String]] ?? []
      var seconds: [Double] = [], same = 0, capped = 0, peakWhileCleaning = 0.0
      for (i, c) in chunks.enumerated() {
        guard let text = c["in"] else { continue }
        let t = ContinuousClock.now
        let r = try await engine.clean(text, mode: .casual)
        seconds.append((ContinuousClock.now - t).s)
        if r.text == c["out"] { same += 1 }
        if r.capped { capped += 1 }
        peakWhileCleaning = max(peakWhileCleaning, megabytes().now)
        say("chunk \(i + 1)/\(chunks.count)")
      }
      mark("cleaned")
      // speech again after cleaning, both still loaded, as when the next dictation comes
      _ = try await speech.transcribe([Float](repeating: 0, count: 48_000), language: "en")
      mark("speech_again")
      let sorted = seconds.sorted()
      result["chunks"] = chunks.count
      result["same_as_bench"] = same
      result["capped"] = capped
      result["chunk_s_p50"] = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
      result["chunk_s_max"] = sorted.last ?? 0
      result["max_mb_while_cleaning"] = peakWhileCleaning
      result["available_mb_at_end"] = Double(os_proc_available_memory()) / 1e6
    } catch {
      result["error"] = "\(error)"
    }
    write()
    return "done: \(result["peak_mb"] ?? "?") MB peak"
  }
}

struct CheckError: Error, CustomStringConvertible {
  let description: String
  init(_ d: String) { description = d }
}

enum Recommendation {
  static var hardware: String {
    var info = utsname()
    uname(&info)
    return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }
}

extension Duration {
  var s: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
