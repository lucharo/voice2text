import AVFoundation
import V2TMac

/// A 16 kHz audio file as mono samples, its channels averaged. Another rate is refused, as grid.py's `load_audio` does.
public func readAudio(_ url: URL) throws -> [Float] {
  let file = try AVAudioFile(forReading: url), format = file.processingFormat
  guard format.sampleRate == 16_000 else {
    throw EngineError("\(url.lastPathComponent) is \(format.sampleRate) Hz, not 16000")
  }
  guard file.length > 0 else { return [] }
  guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
    throw EngineError("cannot read \(url.lastPathComponent)")
  }
  var channels = [[Float]](repeating: [], count: Int(format.channelCount))
  // one read can stop short of the end: up to 45 ms short in a 32-bit WAV from libsndfile
  while file.framePosition < file.length {
    try file.read(into: buffer)
    guard buffer.frameLength > 0 else { break }
    for at in channels.indices {
      channels[at] += UnsafeBufferPointer(start: buffer.floatChannelData![at], count: Int(buffer.frameLength))
    }
  }
  if channels.count == 1 { return channels[0] }
  return channels[0].indices.map { at in channels.reduce(0) { $0 + $1[at] } / Float(channels.count) }
}
