import AVFoundation
import CoreAudio
import V2TDictation

/// The Mac's microphone, heard at 16 kHz in one channel: what the speech models take.
///
/// It listens to one device directly at the rate that runs at and converts from there. So nothing has to guess what rate the
/// audio came at, as Python does since PortAudio moves an open stream to another device without a word (#241). When the
/// device goes away in the middle of a dictation, the default one takes over.
///
/// It is the default input, or the one to `use` while that is there. Or it is the Mac's own, whatever the default is: to open
/// a Bluetooth headset's would turn the music that plays on it into a phone call's.
///
/// `start` can take seconds with a Bluetooth microphone: call it where nothing waits.
public final class Microphone: AudioInput, @unchecked Sendable {  // what changes is touched on `control` only
  public struct Failure: LocalizedError {
    public let errorDescription: String?
    init(_ text: String, _ status: OSStatus = noErr) { errorDescription = status == noErr ? text : "\(text) (Core Audio error \(status))" }
  }

  private let control = DispatchQueue(label: "v2t.microphone", qos: .userInteractive)
  private var input: (any OpenInput)?, switched: (@Sendable (String?) -> Void)?, closing: DispatchWorkItem?
  private var defaultChanged: PropertyListener?
  /// The one to use, whether another stands in for it, and whether that was told.
  private var wanted = "", isMissing = false, isTold = false
  /// The next look for a microphone in place of a lost one, nil while none is lost, and whether it was told that there is none.
  private var retry: DispatchWorkItem?, isUnheard = false
  private let isOwn: Bool, devices: InputDevices, retryAfter: Double

  /// `own`: the Mac's own microphone, not the default input.
  public convenience init(own: Bool = false) { self.init(own: own, devices: .coreAudio) }

  init(own: Bool = false, devices: InputDevices, retryAfter: Double = 0.5) {
    (isOwn, self.devices, self.retryAfter) = (own, devices, retryAfter)
    if own { return }
    defaultChanged = PropertyListener(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, on: control) {
      [weak self] in self?.replaceLostInput()
    }
  }

  public func use(_ microphone: String) {
    control.async { [self] in
      guard microphone != wanted else { return }
      (wanted, isMissing, isTold) = (microphone, false, false)
    }
  }

  public func standIn() -> String? {
    control.sync {
      guard isMissing, !isTold, let input else { return nil }
      isTold = true
      return input.name
    }
  }

  /// Hears the microphone until `stop`, and gives its name. `hear` gets the audio in order, a few milliseconds at a time;
  /// `switched` the name of a microphone that took over, or nil while there is none. Neither may call back in here.
  public func start(hear: @escaping @Sendable ([Float]) -> Void, switched: @escaping @Sendable (String?) -> Void) throws -> String {
    try control.sync {
      closing?.cancel()
      if let retry {
        retry.cancel()
        self.retry = nil
        close()  // it may be there again, but this no longer hears it
      }
      if isOwn { try open(InputDevice.ownID()) } else { try openWanted() }
      (self.switched, isUnheard) = (switched, false)
      input!.ears.hear = hear
      return input!.name
    }
  }

  /// Opens the one to use, or the default where that is missing or does not open.
  private func openWanted() throws {
    if let device = InputListing.find(wanted, in: devices.connected()) {
      do {
        try open(device)
        (isMissing, isTold) = (false, false)
        return
      } catch { log("\(error.localizedDescription), so the default microphone stands in") }
    }
    try open(devices.defaultID())
    isMissing = !wanted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func open(_ device: AudioDeviceID) throws {
    if input?.id == device, input?.isAlive == true { return }
    close()
    input = try devices.open(device, replaceOnceLost)
  }

  deinit { input?.close() }

  /// Hears nothing more, from here on. The device stays open for `seconds`, so that a `start` by then has no wait.
  public func stop(keepOpenFor seconds: Double = 0) {
    control.sync {
      input?.ears.hear = nil
      switched = nil
      closing?.cancel()
      let work = DispatchWorkItem { [weak self] in self?.close() }
      closing = work
      if seconds > 0 { control.asyncAfter(deadline: .now() + seconds, execute: work) } else { work.perform() }
    }
  }

  private func close() {
    guard let input else { return }
    self.input = nil
    input.ears.hear = nil  // it runs on for a moment, and the next dictation may have begun by then
    DispatchQueue.global(qos: .userInitiated).async { input.close() }  // about 0.1 s, and nothing here waits for it
  }

  private var replaceOnceLost: @Sendable () -> Void {
    { [weak self] in
      guard let self else { return }
      control.async { self.replaceLostInput() }
    }
  }

  /// A microphone switched off: the dictation goes on with the default one, now or once macOS has another.
  private func replaceLostInput(again: Bool = false) {
    guard !isOwn, let switched, let lost = input else { return }
    let isAlive = lost.isAlive
    if retry == nil {
      if isAlive == nil { control.asyncAfter(deadline: .now() + retryAfter) { [weak self] in self?.replaceLostInput() } }
      guard isAlive == false else { return }
    }
    retry?.cancel()
    guard let device = try? devices.defaultID(), device != lost.id || isAlive == true,
      let next = try? devices.open(device, replaceOnceLost)
    else {
      if again, !isUnheard {  // not at once: macOS may take a moment to name another
        isUnheard = true
        switched(nil)
      }
      let work = DispatchWorkItem { [weak self] in self?.replaceLostInput(again: true) }
      retry = work
      return control.asyncAfter(deadline: .now() + retryAfter, execute: work)
    }
    (retry, isUnheard) = (nil, false)
    let hear = lost.ears.hear
    close()
    next.ears.hear = hear
    input = next
    switched(next.name)
  }
}

extension Microphone {
  /// Whether another program hears a microphone now, as in a call. Before macOS 14.4 there is no telling, and it is false.
  static func isUsedElsewhere() -> Bool {
    let own = [getpid(), getppid()]  // the Mac app, and this
    return objects(kAudioHardwarePropertyProcessObjectList).contains { process in
      var pid: pid_t = 0, hears: UInt32 = 0
      return read(process, kAudioProcessPropertyIsRunningInput, into: &hears) == noErr && hears != 0
        && read(process, kAudioProcessPropertyPID, into: &pid) == noErr && !own.contains(pid)
    }
  }
}

/// A microphone as Core Audio lists it.
struct InputListing: Equatable {
  let id: AudioDeviceID, uid: String, name: String

