import Foundation

/// Which setup steps for the keyboard are done, as far as iOS lets the app know.
enum KeyboardSetup {
  /// Whether v2t is among the keyboards turned on in Settings; nil where iOS does not say. iOS puts the list in
  /// every app's defaults, under a key Apple does not document.
  static func isAdded(_ keyboards: [String]? = UserDefaults.standard.stringArray(forKey: "AppleKeyboards"),
                      app: String = Bundle.main.bundleIdentifier ?? "") -> Bool? {
    keyboards?.contains { $0.hasPrefix(app + ".keyboard") }
  }

  /// When the keyboard last opened with Full Access, forgotten once v2t is no longer among the keyboards: iOS takes
  /// Full Access away with it.
  static func fullAccessSeen(settings: Settings = .shared, added: Bool? = isAdded()) -> Date? {
    if added == false { settings.keyboardFullAccessSeen = nil }
    return settings.keyboardFullAccessSeen
  }

  /// The keyboard said it opened without Full Access. iOS delivers that late to an app that was in the background, so
  /// it counts only if the keyboard has not opened with Full Access since the app last looked (`known`). Nothing is kept
  /// for an app that was not running: it learns the next time the keyboard opens.
  static func fullAccessLost(settings: Settings = .shared, known: Date?) -> Date? {
    if settings.keyboardFullAccessSeen == known { settings.keyboardFullAccessSeen = nil }
    return settings.keyboardFullAccessSeen
  }
}
