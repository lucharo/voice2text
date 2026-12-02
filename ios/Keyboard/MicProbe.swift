import AVFoundation
import Foundation

/// #243 feasibility probe, not for release: can this keyboard extension open the microphone itself? Runs once when
/// the app has set `micProbe` in the App Group (launched with V2T_MIC_PROBE=1), records about 1.5 s, and writes what
/// each step did to `micProbeResult` for the app to show (V2T_MIC_PROBE_READ=1).
@MainActor enum MicProbe {
  private static var engine: AVAudioEngine?

  static func runIfAsked(fullAccess: Bool) {
    let d = Settings.shared.defaults
    guard d.bool(forKey: "micProbe") else { return }
    d.set(false, forKey: "micProbe")
    var steps = ["ios \(ProcessInfo.processInfo.operatingSystemVersionString)", "fullAccess \(fullAccess)"]
    func finish() { d.set(steps.joined(separator: "; "), forKey: "micProbeResult") }
    steps.append("permission \(AVAudioApplication.shared.recordPermission.rawValue)")
    let s = AVAudioSession.sharedInstance()
    do { try s.setCategory(.record, mode: .measurement); steps.append("category ok") } catch { steps.append("category \(error)") }
    do { try s.setActive(true); steps.append("active ok") } catch { steps.append("active \(error)"); finish(); return }
    steps.append("inputAvailable \(s.isInputAvailable)")
    let e = AVAudioEngine()
    let format = e.inputNode.outputFormat(forBus: 0)
    steps.append("format \(format.sampleRate)Hz \(format.channelCount)ch")
    guard format.sampleRate > 0 else { finish(); return }
    nonisolated(unsafe) var buffers = 0, frames = 0
    nonisolated(unsafe) var peak: Float = 0
    e.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { b, _ in
      buffers += 1
      frames += Int(b.frameLength)
      if let c = b.floatChannelData?[0] { for i in 0..<Int(b.frameLength) { peak = max(peak, abs(c[i])) } }
    }
    do { try e.start(); steps.append("start ok") } catch { steps.append("start \(error)"); finish(); return }
    engine = e
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
      e.inputNode.removeTap(onBus: 0)
      e.stop()
      try? s.setActive(false)
      steps.append("buffers \(buffers) frames \(frames) peak \(String(format: "%.4f", peak))")
      engine = nil
      finish()
    }
  }
}
