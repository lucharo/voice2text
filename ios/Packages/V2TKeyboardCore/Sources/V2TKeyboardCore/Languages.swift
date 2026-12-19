/// The languages the keyboard types. Everything the keys and panels say in a language is in its `LanguageInfo` below, so
/// adding one is an entry here, its word list and sentences in ios/tools/build_lexicons.py and its emoji words in
/// ios/tools/build_emoji.py; the speech model has to transcribe it too (#381). Every language is on QWERTY, with its
/// accents on a long press.
public enum KeyboardLanguage: String, CaseIterable, Sendable {
  case english = "en", spanish = "es", french = "fr"

  public var info: LanguageInfo {
    switch self {
    case .english: .english
    case .spanish: .spanish
    case .french: .french
    }
  }
}

/// What the keyboard shows and types for one language, as Apple's keyboard for it does.
public struct LanguageInfo: Sendable {
  /// Its own name, as Settings lists it.
  public let name: String
  /// Letter keys it adds at the end of QWERTY's middle row (Spanish's ñ).
  public let extraLetters: String
  /// The numbers page types the euro rather than the region's currency.
  public let euro: Bool
  /// The space and return keys' names.
  public let space: String, returnKey: String
  /// The return key's name in fields that ask for go, search, send, next, done and join, in that order.
  public let returnActions: [String]
  /// The emoji search field's placeholder, and the emoji categories' names in the panel's order: frequently used,
  /// smileys and people, animals, food, activity, travel, objects, symbols, flags.
  public let emojiSearch: String
  public let emojiCategories: [String]
  /// The emoji panel's arrow, read aloud: expanding to every emoji, and back to the usual panel.
  public let emojiShowAll: String, emojiShowFewer: String
  /// Long-press menus in its own order, the letter it uses most first; the other keys keep Apple's English menus.
  public var accents: [String: [String]] = [:]

  static let english = LanguageInfo(
    name: "English", extraLetters: "", euro: false, space: "space", returnKey: "return",
    returnActions: ["go", "search", "send", "next", "done", "join"],
    emojiSearch: "Search Emoji",
    emojiCategories: ["Frequently Used", "Smileys & People", "Animals & Nature", "Food & Drink", "Activity", "Travel & Places",
                      "Objects", "Symbols", "Flags"],
    emojiShowAll: "Show all emoji", emojiShowFewer: "Show fewer emoji")

  static let spanish = LanguageInfo(
    name: "Español", extraLetters: "ñ", euro: true, space: "espacio", returnKey: "intro",
    returnActions: ["ir", "buscar", "enviar", "siguiente", "OK", "unirse"],
    emojiSearch: "Buscar emoji",
    emojiCategories: ["Usados con frecuencia", "Emoticonos y personas", "Animales y naturaleza", "Comida y bebida", "Actividad",
                      "Viajes y lugares", "Objetos", "Símbolos", "Banderas"],
    emojiShowAll: "Ver todos los emoji", emojiShowFewer: "Ver menos emoji",
    accents: ["a": ["á", "à", "ä", "â", "ã", "å", "ā", "æ", "ª"], "e": ["é", "è", "ë", "ê", "ę", "ė", "ē"],
              "i": ["í", "ï", "ì", "î", "į", "ī"], "o": ["ó", "ò", "ö", "ô", "õ", "ø", "ō", "œ", "º"], "u": ["ú", "ü", "ù", "û", "ū"]])

  static let french = LanguageInfo(
    name: "Français", extraLetters: "", euro: true, space: "espace", returnKey: "retour",
    returnActions: ["aller", "rechercher", "envoyer", "suivant", "OK", "rejoindre"],
    emojiSearch: "Rechercher des emoji",
    emojiCategories: ["Fréquemment utilisés", "Émoticônes et personnes", "Animaux et nature", "Nourriture et boissons", "Activités",
                      "Voyages et lieux", "Objets", "Symboles", "Drapeaux"],
    emojiShowAll: "Afficher tous les emoji", emojiShowFewer: "Afficher moins d’emoji",
    accents: ["e": ["é", "è", "ê", "ë", "ę", "ė", "ē"]])
}
