@preconcurrency import AVFoundation

/// Microphone capture as 16 kHz mono floats. The engine keeps running between dictations while the session
/// is warm, so a dictation the keyboard starts from the background begins instantly: iOS lets a background
/// app keep an audio session it started in the foreground, never start a new one.
final class Recorder: AudioSource, @unchecked Sendable {
  private let engine = AVAudioEngine()
  private let lock = NSLock()
  private var samples: [Float] = []
  private var capturing = false
  private var converter: AVAudioConverter?
  private var resetConverter = false
  private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
  private(set) var running = false
  private var lastLevel: Float = 0
  /// Called on the main actor if iOS stops the audio engine unexpectedly (e.g. a route/format change).
  var onUnexpectedStop: (@MainActor @Sendable () -> Void)?
  private var configObserver: NSObjectProtocol?

  init() {
    configObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      guard let self, self.running, !self.engine.isRunning else { return }
      MainActor.assumeIsolated { self.onUnexpectedStop?() }
    }
  }

  deinit {
    if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
  }

  var level: Float { lock.lock(); defer { lock.unlock() }; return capturing ? lastLevel : 0 }

  /// Activates the audio session and starts the input tap (call from the foreground).
  ///
  /// Set up so other apps' music plays as it would without v2t, since the input runs between dictations too:
  /// mode default rather than measurement (which "disables some dynamics processing on input and output
  /// resulting in a lower output playback level", AVAudioSessionTypes.h). With the iPhone microphone chosen
  /// (the default), Bluetooth headphones are A2DP output only, so they stay in music mode; choosing the
  /// connected microphone allows HFP, which turns them into a mono call headset while the session is on.
  func warmUp() throws {
    guard !running else { return }
    let session = AVAudioSession.sharedInstance()
    let choice = Settings.shared.microphoneChoice
    try session.setCategory(.playAndRecord, mode: .default, options: Self.options(for: choice))
    // iOS mutes haptics and system sounds while an app records, and the input runs for the whole warm session:
    // without this the keyboard's key haptics and clicks go quiet for as long as the mic is ready
    try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
    try session.setActive(true)
    // a wired headset would otherwise take over the input even with the iPhone's microphone chosen
    let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }
    try? session.setPreferredInput(choice == .iPhone ? builtIn : nil)
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      release()
      throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Microphone input format is unavailable."])
    }
    let conv = AVAudioConverter(from: format, to: target)
    lock.lock(); converter = conv; resetConverter = false; lock.unlock()
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in self?.append(buffer) }
    engine.prepare()
    do {
      try engine.start()
    } catch {
      // roll back, so a retry does not install a second tap on the same bus (which crashes)
      release()
      throw error
    }
    running = true
  }

  /// Stops the tap and releases the microphone (the orange dot goes away). A dictation in progress is dropped.
  func coolDown() {
    guard running else { return }
    release()
    running = false
  }

  static func options(for choice: MicrophoneChoice) -> AVAudioSession.CategoryOptions {
    let base: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay]
    return choice == .iPhone ? base : base.union(.allowBluetoothHFP)
  }

  var microphone: Microphone? {
    guard running, let input = AVAudioSession.sharedInstance().currentRoute.inputs.first else { return nil }
    return Microphone(name: input.portName)
  }

  private func release() {
    lock.lock(); capturing = false; samples = []; lastLevel = 0; resetConverter = false; lock.unlock()
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    engine.reset()
    lock.lock(); converter = nil; lock.unlock()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  func begin() {
    lock.lock(); samples = []; lastLevel = 0; capturing = true; resetConverter = true; lock.unlock()
  }

  func end() -> [Float] {
    lock.lock(); defer { lock.unlock() }
    capturing = false
    let out = samples
    samples = []
    return out
  }

  func captured(from offset: Int) -> [Float] {
    lock.lock(); defer { lock.unlock() }
    return capturing && offset < samples.count ? Array(samples[max(0, offset)...]) : []
  }

  private func append(_ buffer: AVAudioPCMBuffer) {
    lock.lock()
    let on = capturing
    let conv = converter
    let shouldReset = resetConverter
    if shouldReset { resetConverter = false }
    lock.unlock()
    guard on, let conv else { return }
    if shouldReset { conv.reset() }
    let ratio = target.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
    guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
    nonisolated(unsafe) var fed = false
    var error: NSError?
    conv.convert(to: out, error: &error) { _, status in
      if fed { status.pointee = .noDataNow; return nil }
      fed = true
      status.pointee = .haveData
      return buffer
    }
    guard error == nil, let ch = out.floatChannelData else { return }
    let chunk = Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
    let rms = chunk.isEmpty ? 0 : (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot()
    lock.lock(); if capturing { samples += chunk; lastLevel = rms }; lock.unlock()
  }
}
