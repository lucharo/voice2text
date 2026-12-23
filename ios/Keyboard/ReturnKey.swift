import UIKit
import V2TKeyboardCore

/// What the return key does in a field, as Apple's iPhone key shows it (its iOS 27.2 keyboard, every return type).
struct ReturnKey: Equatable {
  static let newline = "return.left"
  /// Read by VoiceOver, and drawn where there is no symbol.
  var word: String
  var symbol: String? = newline
  /// It finishes the field (go, search, send, done) rather than starting a line or moving to the next one: blue.
  var finishes = false
  /// The field wants text first: grey, and a tap does nothing.
  var waits = false

  init(word: String, symbol: String? = newline, finishes: Bool = false, waits: Bool = false) {
    (self.word, self.symbol, self.finishes, self.waits) = (word, symbol, finishes, waits)
  }

  /// The iPad's key shows the word, in the keys' own colour.
  init(_ type: UIReturnKeyType, _ language: KeyboardLanguage, isPad: Bool, waits: Bool) {
    let names = language.info.returnActions  // go, search, send, next, done, join
    let (word, symbol, finishes) = switch type {
    case .go, .route: (names[0], "arrow.right", true)
    case .search, .google, .yahoo: (names[1], "magnifyingglass", true)
    case .send: (names[2], "arrow.up", true)
    case .next, .continue: (names[3], "chevron.right", false)
    case .done: (names[4], "checkmark", true)
    case .join: (names[5], "arrow.right", true)
    default: (language.info.returnKey, Self.newline, false)
    }
    self.init(word: word, symbol: isPad && symbol != Self.newline ? nil : symbol, finishes: finishes && !isPad, waits: waits)
  }
}
