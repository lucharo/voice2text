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
  try file.read(into: buffer)
  let channels = (0..<Int(format.channelCount)).map {
    UnsafeBufferPointer(start: buffer.floatChannelData![$0], count: Int(buffer.frameLength))
  }
  if channels.count == 1 { return Array(channels[0]) }
  return channels[0].indices.map { at in channels.reduce(0) { $0 + $1[at] } / Float(channels.count) }
}
