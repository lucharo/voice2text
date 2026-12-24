import AVFoundation
import CoreAudio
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

/// A Mac whose microphones come and go as a test says. No real one is opened.
private final class PretendMac: @unchecked Sendable {  // `lock` is held around all that changes
  static let own = InputListing(id: 81, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone")
  static let desk = InputListing(id: 109, uid: "USB-1", name: "Desk Mic")
  struct Refusal: Error {}
  struct State {
    var connected = [PretendMac.own, PretendMac.desk], defaultID: AudioDeviceID? = PretendMac.own.id, refused: AudioDeviceID?
    var isUnsure = false  // whether a microphone is there
    var asked: [AudioDeviceID] = [], opened: [Input] = [], heard: [Float] = [], switched: [String?] = []
  }

  final class Input: OpenInput {
    let id: AudioDeviceID, name: String, ears = Ears(), lost: @Sendable () -> Void
    private let mac: PretendMac
    var isAlive: Bool? { mac.now.isUnsure ? nil : mac.now.connected.contains { $0.id == id } }
    init(_ listing: InputListing, of mac: PretendMac, _ lost: @escaping @Sendable () -> Void) {
      (id, name, self.mac, self.lost) = (listing.id, listing.name, mac, lost)
    }
    func close() {}
  }

  private let lock = NSLock()
  private var state = State()
  var now: State { lock.withLock { state } }
  func change(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }

  var devices: InputDevices {
    InputDevices(
      connected: { self.now.connected },
      defaultID: {
        guard let id = self.now.defaultID else { throw Refusal() }
        return id
      },
      open: { id, lost in
        self.change { $0.asked.append(id) }
        guard id != self.now.refused, let listing = self.now.connected.first(where: { $0.id == id }) else { throw Refusal() }
        let input = Input(listing, of: self, lost)
        self.change { $0.opened.append(input) }
        return input
      })
  }

  /// The microphone a dictation is heard with, and the one it says stands in for the chosen one.
  func dictate(with microphone: Microphone) throws -> [String?] {
    let name = try microphone.start(hear: { _ in }, switched: { _ in })
    defer { microphone.stop() }
    return [name, microphone.standIn()]
  }

  /// Begins a dictation with the desk microphone, says 0.1 and unplugs it.
  func unplugWhileDictating(with microphone: Microphone, _ also: (inout State) -> Void = { _ in }) throws {
    microphone.use("USB-1")
    _ = try microphone.start(
      hear: { samples in self.change { $0.heard += samples } }, switched: { name in self.change { $0.switched.append(name) } })
    now.opened[0].ears([0.1])
    change {
      $0.connected = [Self.own]
      also(&$0)
    }
    now.opened[0].lost()
    #expect(microphone.standIn() == nil, "a switch is told by itself")  // and the loss is seen to once this answers
  }

  func waits(for what: Comment, _ isSo: (State) -> Bool) async throws {
    for _ in 0..<1_000 where !isSo(now) { try await Task.sleep(for: .milliseconds(10)) }
    try #require(isSo(now), what)
  }
}

@Test func usesTheChosenMicrophoneWheneverItIsThereAndTellsOfEachAbsenceOnce() throws {
  let mac = PretendMac(), microphone = Microphone(devices: mac.devices), own = PretendMac.own.name, desk = PretendMac.desk.name
  #expect(try mac.dictate(with: microphone) == [own, nil], "none is chosen")
  microphone.use("desk mic")
  for _ in 1...2 {
    mac.change { $0.connected = [PretendMac.own, PretendMac.desk] }
    #expect(try mac.dictate(with: microphone) == [desk, nil])
    mac.change { $0.connected = [PretendMac.own] }
    #expect(try mac.dictate(with: microphone) == [own, own])
    #expect(try mac.dictate(with: microphone) == [own, nil])
  }
}

@Test func triesAChosenMicrophoneThatDoesNotOpenAgainForEachDictation() throws {
  let mac = PretendMac(), microphone = Microphone(devices: mac.devices), own = PretendMac.own.name
  microphone.use("USB-1")
  mac.change { $0.refused = PretendMac.desk.id }
  #expect(try mac.dictate(with: microphone) == [own, own])
  #expect(try mac.dictate(with: microphone) == [own, nil])
  mac.change { $0.refused = nil }
  #expect(try mac.dictate(with: microphone) == [PretendMac.desk.name, nil])
  #expect(mac.now.asked == [109, 81, 109, 81, 109])
}

@Test func goesOnWithTheDefaultMicrophoneOnceTheChosenOneIsUnplugged() throws {
  let mac = PretendMac(), microphone = Microphone(devices: mac.devices)
  try mac.unplugWhileDictating(with: microphone)
  try #require(mac.now.opened.map(\.id) == [109, 81])
  mac.now.opened[0].ears([0.2])  // a block that was still on its way
  mac.now.opened[1].ears([0.3])
  #expect(mac.now.heard == [0.1, 0.3])
  #expect(mac.now.switched == [PretendMac.own.name])
}

@Test(arguments: [false, true])
func saysOnceThatThereIsNoMicrophoneAndGoesOnWithTheNextThereIs(refuses: Bool) async throws {
  let mac = PretendMac(), microphone = Microphone(devices: mac.devices, retryAfter: 0.01)
  try mac.unplugWhileDictating(with: microphone) { if refuses { $0.refused = PretendMac.own.id } else { $0.defaultID = nil } }
  try await mac.waits(for: "it is told") { !$0.switched.isEmpty }
  try await Task.sleep(for: .milliseconds(100))  // a few more tries
  #expect(mac.now.switched == [nil])
  mac.change { ($0.refused, $0.defaultID) = (nil, PretendMac.own.id) }
  try await mac.waits(for: "another took over") { $0.switched.count == 2 }
  #expect(mac.now.switched == [nil, PretendMac.own.name])
  mac.now.opened[1].ears([0.3])
  #expect(mac.now.heard == [0.1, 0.3])
}

@Test func keepsAMicrophoneWhileMacOSDoesNotSayWhetherItIsThere() async throws {
  let mac = PretendMac(), microphone = Microphone(devices: mac.devices, retryAfter: 0.01)
  try mac.unplugWhileDictating(with: microphone) { $0.isUnsure = true }
  try await Task.sleep(for: .milliseconds(100))  // a few more looks
  mac.now.opened[0].ears([0.2])
  #expect(mac.now.opened.count == 1)
  #expect(mac.now.heard == [0.1, 0.2])
  mac.change { $0.isUnsure = false }
  try await mac.waits(for: "another took over") { $0.switched == [PretendMac.own.name] }
}

/// Its ID can be the same again, but what was open before hears nothing more.
@Test func opensTheSameMicrophoneAgainOnceItIsBack() async throws {
  let mac = PretendMac(), microphone = Microphone(devices: mac.devices, retryAfter: 0.01)
  try mac.unplugWhileDictating(with: microphone) { ($0.connected, $0.defaultID) = ([], nil) }
  try await mac.waits(for: "it is told") { $0.switched == [nil] }
  mac.change { ($0.connected, $0.defaultID) = ([PretendMac.desk], PretendMac.desk.id) }
  try await mac.waits(for: "it is open again") { $0.switched.count == 2 }
  #expect(mac.now.switched == [nil, PretendMac.desk.name])
  try #require(mac.now.opened.map(\.id) == [109, 109])
  mac.now.opened[1].ears([0.3])
  #expect(mac.now.heard == [0.1, 0.3])
}

@Test func aNewDictationOpensAMicrophoneThatWasLostAfresh() throws {
  let mac = PretendMac(), microphone = Microphone(devices: mac.devices, retryAfter: 60)
  try mac.unplugWhileDictating(with: microphone) { ($0.connected, $0.defaultID) = ([], nil) }
  microphone.stop(keepOpenFor: 60)
  mac.change { $0.connected = [PretendMac.desk] }
  #expect(try mac.dictate(with: microphone) == [PretendMac.desk.name, nil])
  #expect(mac.now.opened.count == 2)
}

@Test func givesMacOSAMomentToNameAnotherMicrophone() throws {
  let mac = PretendMac(), microphone = Microphone(devices: mac.devices, retryAfter: 60)
  try mac.unplugWhileDictating(with: microphone) { $0.defaultID = PretendMac.desk.id }  // still
  #expect(mac.now.switched == [])
  mac.change { $0.defaultID = PretendMac.own.id }
  mac.now.opened[0].lost()
  #expect(microphone.standIn() == nil)
  #expect(mac.now.switched == [PretendMac.own.name])
}
