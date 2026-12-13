import Foundation
import Testing
import V2TKeyboardCore
@testable import V2T

/// Tests the app-side settings and App Group store for on-device personal learning (#191).
struct PersonalLearningTests {
  @Test func personalLearningDefaultsToOnAndPersists() {
    let suite = "v2t.test.personal.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    let settings = Settings(defaults: defaults)
    #expect(settings.personalLearningEnabled)
    settings.personalLearningEnabled = false
    #expect(!settings.personalLearningEnabled)
    settings.personalLearningEnabled = true
    #expect(settings.personalLearningEnabled)
  }

  @Test func storeStatsAndClearRemovePersistedCounts() {
    let dir = FileManager.default.temporaryDirectory.appending(path: "v2t-personal-app-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }

    let model = PersonalLanguageModel()
    model.load(from: dir)
    model.record(word: "grab", sentenceStart: true)
    model.record(word: "espresso", previous: "grab")
    #expect(model.flush(to: dir))

    let before = PersonalLanguageStore.stats(in: dir)
    #expect(before.uniqueWords == 2)
    #expect(before.uniquePairs == 2)
    #expect(PersonalLanguageStore.bytes(in: dir) > 0)

    PersonalLanguageStore.clear(in: dir)
    let after = PersonalLanguageStore.stats(in: dir)
    #expect(after.isEmpty)
    #expect(PersonalLanguageStore.bytes(in: dir) == 0)
  }
}
