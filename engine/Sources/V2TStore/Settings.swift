import Foundation

/// What is wrong with a setting, in words for the user.
public struct SettingsError: Error, Equatable, CustomStringConvertible {
  public let description: String
  init(_ description: String) { self.description = description }
}

/// The user's config.toml over v2t's defaults. v2t/config.py reads and writes the same file; its DEFAULT_TOML
/// (`template` here) says what each setting does.
public struct Settings: Equatable, Sendable {
  public var backend = "parakeet-coreml"
  /// Blank for the backend's own default.
  public var speechModel = ""
  public var favourDictionary = true
  public var liveTranscript = false
  public var preview = "backend"
  public var previewLanguage = "auto"
  public var cleanupEnabled = true
  public var cleanupEngine = "mlx"
  /// Blank for the engine's own default.
  public var cleanupModel = ""
  public var mode = "casual"
  public var cleanupPerApp = true
  /// `none` or `cleanup` by app name or bundle ID, as the user wrote it.
  public private(set) var appModes: [String: String] = [:]
  /// The same by the name in lower case. Of one app's lines the last is used.
  private var modeByApp: [[UnicodeScalar]: String] = [:]
  public var hotkey = Hotkey.modifier("fn")
  public var sampleRate = 16_000
  /// The microphone to dictate with, by its Core Audio ID or its name. Blank for the Mac's default input.
  public var microphone = ""
  public var pauseMusic = false
  public var saveHistory = true
  public var keepLastAudio = true
  public var keepAudioCount = 10
  public var recordingsKept: Int { keepLastAudio ? keepAudioCount : 0 }
  public var ollamaURL = "http://localhost:11434"
  public var wakeEnabled = false
  public var wakePhrase = "dictate"
  public var wakeSilenceSeconds = 3

  public init() {}

  /// The settings as they are now, the defaults without a file. Keys v2t does not know are left alone.
  public static func read(in folder: StoreFolder) throws -> Settings {
    try Settings(TOML(text(in: folder) ?? ""))
  }

  /// Changes settings, `cleanup.mode` to `strict`, all of them or none, and returns what the file now says. Only their own
  /// lines change; a missing file starts from the template. `cleanup.apps.<app>` set to `default` or nothing is removed.
  @discardableResult
  public static func set(_ changes: [(setting: String, value: String)], in folder: StoreFolder) throws -> Settings {
    let changes = try changes.map(Change.init)
    try folder.makePrivate(folder.home)
    try folder.makePrivate(folder.run)
    return try FileLock.held(folder.configLock) {
      var file = try TOML(text(in: folder) ?? template), wanted = file.values
      for change in changes {
        try change.make(in: &wanted)
        file = try TOML(change.make(in: file))
      }
      guard file.values == wanted else {
        let names = changes.map { $0.path.joined(separator: ".") }.joined(separator: ", ")
        throw SettingsError("could not write \(names) to \(folder.config.path) without changing other settings")
      }
      let settings = try Settings(file)
      try folder.makeParent(of: folder.config)
      try folder.write(Data(file.text.utf8), to: folder.config)
      return settings
    }
  }

  /// Writes the template, which explains every setting, unless there is a file.
  public static func writeTemplate(in folder: StoreFolder) throws {
    try folder.makePrivate(folder.home)
    try folder.makePrivate(folder.run)
    try FileLock.held(folder.configLock) {
      guard !FileManager.default.fileExists(atPath: folder.config.path) else { return }
      try folder.makeParent(of: folder.config)
      try folder.write(Data(template.utf8), to: folder.config)
    }
  }

  private static func text(in folder: StoreFolder) throws -> String? {
    guard FileManager.default.fileExists(atPath: folder.config.path) else { return nil }
    return try String(contentsOf: folder.config, encoding: .utf8)
  }

  /// The names of the settings, in the file's order.
  public static var names: [String] { fields.map(\.key) + ["cleanup.apps"] }

  /// Every setting by the name the file gives it.
  public var values: [String: JSONValue] {
    var values: [String: JSONValue] = ["cleanup.apps": .object(appModes.mapValues { .text($0) })]
    for (name, field) in Self.fields {
      values[name] =
        switch field {
        case .text(let path, _): .text(self[keyPath: path])
        case .flag(let path): .bool(self[keyPath: path])
        case .count(let path, _, _): .int(Int64(self[keyPath: path]))
        case .hotkey: .text(hotkey.name)
        }
    }
    return values
  }

  enum Field {
    case text(WritableKeyPath<Settings, String> & Sendable, choices: [String]? = nil)
    case flag(WritableKeyPath<Settings, Bool> & Sendable)
    case count(WritableKeyPath<Settings, Int> & Sendable, ClosedRange<Int>, String)
    case hotkey
  }

