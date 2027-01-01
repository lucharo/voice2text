/// Where a dictation started from the keys should record. The iPad still chooses automatically.
enum DictationPlace: String {
  case background = "Background", keyboard = "Keyboard"
  var other: Self { self == .background ? .keyboard : .background }

  enum Route { case warmSession, openApp, keyboard, cannotRecordHere }

  /// Only decide for a new recording, never for Stop. A choice made in the keyboard can outlive
  /// the memory check or a model download; don't switch apps if the user chose to stay here.
  static func route(_ place: Self?, warm: Bool, missing: Bool, canRecord: Bool) -> Route {
    if place == .keyboard { return !missing && canRecord ? .keyboard : .cannotRecordHere }
    if missing { return .openApp }
    if warm { return .warmSession }
    return place == nil && canRecord ? .keyboard : .openApp
  }
}
