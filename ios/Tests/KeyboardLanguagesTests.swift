import Foundation
import Testing
import V2TKeyboardCore
@testable import V2T

/// Settings › Keyboard's Languages: any of the supported languages, written to speech, the layout and the suggestions.
struct KeyboardLanguagesTests {
  let settings = Settings(defaults: UserDefaults(suiteName: "v2t-languages-\(UUID().uuidString)")!)

  @Test func englishAloneSetsAllThreeToEnglish() {
    settings.layoutLanguage = .spanish

    KeyboardLanguages(picked: [.english], layout: .english).apply(to: settings)

    #expect([settings.speechLanguage, settings.layoutLanguage.rawValue] == ["en", "en"])
    #expect(settings.suggestionLanguages == [.english])
    #expect(KeyboardLanguages.current(in: settings) == KeyboardLanguages(picked: [.english], layout: .english))
  }

  @Test func spanishAloneSetsAllThreeToSpanish() {
    KeyboardLanguages(picked: [.spanish], layout: .spanish).apply(to: settings)

    #expect([settings.speechLanguage, settings.layoutLanguage.rawValue] == ["es", "es"])
    #expect(settings.suggestionLanguages == [.spanish])
    #expect(KeyboardLanguages.current(in: settings).name == "Español")
  }

  @Test func severalDetectSpeechSuggestInAllAndKeepTheLayoutPicked() {
    KeyboardLanguages(picked: [.english, .spanish], layout: .spanish).apply(to: settings)

    #expect(settings.speechLanguage == "auto")
    #expect(settings.layoutLanguage == .spanish)
    #expect(settings.suggestionLanguages == [.spanish, .english])
    #expect(KeyboardLanguages.current(in: settings) == KeyboardLanguages(picked: [.english, .spanish], layout: .spanish))
    #expect(KeyboardLanguages.current(in: settings).name == "English, Español")
  }

  /// Two of three ticked: only those two are read back, though speech detects among every language (#381).
  @Test func twoOfThreeReadBackAsThoseTwo() {
    KeyboardLanguages(picked: [.english, .french], layout: .french).apply(to: settings)

    #expect(settings.speechLanguage == "auto")
    #expect(settings.suggestionLanguages == [.french, .english])
    #expect(KeyboardLanguages.current(in: settings) == KeyboardLanguages(picked: [.english, .french], layout: .french))
    #expect(KeyboardLanguages.current(in: settings).name == "English, Français")
  }

  /// Every language is QWERTY; the Keys choice says so, and names a language's own letter.
  @Test func theKeysChoiceSaysQwerty() {
    #expect(KeyboardLanguage.allCases.map(KeyboardLanguages.keys) == ["English (QWERTY)", "Español (QWERTY with ñ)", "Français (QWERTY)"])
  }

  @Test func addingThenRemovingALanguageMovesTheLayoutOnlyWhenItsLanguageGoes() {
    let english = KeyboardLanguages(picked: [.english], layout: .english)

    let both = english.toggling(.spanish)
    #expect(both == KeyboardLanguages(picked: [.english, .spanish], layout: .english))

    let spanishLayout = KeyboardLanguages(picked: both.picked, layout: .spanish)
    #expect(spanishLayout.toggling(.english) == KeyboardLanguages(picked: [.spanish], layout: .spanish))
    #expect(spanishLayout.toggling(.spanish) == KeyboardLanguages(picked: [.english], layout: .english))
  }

  @Test func theLastLanguageStaysOn() {
    let english = KeyboardLanguages(picked: [.english], layout: .english)
    #expect(english.toggling(.english) == english)
  }

  /// A new install listens for English, so it reads as English, though its keyboard suggests in both.
  @Test func aNewInstallReadsAsItsSpeechLanguage() {
    #expect(KeyboardLanguages.current(in: settings) == KeyboardLanguages(picked: [.english], layout: .english))
  }

  /// Settings changed one at a time before Languages read as what dictation listens for.
  @Test func mixedOlderSettingsReadAsTheSpeechLanguage() {
    settings.speechLanguage = "es"
    settings.layoutLanguage = .english
    settings.suggestionLanguages = [.english, .spanish]
    #expect(KeyboardLanguages.current(in: settings) == KeyboardLanguages(picked: [.spanish], layout: .spanish))

    settings.speechLanguage = "auto"
    settings.suggestionLanguages = [.english]
    #expect(KeyboardLanguages.current(in: settings) == KeyboardLanguages(picked: [.english, .spanish], layout: .english))
  }
}
