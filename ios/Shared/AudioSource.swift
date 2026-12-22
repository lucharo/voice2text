import AVFAudio

/// Where a dictation's audio comes from, as 16 kHz mono floats: the app's microphone session (`Recorder`), the
/// keyboard's web view (`WebAudioCapture`, #243), or a synthetic clip in UI tests (`FixtureAudio`).
protocol AudioSource: AnyObject, Sendable {
  var running: Bool { get }
  /// Whether iOS lets this source record; undetermined until the user has been asked.
  var permission: AVAudioApplication.recordPermission { get }
  /// Shows iOS's microphone alert, which it does once.
  func askPermission() async
  func warmUp() throws
  func coolDown()
  func begin()
  func end() -> [Float]
  /// The current recording's samples from `offset` on (empty past its end), for transcribing while recording.
  func captured(from offset: Int) -> [Float]
  /// Root-mean-square of the latest audio while recording, 0 otherwise.
  var level: Float { get }
  /// The input the session records from, nil when it is off.
  var microphone: Microphone? { get }
  /// Switches to `choice` while keeping an active session (and any audio already captured) alive (#248).
  func switchMicrophone(to choice: MicrophoneChoice) throws
}

extension AudioSource {
  var permission: AVAudioApplication.recordPermission { .granted }
  func askPermission() async {}
  func switchMicrophone(to choice: MicrophoneChoice) throws {}
}