  static let fields: KeyValuePairs<String, Field> = [
    // `parakeet` (on MLX), `whisper`, the two `preview` settings and `sample_rate` did something up to 0.9.1, whose files
    // must still open; `offeredSpeech` says what runs instead of the two
    "transcription.backend": .text(\.backend, choices: ["cohere-nano", "parakeet", "parakeet-coreml", "qwen3-asr", "whisper"]),
    "transcription.model": .text(\.speechModel),
    "transcription.favour_dictionary": .flag(\.favourDictionary),
    "transcription.live_transcript": .flag(\.liveTranscript),
    "transcription.preview": .text(\.preview, choices: ["backend", "nemotron"]),
    "transcription.preview_language": .text(\.previewLanguage, choices: languages),
    "cleanup.enabled": .flag(\.cleanupEnabled),
    "cleanup.engine": .text(\.cleanupEngine, choices: ["apple", "mlx", "ollama"]),
    "cleanup.model": .text(\.cleanupModel),
    "cleanup.mode": .text(\.mode, choices: ["casual", "strict"]),
    "cleanup.per_app": .flag(\.cleanupPerApp),
    "hotkey.key": .hotkey,
    "audio.sample_rate": .count(\.sampleRate, 1...Int.max, "a positive integer"),
    "audio.device": .text(\.microphone),
    "behavior.pause_music": .flag(\.pauseMusic),
    "behavior.save_history": .flag(\.saveHistory),
    "behavior.keep_last_audio": .flag(\.keepLastAudio),
    "behavior.keep_audio_count": .count(\.keepAudioCount, 0...Int.max, "a non-negative integer"),
    "ollama.url": .text(\.ollamaURL),
    "wake.enabled": .flag(\.wakeEnabled),
    "wake.phrase": .text(\.wakePhrase),
    "wake.silence_s": .count(\.wakeSilenceSeconds, 1...60, "a whole number of seconds from 1 to 60"),
  ]
  static let appModeChoices = ["none", "cleanup"]
  /// `preview_language`'s, up to 0.9.1.
  static let languages = [
    "auto", "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv", "mt", "nl", "pl", "pt",
    "ro", "ru", "sk", "sl", "sv", "uk",
  ]

  /// The defaults with what a file says over them.
  init(_ file: TOML) throws {
    func table(_ name: String) throws -> [String: JSONValue] {
      guard let value = file.values[name] else { return [:] }
      guard case .object(let table) = value else { throw SettingsError("\(name) must be a [\(name)] table") }
      return table
    }
    for (name, field) in Self.fields {
      let parts = name.split(separator: ".").map(String.init)
      guard let value = try table(parts[0])[parts[1]] else { continue }
      switch (field, value) {
      case (.text(let path, let choices), .text(let text)):
        if let choices, !choices.contains(text) {
          throw SettingsError("invalid \(name) '\(text)'; choose: \(choices.joined(separator: ", "))")
        }
        self[keyPath: path] = text
      case (.hotkey, .text(let text)): hotkey = try Hotkey(text)
      case (.flag(let path), .bool(let flag)): self[keyPath: path] = flag
      case (.count(let path, let range, _), .int(let count)) where range.contains(Int(count)): self[keyPath: path] = Int(count)
      case (.count(_, _, let kind), _): throw SettingsError("\(name) must be \(kind)")
      case (.flag, _): throw SettingsError("\(name) must be true or false")
      case (.text, _), (.hotkey, _): throw SettingsError("\(name) must be text in quotes")
      }
    }
    if let problem = WakePhrase.problem(with: wakePhrase) { throw SettingsError(problem) }
    guard let apps = try table("cleanup")["apps"] else { return }
    guard case .object = apps else { throw SettingsError("cleanup.apps must be a table of app = mode pairs") }
    for (app, mode) in file.pairs(of: ["cleanup", "apps"]) {
      guard !TOML.folded(app).isEmpty else { throw SettingsError("cleanup.apps keys must be app names or bundle IDs") }
      guard case .text(let mode) = mode, Self.appModeChoices.contains(mode) else {
        throw SettingsError("invalid processing mode for \(app); choose: \(Self.appModeChoices.joined(separator: ", "))")
      }
      appModes[app] = mode
      modeByApp[TOML.folded(app)] = mode
    }
  }
}

/// One setting to change, and what to: nil removes it.
private struct Change {
  let path: [String]
  let value: JSONValue?
  /// An app's name is one key however it is spelled.
  var isApp: Bool { path.count == 3 }

