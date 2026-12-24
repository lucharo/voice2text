import Foundation

/// How loud a recording is, for its history row and to warn of a microphone that heard no speech (`audio_levels` in
/// v2t/app.py).
public struct AudioLevels: Equatable, Sendable {
  /// Of full scale, 1.
  public let rms: Double, peak: Double
  /// The share of samples that are exactly 0.
  public let zeros: Double
  /// The share of the recording's tenths of a second as loud as speech for 0.3 s or more: no click, no headset coming on.
  /// Above 0.1 where a microphone works, about 0 where it is dead.
  public let speech: Double

  /// `samples` at 16 kHz.
  public init(_ samples: [Float]) {
    func meanSquare(_ part: ArraySlice<Float>) -> Double {
      part.isEmpty ? 0 : part.reduce(0) { $0 + Double($1) * Double($1) } / Double(part.count)
    }
    let tenth = 1600, tenths = samples.count / tenth
    var inRuns = 0, run = 0
    for n in 0...tenths {
      if n < tenths, meanSquare(samples[n * tenth..<(n + 1) * tenth]).squareRoot() > 0.01 {
        run += 1
      } else {
        if run >= 3 { inRuns += run }
        run = 0
      }
    }
    rms = meanSquare(samples[...]).squareRoot()
    peak = Double(samples.reduce(0) { max($0, abs($1)) })
    zeros = samples.isEmpty ? 1 : Double(samples.count { $0 == 0 }) / Double(samples.count)
    speech = tenths == 0 ? 0 : Double(inRuns) / Double(tenths)
  }

  /// Digital silence, which is what macOS gives an app that may not use the microphone. No quiet room is this quiet.
  public var isDead: Bool { peak < 1e-4 }

  /// Why the recording probably does not hold what was said, if so.
  public func warning(seconds: Double, microphone: String?) -> String? {
    guard seconds >= 1, !isDead, speech < 0.02 else { return nil }
    let from = microphone.map { " from \($0)" } ?? ""
    return "Near-silent audio\(from): speech-level sound in \(String(format: "%.0f", speech * 100))% of "
      + "\(String(format: "%.0f", seconds))s (peak \(String(format: "%.2f", peak))). Check System Settings → Sound → Input."
  }

  /// The history's columns.
  public var record: History.Record {
    func rounded(_ value: Double, _ places: Double) -> JSONValue { .real((value * places).rounded() / places) }
    return [
      "rms": rounded(rms, 1e5), "peak": rounded(peak, 1e4), "zero_frac": rounded(zeros, 1e4), "loud_frac": rounded(speech, 1e4),
    ]
  }
}
