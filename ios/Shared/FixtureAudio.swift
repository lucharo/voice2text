import AVFoundation
import Foundation

/// UI tests only (V2T_FIXTURE_AUDIO): "records" a synthetic clip instead of the microphone, so a Simulator
/// run never captures the room around the Mac. The clip is 16 kHz mono 32-bit float WAV made by setup.sh
/// with macOS `say`.
final class FixtureAudio: AudioSource, @unchecked Sendable {
  private let samples: [Float]
  private(set) var running = false
  init?(path: String) {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
          let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buf)) != nil, let ch = buf.floatChannelData else { return nil }
    samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength)))
  }
  private var began: Date?
  /// V2T_FIXTURE_MIC_FAILS: the microphone refuses to start, as when another app holds it.
  private let fails = ProcessInfo.processInfo.environment["V2T_FIXTURE_MIC_FAILS"] != nil
  func warmUp() throws {
    if fails { throw NSError(domain: "FixtureAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "microphone unavailable (test)"]) }
    running = true
  }
  /// A fixed name, so a UI test can check the keyboard shows the input without depending on the Mac's.
  var microphone: Microphone? { running ? Microphone(name: "Test clip") : nil }
  func coolDown() { running = false }
  func begin() { began = Date() }
  func end() -> [Float] { began = nil; return samples }
  /// The part of the clip a microphone would have delivered by now.
  func captured(from offset: Int) -> [Float] {
    guard let began else { return [] }
    let end = min(samples.count, Int(Date().timeIntervalSince(began) * 16_000))
    return offset < end ? Array(samples[max(0, offset)..<end]) : []
  }
  /// The clip's level at the time since begin(), looping, so the keyboard's waveform moves in UI tests.
  var level: Float {
    guard let began, !samples.isEmpty else { return 0 }
    let at = Int(Date().timeIntervalSince(began) * 16_000) % samples.count
    let window = samples[at..<min(samples.count, at + 800)]
    return (window.reduce(0) { $0 + $1 * $1 } / Float(max(1, window.count))).squareRoot()
  }
}