  init(_ setting: String, _ text: String) throws {
    if setting.hasPrefix("cleanup.apps.") {
      let app = setting.dropFirst("cleanup.apps.".count).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !app.isEmpty else { throw SettingsError("cleanup.apps.<app> needs an app name or bundle ID") }
      path = ["cleanup", "apps", app]
      value = ["", "default"].contains(text) ? nil : .text(text)
      return
    }
    guard let field = Settings.fields.first(where: { $0.key == setting })?.value else {
      let known = Settings.fields.map(\.key) + ["cleanup.apps.<app>"]
      throw SettingsError("unknown setting '\(setting)'; choose: \(known.joined(separator: ", "))")
    }
    path = setting.split(separator: ".").map(String.init)
    switch field {
    case .text: value = .text(text)
    case .hotkey: value = .text(try Hotkey(text).name)
    case .flag:
      guard let flag = Bool(text) else { throw SettingsError("\(setting) must be true or false") }
      value = .bool(flag)
    case .count(_, _, let kind):
      guard let count = Int64(text) else { throw SettingsError("\(setting) must be \(kind)") }
      value = .int(count)
    }
  }

  func make(in values: inout [String: JSONValue]) throws {
    func change(_ table: inout [String: JSONValue], _ path: ArraySlice<String>) throws {
      let name = path.first!
      guard path.count == 1 else {
        guard case .object(var inner) = table[name] ?? .object([:]) else { throw SettingsError("\(name) must be a table") }
        try change(&inner, path.dropFirst())
        if table[name] != nil || !inner.isEmpty { table[name] = .object(inner) }
        return
      }
      if isApp { table = table.filter { TOML.folded($0.key) != TOML.folded(name) } }
      table[name] = value
    }
    try change(&values, path[...])
  }

  func make(in file: TOML) -> String {
    switch value {
    case .text(let text)?: file.setting(path, to: TOML.string(text), ignoringCase: isApp)
    case .int(let int)?: file.setting(path, to: String(int))
    case .bool(let flag)?: file.setting(path, to: String(flag))
    default: file.removing(path)
    }
  }
}

extension Settings {
  /// What happens to a dictation for an app, and why.
  public enum Reason: String, Sendable {
    case off, global, override
    /// A terminal, an editor or a coding agent, where text goes in as it was said.
    case defaultApp = "default-app"
  }

  /// What the user chose for an app, by its name or bundle ID: `none`, `cleanup`, or nothing.
  public func mode(ofApp app: String) -> String? { modeByApp[TOML.folded(app)] }

  /// Whether a dictation into an app is cleaned. A bundle ID the user named wins over a name.
  public func cleans(app name: String? = nil, bundle: String? = nil) -> (Bool, Reason) {
    guard cleanupEnabled else { return (false, .off) }
    guard cleanupPerApp else { return (true, .global) }
    for app in [bundle, name].compactMap({ $0.map(TOML.folded) }) where !app.isEmpty {
      if let mode = modeByApp[app] { return (mode == "cleanup", .override) }
    }
    func isRaw(_ app: String?, _ known: Set<String>) -> Bool {
      guard let app = app.map(TOML.folded) else { return false }
      return known.contains { app.elementsEqual($0.unicodeScalars) }
    }
    if isRaw(bundle, Self.rawBundles) || isRaw(name, Self.rawNames) {
      return (false, .defaultApp)
    }
    return (true, .global)
  }

  /// v2t/config.py's DEFAULT_RAW_APPS, in lower case.
  public static let rawNames: Set<String> = [
      "alacritty", "claude", "code", "codex", "cursor", "fluide", "ghostty", "hyper", "iterm", "iterm2", "kitty",
      "rio", "sublime text", "tabby", "terminal", "visual studio code", "vs code", "warp", "wezterm", "windsurf",
      "xcode", "zed",
  ]
  public static let rawBundles: Set<String> = [
      "co.zeit.hyper", "com.anthropic.claudefordesktop", "com.apple.dt.xcode", "com.apple.terminal",
      "com.exafunction.windsurf", "com.github.wez.wezterm", "com.googlecode.iterm2", "com.microsoft.vscode",
      "com.microsoft.vscodeinsiders", "com.mitchellh.ghostty", "com.openai.codex", "com.raphaelamorim.rio",
      "com.sublimetext.3", "com.sublimetext.4", "com.thenewcomputer.fluide", "com.todesktop.230313mzl4w4u92",
      "dev.warp.warp", "dev.warp.warp-stable", "dev.zed.zed", "dev.zed.zed-preview", "net.kovidgoyal.kitty",
      "org.alacritty", "org.tabby",
  ]
}
