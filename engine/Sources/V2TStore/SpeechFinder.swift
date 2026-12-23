import Foundation

/// Finds each stretch of speech in what a microphone hears at 16 kHz, by its loudness against the room's own noise. For the
/// wake phrase, so it leaves out what was said during a call or a dictation, or in the middle of a sentence (`Segmenter` and
/// `Listener.feed` in v2t/wake.py).
public struct SpeechFinder: Sendable {
  /// A stretch of up to 2.5 s after a pause, with the 0.15 s before it.
  public struct Speech: Equatable, Sendable {
    /// In samples since the finder began.
    public let range: Range<Int>
    /// How loud the room was before it, in dB of full scale.
    public let floor: Double
  }

  /// Speech is this much louder than the room, and never quieter than `quietest`, in dB of full scale.
  public static let margin = 9.0, quietest = -55.0

  private static let frame = 480, window = 1600, callCheck = 8000  // samples: 0.03 s, 0.1 s, 0.5 s
  private static let shortest = 8, longest = 83, pause = 10, onset = 5  // frames

  /// Samples so far.
  public private(set) var heard = 0
  /// Heard, but too few for the next frame yet.
  private var rest: [Float] = []
  /// Of the last 3 s, a frame each.
  private var levels: [Double] = []

  // frames
  private var before = 0, loud = 0, gap = 0  // while nobody speaks: to keep as the onset, loud and quiet ones in a row
  private var length = 0, quiet = 0  // of the speech in hand, and since its last word
  private var floorBefore = quietest, opens = true
  /// The last one was cut at its longest, and nobody has paused since.
  private var runsOn = false

  private var callChecked = -callCheck, callEnd = 0
  /// Since the call, a tenth of a second each, while whoever spoke in it speaks on.
  private var sinceCall: [Double]?

  public init() {}

  /// Takes the next audio and gives the speech that ended in it. What is heard while `isResting` is nobody's phrase, nor
  /// is a call's, which `isInCall` is asked about every half second.
  public mutating func hear(_ samples: [Float], isResting: Bool = false, isInCall: () -> Bool = { false }) -> [Speech] {
    heard += samples.count
    if heard - callChecked >= Self.callCheck {
      callChecked = heard
      if isInCall() { (callEnd, sinceCall) = (heard + Self.callCheck, []) }
    }
    if isResting || heard <= callEnd {
      restart()
      rest = []
      return []
    }
    rest += samples
    if sinceCall != nil {
      waitForPause()
      return []
    }
    var found: [Speech] = []
    let first = heard - rest.count, frames = rest.count / Self.frame
    for n in 0..<frames {
      let start = n * Self.frame
      if let length = add(Self.level(rest[start..<start + Self.frame])) {
        let end = first + start + Self.frame
        found.append(Speech(range: end - length * Self.frame..<end, floor: floorBefore))
      }
    }
    rest.removeFirst(frames * Self.frame)
    return found
  }

  /// Drops the speech in hand: what follows is not part of it.
  public mutating func restart() {
    (before, loud, length, quiet, runsOn) = (0, 0, 0, 0, false)
  }

  /// The room's own noise, in dB of full scale: the quiet end of the last 3 s.
  public var floor: Double { levels.count < 10 ? Self.quietest : quietEnd }

  /// Takes the room to be this loud, whatever was said in the last 3 s.
  public mutating func settle(at floor: Double) { levels = Array(repeating: floor, count: 10) }

  /// In dB of full scale.
  public static func level(_ samples: some Collection<Float>) -> Double {
    10 * log10(samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(max(1, samples.count)) + 1e-12)
  }

  /// The 20th percentile.
  private var quietEnd: Double {
    let sorted = levels.sorted(), place = 0.2 * Double(sorted.count - 1), below = Int(place)
    return sorted[below] + (sorted[min(below + 1, sorted.count - 1)] - sorted[below]) * (place - Double(below))
  }

  /// Takes a frame. Gives the length of the speech it ended.
  private mutating func add(_ level: Double) -> Int? {
    let isSpeech = levels.count >= 10 && level > max(quietEnd + Self.margin, Self.quietest)
    defer { levels = levels.suffix(99) + [level] }
    guard length > 0 else {
      (loud, gap) = isSpeech ? (loud + 1, 0) : (0, gap + 1)
      if gap >= Self.pause { runsOn = false }
      if loud < 2 {
        before = min(before + 1, Self.onset)
      } else {
        (floorBefore, opens) = (floor, !runsOn)
        (length, quiet, before) = (before + 1, 0, 0)
      }
      return nil
    }
    length += 1
    quiet = isSpeech ? 0 : quiet + 1
    guard quiet >= Self.pause || length >= Self.longest else { return nil }
    runsOn = quiet < Self.pause
    defer { (length, quiet, loud) = (0, 0, 0) }
    return length - quiet >= Self.shortest && opens ? length : nil
  }

  /// Whoever speaks as a call ends began during it, so nothing counts until they pause. Where the room has become too loud
  /// for that, 10 s of one steady sound are taken for the room: speech swings far wider.
  private mutating func waitForPause() {
    while let levels = sinceCall, rest.count >= Self.window {
      let level = Self.level(rest[..<Self.window]), isLoud = level > max(floor + Self.margin, Self.quietest)
      let last: [Double] = levels.suffix(99) + [level], low = last.min()!
      rest.removeFirst(Self.window)
      sinceCall = last
      guard !isLoud || (last.count == 100 && last.max()! - low <= 6 && level <= low + 3) else { continue }
      if isLoud { self.levels = last }
      (sinceCall, rest) = (nil, [])
    }
  }
}
