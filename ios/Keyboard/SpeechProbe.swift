import AVFoundation
import Darwin
import Foundation
import V2TSpeech

/// #243 feasibility probe, not for release: how long v2t's speech model takes to load in the keyboard on later opens.
/// Each keyboard open while `loadProbeOpens` > 0 loads the model (or finds it already loaded in this process),
/// transcribes a bundled clip and appends one line to `micProbeResult`. Opens listed in `loadProbeExitAfter` end the
/// keyboard's process when the keyboard closes, so the next open starts a new one.
enum SpeechProbe {
  static func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
  }

  static func append(_ line: String) {
    let d = Settings.shared.defaults
    d.set((d.string(forKey: "micProbeResult") ?? "") + " || " + line, forKey: "micProbeResult")
    d.synchronize()
  }

  nonisolated(unsafe) static var engine: SpeechEngine?
  nonisolated(unsafe) static var opensInProcess = 0
  nonisolated(unsafe) static var exitOnClose = false
  static let processStarted = Date()

  @MainActor static func runIfAsked() {
    let d = Settings.shared.defaults
    let left = d.integer(forKey: "loadProbeOpens")
    guard left > 0 else { return }
    d.set(left - 1, forKey: "loadProbeOpens")
    let open = d.integer(forKey: "loadProbeOpen") + 1
    d.set(open, forKey: "loadProbeOpen")
    opensInProcess += 1
    let exitAfter = (d.array(forKey: "loadProbeExitAfter") as? [Int] ?? []).contains(open)
    let pid = getpid(), inProcess = opensInProcess, age = Date().timeIntervalSince(processStarted)
    Task.detached(priority: .userInitiated) {
      var steps = [String(format: "open %d pid %d (open %d in this process, process %.1f s old), mem %.0f MB, %d MB available",
                          open, pid, inProcess, age, footprintMB(), os_proc_available_memory() / 1_048_576)]
      guard let models = SpeechEngine.modelsDirectory(appGroup: Settings.group) else { append("no app group"); return }
      let t0 = Date()
      if engine == nil {
        let e = SpeechEngine(speech: .nemotron, modelsDirectory: models)
        do { try await e.prepare(language: "en", allowDownload: false) { _ in } } catch { append("prepare \(error)"); return }
        engine = e
        steps.append(String(format: "loaded in %.2f s, mem %.0f MB", Date().timeIntervalSince(t0), footprintMB()))
      } else {
        steps.append("already loaded")
      }
      guard let url = Bundle.main.url(forResource: "probe-fixture", withExtension: "wav"),
            let file = try? AVAudioFile(forReading: url),
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
            (try? file.read(into: buf)) != nil, let ch = buf.floatChannelData?[0] else { append("no fixture"); return }
      let samples = Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
      let t1 = Date()
      do {
        let text = try await engine!.transcribe(samples, language: "en")
        steps.append(String(format: "transcribed %.2f s in %.2f s, mem %.0f MB: %@", Double(samples.count) / 16000,
                            Date().timeIntervalSince(t1), footprintMB(), text))
      } catch { steps.append("transcribe \(error)") }
      if exitAfter { steps.append("exits on close") }
      let line = steps.joined(separator: "; ")
      await MainActor.run {
        append(line)
        exitOnClose = exitAfter
      }
    }
  }

  /// The keyboard closed: end the process when this open asked for it, so the next open starts a new one.
  @MainActor static func closed() {
    guard exitOnClose else { return }
    Settings.shared.defaults.synchronize()
    exit(0)
  }
}
