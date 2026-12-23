import Foundation

/// What starts a dictation: a modifier held on its own, or a key with modifiers (v2t/hotkeys.py).
public enum Hotkey: Equatable, Sendable {
  /// `fn`, `cmd_r`, …
  case modifier(String)
  /// Its name spelled one way, `ctrl+shift+m`; Apple's virtual key code; and the CGEvent flags of its modifiers.
  case chord(name: String, keyCode: Int, modifiers: UInt64)

  /// How config.toml spells it.
  public var name: String {
    switch self {
    case .modifier(let name), .chord(let name, _, _): name
    }
  }

  public init(_ text: String) throws {
    let parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    if parts.count == 1, Self.held.contains(parts[0]) {
      self = .modifier(parts[0])
      return
    }
    let modifiers = parts.dropLast().map { Self.aliases[$0] ?? $0 }, flags = Self.modifiers.filter { modifiers.contains($0.name) }
    guard let code = Self.keyCodes[parts.last!], flags.count == modifiers.count, flags.contains(where: { $0.name != "shift" })
    else {
      throw SettingsError(
        "invalid hotkey '\(text)'; choose \(Self.held.joined(separator: ", ")), or use cmd, ctrl, or alt (optionally with "
          + "shift) plus a letter, digit, F1–F20, Space, Tab, Return, Delete, or arrow key (e.g. cmd+u or ctrl+m)")
    }
    let name = (flags.map(\.name) + [parts.last!]).joined(separator: "+")
    if let use = Self.reserved[name] { throw SettingsError("invalid hotkey '\(text)'; \(name) is reserved for \(use)") }
    self = .chord(name: name, keyCode: code, modifiers: flags.reduce(0) { $0 | $1.flag })
  }

  static let held = ["fn", "cmd_r", "cmd_l", "alt_r", "alt_l", "ctrl_r", "ctrl_l"]
  /// Caps Lock, and what macOS adds to arrows and function keys, make no difference to a shortcut.
  public static let allModifiers = modifiers.reduce(0) { $0 | $1.flag }
  static let modifiers: [(name: String, flag: UInt64)] = [("ctrl", 1 << 18), ("alt", 1 << 19), ("shift", 1 << 17), ("cmd", 1 << 20)]
  static let aliases = ["command": "cmd", "control": "ctrl", "option": "alt"]
  static let reserved = ["cmd+v": "paste", "cmd+z": "undo", "ctrl+alt+v": "Voice2Text history"]
  /// Carbon's Events.h: places on an ANSI keyboard, not what the layout in use types there.
  static let keyCodes: [String: Int] = {
    var codes = [
      "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
      "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, "1": 18,
      "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29, "space": 49, "tab": 48, "return": 36,
      "delete": 51, "left": 123, "right": 124, "down": 125, "up": 126,
    ]
    let functions = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
    for (n, code) in functions.enumerated() { codes["f\(n + 1)"] = code }
    return codes
  }()
}