  /// The one with the ID `wanted`, else the first of that name, in capitals or not (`_match_coreaudio_device` in v2t/app.py).
  static func find(_ wanted: String, in list: @autoclosure () -> [InputListing]) -> AudioDeviceID? {
    let wanted = wanted.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !wanted.isEmpty else { return nil }
    let list = list(), found = list.first { $0.uid == wanted } ?? list.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
    return found?.id
  }
}

/// Where a `Microphone` gets its devices. `open` is given what to call once the device goes away.
struct InputDevices: Sendable {
  let connected: @Sendable () -> [InputListing]
  let defaultID: @Sendable () throws -> AudioDeviceID
  let open: @Sendable (AudioDeviceID, @escaping @Sendable () -> Void) throws -> any OpenInput

  static let coreAudio = InputDevices(
    connected: { InputDevice.connected() }, defaultID: { try InputDevice.defaultID() }, open: { try InputDevice($0, lost: $1) })
}

protocol OpenInput: AnyObject, Sendable {
  var id: AudioDeviceID { get }
  var name: String { get }
  var ears: Ears { get }
  var isAlive: Bool? { get }  // nil while macOS does not say: it may well be heard
  func close()
}

/// Who gets a device's audio now. Its lock lets a `stop` wait for a block already on its way.
final class Ears: @unchecked Sendable {
  private let lock = NSLock()
  private var current: (@Sendable ([Float]) -> Void)?

  var hear: (@Sendable ([Float]) -> Void)? {
    get { lock.withLock { current } }
    set { lock.withLock { current = newValue } }
  }
  func callAsFunction(_ samples: [Float]) { lock.withLock { current?(samples) } }
}

/// One device, open.
private final class InputDevice: OpenInput, @unchecked Sendable {  // `converter` is touched on `audio` only
  let id: AudioDeviceID, name: String, ears = Ears()
  private let audio = DispatchQueue(label: "v2t.microphone.audio", qos: .userInteractive)
  private var converter: SpeechAudio?, process: AudioDeviceIOProcID?, listeners: [PropertyListener] = []

  static func defaultID() throws -> AudioDeviceID {
    var id = AudioDeviceID(kAudioObjectUnknown)
    let status = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, into: &id)
    guard status == noErr, id != kAudioObjectUnknown else { throw Microphone.Failure("This Mac has no microphone", status) }
    return id
  }

  /// A Mac mini has none, unless its display does.
  static func ownID() throws -> AudioDeviceID {
    let device = connected().first { device in
      ["macbook", "built-in", "imac", "studio display"].contains(where: device.name.lowercased().contains)
    }
    guard let device else { throw Microphone.Failure("This Mac has no microphone of its own") }
    return device.id
  }

  /// The microphones there are now.
  static func connected() -> [InputListing] {
    objects(kAudioHardwarePropertyDevices).filter { format(of: $0).mChannelsPerFrame > 0 }.map {
      InputListing(id: $0, uid: text(of: $0, kAudioDevicePropertyDeviceUID) ?? "", name: text(of: $0, kAudioObjectPropertyName) ?? "")
    }
  }

  private static func text(of id: AudioDeviceID, _ property: AudioObjectPropertySelector) -> String? {
    var text: Unmanaged<CFString>?
    _ = read(id, property, into: &text)
    return text.map { $0.takeRetainedValue() as String }
  }

