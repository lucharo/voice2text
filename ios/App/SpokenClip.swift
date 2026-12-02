import AVFoundation

/// Phone runs only (V2T_SPEAK_LOOP, `tools/phone_kb_dictation.sh`): the app says a sentence aloud from the phone's
/// speaker every few seconds, for the keyboard's own microphone to hear while it dictates by itself (#243). The test
/// runner cannot play sound (iOS gives a background app no playback session) and the v2t app is in front then.
@MainActor final class SpokenClip: NSObject {
  static var shared: SpokenClip?
  private let synth = AVSpeechSynthesizer()
  private let sentence: String

  private var timer: Timer?

  /// Says the sentence again whenever the voice is silent: the keyboard's microphone opening can interrupt the
  /// app's audio session, and an interrupted utterance never finishes, so a delegate alone stops for good.
  init(sentence: String) {
    self.sentence = sentence
    super.init()
    timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.sayIfQuiet() }
    }
    sayIfQuiet()
  }

  private func sayIfQuiet() {
    guard !synth.isSpeaking else { return }
    try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    try? AVAudioSession.sharedInstance().setActive(true)
    let u = AVSpeechUtterance(string: sentence)
    u.voice = AVSpeechSynthesisVoice(language: "en-GB")
    u.volume = 0.25  // quiet: the phone sits beside its owner during a run
    synth.speak(u)
  }
}
