import Foundation
import Testing
import V2TKeyboardCore
@testable import V2T

/// Settings › Keyboard › Dictate with: what the iPhone's keys do to start a dictation.
struct DictationKeysTests {
  @Test func holdingSpaceIsTheDefaultAndTheChoiceIsKept() throws {
    let name = "v2t.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let settings = Settings(defaults: defaults)
    #expect(settings.dictationKeys == DictationKeys(with: .holdSpace, micOnRight: false))

    settings.dictationKeys = DictationKeys(with: .both, micOnRight: true)
    #expect(Settings(defaults: defaults).dictationKeys == DictationKeys(with: .both, micOnRight: true))

    settings.previewDictateWith = .micKey  // a UI test's run
    #expect(settings.dictationKeys.with == .micKey)
    settings.previewDictateWith = nil
    #expect(settings.dictationKeys.with == .both)
  }

  @Test(arguments: [
    (DictationKeys(with: .holdSpace), true, MicKeyPlace.off),
    (DictationKeys(with: .holdSpace, micOnRight: true), true, .off),
    (DictationKeys(with: .micKey), false, .left),
    (DictationKeys(with: .micKey, micOnRight: true), false, .right),
    (DictationKeys(with: .both), true, .left),
    (DictationKeys(with: .both, micOnRight: true), true, .right),
  ])
  func everyChoiceLeavesAWayToDictate(_ keys: DictationKeys, holdsSpace: Bool, mic: MicKeyPlace) {
    #expect(keys.holdsSpace == holdsSpace)
    #expect(keys.mic == mic)
  }
}
