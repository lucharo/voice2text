import AVFoundation
import Darwin
import Foundation
import V2TSpeech

/// #243 feasibility probe, not for release: can the keyboard run v2t's own speech model (Nemotron, Core ML, from the
/// App Group's model folder) itself? Loads it, transcribes a bundled clip, and writes load time, transcribe time,
/// the text and the keyboard's memory footprint before and after to `micProbeResult`.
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
    d.set((d.string(forKey: "micProbeResult") ?? "") + " || speech: " + line, forKey: "micProbeResult")
  }

  @MainActor static func runIfAsked() {
    let d = Settings.shared.defaults
    guard d.bool(forKey: "speechProbe") else { return }
    d.set(false, forKey: "speechProbe")
    Task.detached(priority: .userInitiated) {
      var steps = [String(format: "mem %.0f MB", footprintMB())]
      func save() { let s = steps.joined(separator: "; "); DispatchQueue.main.async { append(s) } }
      steps.append("limit \(os_proc_available_memory() / 1_048_576) MB available")
      guard let models = SpeechEngine.modelsDirectory(appGroup: Settings.group) else { steps.append("no app group"); save(); return }
      let engine = SpeechEngine(speech: .nemotron, modelsDirectory: models)
      let t0 = Date()
      do {
        try await engine.prepare(language: "en", allowDownload: false) { _ in }
      } catch { steps.append("prepare \(error)"); save(); return }
      steps.append(String(format: "loaded %.1f s, mem %.0f MB", Date().timeIntervalSince(t0), footprintMB()))
      save()
      guard let url = Bundle.main.url(forResource: "probe-fixture", withExtension: "wav"),
            let file = try? AVAudioFile(forReading: url),
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
            (try? file.read(into: buf)) != nil, let ch = buf.floatChannelData?[0] else { steps = ["no fixture"]; save(); return }
      let samples = Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
      let t1 = Date()
      do {
        let text = try await engine.transcribe(samples, language: "en")
        steps = [String(format: "transcribed %.2f s of audio in %.2f s, mem %.0f MB: %@", Double(samples.count) / 16000,
                        Date().timeIntervalSince(t1), footprintMB(), text)]
      } catch { steps = ["transcribe \(error)"] }
      save()
    }
  }
}
