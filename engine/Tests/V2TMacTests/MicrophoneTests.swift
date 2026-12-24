import AVFoundation
import Testing

@testable import V2TMac

/// What a device gives, block by block: `tone` in the first of two channels, noise in the other.
private func convert(rate: Double, tone: Double, block: Int = 512, seconds: Double = 2) throws -> [Float] {
  let format = AudioStreamBasicDescription(
    mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 8,
    mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
  let audio = try #require(SpeechAudio(from: format)), total = Int(rate * seconds)
  return stride(from: 0, to: total, by: block).flatMap { start in
    var samples = (start..<min(start + block, total)).flatMap { n in
      [Float(0.5 * sin(2 * .pi * tone * Double(n) / rate)), Float.random(in: -1...1)]
    }
    return samples.withUnsafeMutableBytes { bytes in
      var list = AudioBufferList(
        mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
      return audio.convert(&list)
    }
  }
}

/// How loud `tone` is in the middle of `samples`, and how loud everything else.
private func split(_ samples: [Float], tone: Double) -> (tone: Double, rest: Double) {
  let middle = samples.dropFirst(4_000).prefix(16_000).map(Double.init)
  func part(_ wave: (Double) -> Double) -> Double {
    2 * middle.enumerated().reduce(0) { $0 + $1.element * wave(2 * .pi * tone * Double($1.offset) / 16_000) } / Double(middle.count)
  }
  let (s, c) = (part(sin), part(cos))
  let rest = middle.enumerated().reduce(0) { sum, sample in
    let at = 2 * .pi * tone * Double(sample.offset) / 16_000
    return sum + pow(sample.element - s * sin(at) - c * cos(at), 2)
  }
  return (hypot(s, c), (rest / Double(middle.count)).squareRoot())
}

@Test(arguments: [(8_000.0, 512), (16_000, 512), (24_000, 480), (44_100, 512), (48_000, 15), (96_000, 1_024)])
func hearsADeviceAtAnyRateAs16kHzWithoutSeams(rate: Double, block: Int) throws {
  let samples = try convert(rate: rate, tone: 440, block: block)
  #expect(abs(samples.count - 32_000) < 100)
  let (tone, rest) = split(samples, tone: 440)
  #expect(abs(tone - 0.5) < 0.005)
  #expect(rest < 0.001, "a seam between two blocks, or the other channel")
}

@Test func leavesOutWhat16kHzCannotHold() throws {
  let samples = try convert(rate: 48_000, tone: 12_000)  // would come back as 4 kHz
  #expect(split(samples, tone: 4_000).tone < 0.001)
}

@Test func findsAMicrophoneByItsIDOrItsName() {
  let list = [
    InputListing(id: 81, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone"),
    InputListing(id: 109, uid: "USB-1", name: "Desk Mic"), InputListing(id: 110, uid: "USB-2", name: "Desk Mic"),
    InputListing(id: 111, uid: "", name: ""),
  ]
  let found = ["USB-2", " desk mic ", "macbook pro MICROPHONE", "usb-2", "AirPods", "  ", ""].map { InputListing.find($0, in: list) }
  #expect(found == [110, 109, 81, nil, nil, nil, nil])
}
