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

  @Test func accuracyCopyNamesEveryMeasuredSet() {
    for d in [Recommendation.Device(appleIntelligence: true, appleIntelligenceCompatible: true),
              .init(appleIntelligence: false, appleIntelligenceCompatible: true),
              .init(appleIntelligence: false, appleIntelligenceCompatible: false)] {
      let reason = Recommendation.choose(for: d).reason
      #expect(["clear English", "harder English", "Spanish"].allSatisfy(reason.contains), "\(reason)")
    }
  }

  @Test func cleanupLineFollowsAppleIntelligenceAvailability() {
    let on = Recommendation.choose(for: .init(appleIntelligence: true, appleIntelligenceCompatible: true))
    let off = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: true))
    #expect(on.cleanupName.contains("Apple Intelligence") && on.reason.contains("Apple Intelligence is on"))
    #expect(!off.cleanupName.contains("Apple Intelligence") && off.reason.contains("Apple Intelligence is off"))
  }

  /// A phone that can never run Apple Intelligence (an iPhone 12 Pro) is not told it is merely off.
  @Test func greyedCleanupSaysWhyForADeviceThatCannotRunAppleIntelligence() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false))

    #expect(r.cleanupUnavailable == "Unavailable: this iPhone can't run Apple Intelligence, so you get the words as heard, plus your dictionary's replacements.")
  }

  @Test func greyedCleanupSaysAppleIntelligenceIsOffWhereItCouldBeTurnedOn() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: true))

    #expect(r.cleanupUnavailable == "Unavailable: Apple Intelligence is off or not ready on this iPhone, so you get the words as heard, plus your dictionary's replacements.")
  }

  @Test func greyedCleanupNamesTheIPad() {
    let r = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false, deviceName: "iPad"))

    #expect(r.cleanupUnavailable == "Unavailable: this iPad can't run Apple Intelligence, so you get the words as heard, plus your dictionary's replacements.")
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
    #expect(r.reason.hasPrefix("Dictation isn't supported on this iPhone yet"))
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
    #expect(r.reason.contains("#828"))
  }

  /// With Faster cleanup in use the model card keeps the speech model's measurements and names the downloaded model
  /// instead of saying Apple Intelligence cleans (or that nothing does) (#343).
  @Test func theReasonFollowsTheCleanupInUse() {
    for ai in [true, false] {
      let r = Recommendation.choose(for: .init(appleIntelligence: ai, appleIntelligenceCompatible: true))
      #expect(r.reason(for: r.cleanup, speech: .cohereNano) == r.reason)
      let local = r.reason(for: .localModel, speech: .cohereNano)
      #expect(local.hasPrefix("Measured on an iPhone 16 Pro"))
      #expect(local.contains("Faster cleanup tidies punctuation on this iPhone"))
      #expect(!local.contains("Apple Intelligence is on") && !local.contains("so there is no cleanup"))
    }
    // a device whose reason says nothing about cleanup keeps it as it is
    let other = Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: false))
    #expect(other.reason(for: .localModel, speech: .parakeet) == other.reason)
  }

  /// With Nemotron in use the card gives its measurements, and still says what tidies the words.
  @Test func theReasonFollowsTheSpeechModelInUse() {
    let r = Recommendation.choose(for: .init(appleIntelligence: true, appleIntelligenceCompatible: true))
    #expect(r.reason(for: .appleIntelligence, speech: .nemotron)
      == Recommendation.nemotronReason + " Apple Intelligence is on, so it tidies punctuation on the iPhone without a download.")
    #expect(r.reason(for: .localModel, speech: .nemotron).hasPrefix(Recommendation.nemotronReason + " Faster cleanup"))
  }

  /// Nemotron stays a choice where the default is Cohere Nano; the other devices keep one model.
  @Test func nemotronIsOfferedOnAppleIntelligenceDevicesOnly() {
    let choices = [("iPhone17,1", true), ("iPhone14,5", false), ("iPhone13,3", false)].map {
      Recommendation.choose(for: .init(appleIntelligence: false, appleIntelligenceCompatible: $0.1, model: $0.0)).speechChoices
    }

    #expect(choices == [[.cohereNano, .nemotron], [.parakeet], [.parakeet]])
  }
}
