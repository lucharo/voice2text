import AVFoundation
import Foundation
import Testing
@testable import V2T

/// Which microphone the session records from: the App Group keys the keyboard reads it from.
struct MicrophoneTests {
  let defaults = UserDefaults(suiteName: "v2t-mic-\(UUID().uuidString)")!
  func sessionLastBeat(_ ago: TimeInterval) {
    defaults.set(Date().timeIntervalSince1970 - ago, forKey: DictationChannel.heartbeatKey)
  }

  @Test func theKeyboardReadsTheMicrophoneTheAppWrote() {
    sessionLastBeat(0)
    DictationChannel.writeMicrophone(Microphone(name: "Headset Microphone"), to: defaults)

    #expect(DictationChannel.readMicrophone(from: defaults) == Microphone(name: "Headset Microphone"))
  }

  /// iOS may end the app mid-session: the keyboard must not go on naming that session's microphone.
  @Test func aSessionThatDiedNamesNoMicrophone() {
    sessionLastBeat(60)
    DictationChannel.writeMicrophone(Microphone(name: "Headset Microphone"), to: defaults)

    #expect(DictationChannel.readMicrophone(from: defaults) == nil)
  }

  @Test func noSessionClearsTheMicrophone() {
    sessionLastBeat(0)
    DictationChannel.writeMicrophone(Microphone(name: "Headset Microphone"), to: defaults)

    DictationChannel.writeMicrophone(nil, to: defaults)

    #expect(DictationChannel.readMicrophone(from: defaults) == nil)
  }

  @Test func neverWrittenReadsAsNone() {
    #expect(DictationChannel.readMicrophone(from: defaults) == nil)
  }

  /// With the iPhone's microphone (the default), music on Bluetooth headphones must not turn into call audio.
  @Test func theIPhoneMicrophoneLeavesHeadphonesInMusicMode() {
    #expect(Recorder.options(for: .iPhone) == [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay])
  }

  @Test func theConnectedMicrophoneAllowsABluetoothHeadset() {
    #expect(Recorder.options(for: .connected) == [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay, .allowBluetoothHFP])
  }

  @Test func theIPhoneMicrophoneIsTheDefault() {
    #expect(Settings(defaults: defaults).microphoneChoice == .iPhone)
  }

  /// Neither microphone option ducks other apps' playback (#112).
  @Test func neitherChoiceDucksOtherAppsAudio() {
    for choice in MicrophoneChoice.allCases {
      let opts = Recorder.options(for: choice)
      #expect(opts.contains(.mixWithOthers))
      #expect(!opts.contains(.duckOthers))
    }
  }

  /// Simulator measurement for #112: configuring AVAudioSession as Recorder does keeps mode .default, leaves
  /// outputVolume unchanged, never sets .duckOthers or .allowBluetoothHFP for .iPhone, and cleanly deactivates.
  @Test func audioSessionKeepsDefaultModeAndUnchangedOutputVolume() throws {
    let session = AVAudioSession.sharedInstance()
    let volumeBefore = session.outputVolume
    try session.setCategory(.playAndRecord, mode: .default, options: Recorder.options(for: .iPhone))
    try session.setActive(true)
    defer { try? session.setActive(false, options: .notifyOthersOnDeactivation) }

    #expect(session.category == .playAndRecord)
    #expect(session.mode == .default)
    #expect(session.categoryOptions.contains(.mixWithOthers))
    #expect(session.categoryOptions.contains(.allowBluetoothA2DP))
    #expect(!session.categoryOptions.contains(.duckOthers))
    #expect(!session.categoryOptions.contains(.allowBluetoothHFP))
    #expect(abs(session.outputVolume - volumeBefore) < 0.001)
  }
}
