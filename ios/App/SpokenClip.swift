import AVFoundation

/// Phone runs only (V2T_SPEAK_LOOP, `tools/phone_kb_dictation.sh`): the app says a sentence aloud from the phone's
/// speaker every few seconds, for the keyboard's own microphone to hear while it dictates by itself (#243). The test
/// runner cannot play sound (iOS gives a background app no playback session) and the v2t app is in front then.
@MainActor final class SpokenClip: NSObject, AVSpeechSynthesizerDelegate {
  static var shared: SpokenClip?
  private let synth = AVSpeechSynthesizer()
  private let sentence: String

  init(sentence: String) {
    self.sentence = sentence
    super.init()
    synth.delegate = self
    try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    try? AVAudioSession.sharedInstance().setActive(true)
    say()
  }

  private func say() {
    let u = AVSpeechUtterance(string: sentence)
    u.voice = AVSpeechSynthesisVoice(language: "en-GB")
    synth.speak(u)
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    MainActor.assumeIsolated {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.say() }
    }
  }
}
