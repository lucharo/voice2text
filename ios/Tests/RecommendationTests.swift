import Testing
@testable import V2T

struct RecommendationTests {
  @Test func appleIntelligencePhonesGetCohereNanoAndAppleCleanup() {
    let r = Recommendation.choose(for: .init(appleIntelligence: true, appleIntelligenceCompatible: true, model: "iPhone17,1"))
    #expect([r.speech.rawValue, r.cleanup.rawValue] == ["cohereNano", "appleIntelligence"])
    #expect(r.measured)
  }

  @Test func onlyTheMeasuredIPhone16ProCountsAsMeasured() {
    let r = Recommendation.choose(for: .init(appleIntelligence: true, appleIntelligenceCompatible: true, model: "iPhone16,1"))
    #expect(r.speech.rawValue == "cohereNano")
    #expect(!r.measured)
  }

  @Test func appleIntelligenceTurnedOffKeepsCohereNanoWithoutCleanup() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: true))
    #expect([r.speech.rawValue, r.cleanup.rawValue] == ["cohereNano", "dictionaryOnly"])
  }

  /// A phone that can never run Apple Intelligence (an iPhone 12 Pro) is not told it is merely off.
  @Test func greyedCleanupSaysWhyForADeviceThatCannotRunAppleIntelligence() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false))

    #expect(r.cleanupUnavailable == "This iPhone can't run Apple Intelligence. Download Faster cleanup in Advanced.")
  }

  @Test func greyedCleanupSaysAppleIntelligenceIsOffWhereItCouldBeTurnedOn() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: true))

    #expect(r.cleanupUnavailable == "Turn on Apple Intelligence in iOS Settings, or download Faster cleanup in Advanced.")
  }

  @Test func greyedCleanupNamesTheIPad() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, deviceName: "iPad"))

    #expect(r.cleanupUnavailable == "This iPad can't run Apple Intelligence. Download Faster cleanup in Advanced.")
  }

  /// Advanced offers no Faster cleanup where dictation itself is off, so the line doesn't send anyone there.
  @Test func greyedCleanupOffersNoDownloadWhereDictationIsNotSupported() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, model: "iPhone13,3"))

    #expect(r.cleanupUnavailable == "This iPhone can't run Apple Intelligence.")
  }

  @Test func anAppleIntelligencePhoneIsTheFullTier() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: true, model: "iPhone17,1"))

    #expect(r.tier == .full)
  }

  @Test func anA15PhoneIsTranscriptionOnlyAndUntested() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, model: "iPhone14,5"))  // iPhone 13

    #expect(r.tier == .untested)
    #expect(r.untestedLine == "Not yet tested on this iPhone model.")
  }

  @Test func anA14PhoneIsNotSupportedYet() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, model: "iPhone13,3"))  // iPhone 12 Pro

    #expect(r.tier == .notSupported)
    #expect([r.notSupportedMessage, r.notSupportedReason] == [
      "Dictation isn't supported on this iPhone yet. The keyboard still works for typing.",
      "These iPhone models have not passed a test run.",
    ])
  }

  @Test func anA13PhoneIsNotSupportedYet() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, model: "iPhone12,8"))  // iPhone SE (2nd generation)

    #expect(r.tier == .notSupported)
  }

  /// An identifier the table does not know (a phone released later, the Simulator's "arm64") is never blocked.
  @Test func anUnknownIdentifierIsUntestedNotBlocked() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, model: "iPhone99,1"))

    #expect(r.tier == .untested)
  }

  @Test func anA14IPadIsNotSupportedYetAndSaysIPad() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, model: "iPad13,18", deviceName: "iPad"))  // iPad (10th generation)

    #expect(r.tier == .notSupported)
    #expect([r.notSupportedMessage, r.notSupportedReason] == [
      "Dictation isn't supported on this iPad yet. The keyboard still works for typing.",
      "These iPad models have not passed a test run.",
    ])
  }

  @Test func otherPhonesGetParakeetBecauseOfTheA16LoadFailure() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false))
    #expect([r.speech.rawValue, r.cleanup.rawValue] == ["parakeet", "dictionaryOnly"])
    #expect(!r.measured)
  }

  /// Nemotron stays a choice where the default is Cohere Nano; the other devices keep one model.
  @Test func nemotronIsOfferedOnAppleIntelligenceDevicesOnly() {
    let choices = [("iPhone17,1", true), ("iPhone14,5", false), ("iPhone13,3", false)].map {
      Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: $0.1, model: $0.0)).speechChoices
    }

    #expect(choices == [[.cohereNano, .nemotron], [.parakeet], [.parakeet]])
  }
}
