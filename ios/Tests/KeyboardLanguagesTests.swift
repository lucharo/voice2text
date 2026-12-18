import Foundation
import Testing
import V2TKeyboardCore
@testable import V2T

/// Settings › Keyboard's one Languages choice, written to speech, the layout and the suggestions.
struct KeyboardLanguagesTests {
  let settings = Settings(defaults: UserDefaults(suiteName: "v2t-languages-\(UUID().uuidString)")!)

  @Test func englishSetsAllThreeToEnglish() {
    settings.layoutLanguage = .spanish

    KeyboardLanguages.english.apply(to: settings)

    #expect([settings.speechLanguage, settings.layoutLanguage.rawValue] == ["en", "en"])
    #expect(settings.suggestionLanguages == [.english])
    #expect(KeyboardLanguages.current(in: settings) == .english)
  }

  @Test func spanishSetsAllThreeToSpanish() {
    KeyboardLanguages.spanish.apply(to: settings)

    #expect([settings.speechLanguage, settings.layoutLanguage.rawValue] == ["es", "es"])
    #expect(settings.suggestionLanguages == [.spanish])
    #expect(KeyboardLanguages.current(in: settings) == .spanish)
  }

  @Test func bothDetectsSpeechAndKeepsTheLayout() {
    KeyboardLanguages.spanish.apply(to: settings)

    KeyboardLanguages.both.apply(to: settings)

    #expect(settings.speechLanguage == "auto")
    #expect(settings.layoutLanguage == .spanish)
    #expect(settings.suggestionLanguages == [.spanish, .english])
    #expect(KeyboardLanguages.current(in: settings) == .both)
  }

  /// A new install suggests in both languages, so it reads as Both.
  @Test func aNewInstallReadsAsBoth() {
    #expect(KeyboardLanguages.current(in: settings) == .both)
  }
}