  init(_ id: AudioDeviceID, lost: @escaping @Sendable () -> Void) throws {
    (self.id, name) = (id, Self.text(of: id, kAudioObjectPropertyName) ?? "The microphone")

    converter = SpeechAudio(from: Self.format(of: id))
    listeners = [
      // another app, or a headset that starts to listen, changes the rate under an open microphone
      PropertyListener(id, kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput, on: audio) { [weak self] in
        self?.converter = SpeechAudio(from: Self.format(of: id))
      },
      PropertyListener(id, kAudioDevicePropertyDeviceIsAlive, on: audio, lost),
    ]
    var status = AudioDeviceCreateIOProcIDWithBlock(&process, id, audio) { [weak self, ears] _, input, _, _, _ in
      if let samples = self?.converter?.convert(input), !samples.isEmpty { ears(samples) }
    }
    if status == noErr { status = AudioDeviceStart(id, process) }
    guard status == noErr else {
      close()
      throw Microphone.Failure("\(self.name) did not start", status)
    }
  }

  var isAlive: Bool? {
    var alive: UInt32 = 0
    let status = read(id, kAudioDevicePropertyDeviceIsAlive, into: &alive)
    if status == noErr { return alive != 0 }
    return status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError ? false : nil
  }

  func close() {
    listeners = []
    guard let process else { return }
    AudioDeviceStop(id, process)
    AudioDeviceDestroyIOProcID(id, process)
  }

  private static func format(of id: AudioDeviceID) -> AudioStreamBasicDescription {
    var format = AudioStreamBasicDescription()
    _ = read(id, kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeInput, into: &format)
    return format
  }
}

/// Makes a device's audio into what the speech models take: 16 kHz, one channel (the first).
final class SpeechAudio {
  static let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
  private let source: AVAudioFormat, converter: AVAudioConverter

  /// Nil for anything but Core Audio's own 32-bit floats, which it gives unless asked otherwise.
  init?(from format: AudioStreamBasicDescription) {
    guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32,
      let source = AVAudioFormat(standardFormatWithSampleRate: format.mSampleRate, channels: 1),
      let converter = AVAudioConverter(from: source, to: Self.format)
    else { return nil }
    (self.source, self.converter) = (source, converter)
    converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
  }

  /// What `input` adds. The converter keeps the last fraction of a millisecond for the next one.
  func convert(_ input: UnsafePointer<AudioBufferList>) -> [Float] {
    guard let first = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)).first, first.mNumberChannels > 0,
      let data = first.mData?.assumingMemoryBound(to: Float.self)
    else { return [] }
    let channels = Int(first.mNumberChannels), count = Int(first.mDataByteSize) / MemoryLayout<Float>.size / channels
    let room = Double(count) * Self.format.sampleRate / source.sampleRate + 64
    guard count > 0, let mono = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count)),
      let speech = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(room))
    else { return [] }
    mono.frameLength = AVAudioFrameCount(count)
    for n in 0..<count { mono.floatChannelData![0][n] = data[n * channels] }

    nonisolated(unsafe) var given: AVAudioPCMBuffer? = mono
    converter.convert(to: speech, error: nil) { _, status in
      defer { given = nil }
      status.pointee = given == nil ? .noDataNow : .haveData
      return given
    }
    return Array(UnsafeBufferPointer(start: speech.floatChannelData![0], count: Int(speech.frameLength)))
  }
}

/// Calls back on `queue` when a property of a Core Audio object changes, for as long as this lives.
private final class PropertyListener {
  private let object: AudioObjectID, queue: DispatchQueue, block: AudioObjectPropertyListenerBlock
  private var address: AudioObjectPropertyAddress

  init(
    _ object: AudioObjectID, _ property: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, on queue: DispatchQueue, _ changed: @escaping @Sendable () -> Void
  ) {
    (self.object, self.queue, block) = (object, queue, { _, _ in changed() })
    address = AudioObjectPropertyAddress(mSelector: property, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
  }

  deinit { AudioObjectRemovePropertyListenerBlock(object, &address, queue, block) }
}

private func read<Value>(
  _ object: AudioObjectID, _ property: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
  into value: inout Value
) -> OSStatus {
  var address = AudioObjectPropertyAddress(mSelector: property, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  var size = UInt32(MemoryLayout<Value>.size)
  return withUnsafeMutableBytes(of: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!) }
}

/// A list Core Audio itself keeps, such as its devices.
private func objects(_ property: AudioObjectPropertySelector) -> [AudioObjectID] {
  let system = AudioObjectID(kAudioObjectSystemObject)
  var address = AudioObjectPropertyAddress(
    mSelector: property, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  var size: UInt32 = 0
  guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
  var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
  guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
  return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}
