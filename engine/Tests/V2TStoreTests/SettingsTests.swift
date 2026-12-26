import Foundation
import Testing

@testable import V2TStore

private func pairs(_ set: [[String]]) -> [(setting: String, value: String)] { set.map { ($0[0], $0[1]) } }

@Test func readsAndChangesSettingsAsPythonDoes() throws {
  for case_ in Golden.shared.settings {
    try withStore { folder in
      if let text = case_.text { try Data(text.utf8).write(to: folder.config) }
      let settings = try? case_.set.isEmpty ? Settings.read(in: folder) : Settings.set(pairs(case_.set), in: folder)
      #expect(settings?.values == case_.values, "\(case_.set) in \(case_.text ?? "no file")")
      let after = try? String(contentsOf: folder.config, encoding: .utf8)
      #expect(after == case_.after)
      if !case_.set.isEmpty, case_.values != nil {
        #expect(try Settings.read(in: folder) == settings)
        #expect(try permissions(folder.config) == 0o600)
      }
    }
  }
}

@Test func saysWhichAppsGetTheirWordsAsSpoken() throws {
  for case_ in Golden.shared.app_modes {
    try withStore { folder in
      if let text = case_.text { try Data(text.utf8).write(to: folder.config) }
      let settings = try case_.set.isEmpty ? Settings.read(in: folder) : Settings.set(pairs(case_.set), in: folder)
      let (cleans, why) = settings.cleans(app: case_.name, bundle: case_.bundle)
      #expect(cleans == case_.cleans && why.rawValue == case_.why, "\(case_)")
    }
  }
  #expect(Settings.rawNames == Golden.shared.raw_apps.names)
  #expect(Settings.rawBundles == Golden.shared.raw_apps.bundles)
}

@Test func knowsTheKeysAndLanguagesPythonDoes() throws {
  let python = Golden.shared.hotkeys
  #expect(Hotkey.keyCodes == python.keys)
  #expect(Dictionary(uniqueKeysWithValues: Hotkey.modifiers.map { ($0.name, $0.flag) }) == python.flags)
  #expect(Hotkey.held == python.held)
  #expect(Hotkey.reserved == python.reserved)
  #expect(Settings.languages == python.languages)
  #expect(try Hotkey("Option+Control+Up") == .chord(name: "ctrl+alt+up", keyCode: 126, modifiers: 1 << 18 | 1 << 19))
  #expect(try Hotkey(" FN ") == .modifier("fn"))
}

@Test func whatItSaysIsWrongNamesTheSetting() {
  func said(_ setting: String, _ value: String) -> String? {
    var said: String?
    try? withStore { folder in
      do { try Settings.set([(setting, value)], in: folder) } catch { said = "\(error)" }
      #expect(!FileManager.default.fileExists(atPath: folder.config.path))
    }
    return said
  }
  #expect(said("cleanup.mode", "loose") == "invalid cleanup.mode 'loose'; choose: casual, strict")
  #expect(said("wake.silence_s", "90") == "wake.silence_s must be a whole number of seconds from 1 to 60")
  #expect(said("hotkey.key", "cmd+v") == "invalid hotkey 'cmd+v'; cmd+v is reserved for paste")
  #expect(said("cleanup.moods", "x")?.hasPrefix("unknown setting 'cleanup.moods'; choose: transcription.backend, ") == true)
}

@Test func settingsKeptElsewhereStayThere() throws {
  try withStore { folder in
    let dotfiles = folder.home.appendingPathComponent("dotfiles", isDirectory: true)
    let real = dotfiles.appendingPathComponent("v2t.toml")
    try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    try Data("[hotkey]\nkey = \"fn\"  # mine\n".utf8).write(to: real)
    try FileManager.default.createSymbolicLink(at: folder.config, withDestinationURL: real)
    try Settings.set([("hotkey.key", "cmd_r")], in: folder)
    #expect(try String(contentsOf: real, encoding: .utf8) == "[hotkey]\nkey = \"cmd_r\"  # mine\n")
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder.config.path) == real.path)
    #expect(try permissions(dotfiles) == 0o755)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dotfiles.path) == ["v2t.toml"])

    let named = StoreFolder(environment: ["V2T_HOME": folder.home.path, "V2T_CONFIG": folder.home.path + "/new/mine.toml"])
    #expect(try Settings.set([("cleanup.mode", "strict")], in: named).mode == "strict")
    #expect(try Settings.read(in: named).mode == "strict")
    #expect(try Settings.read(in: folder).mode == "casual")
  }
}

@Test func theTemplateWaitsForSettingsBeingWritten() throws {
  try withStore { folder in
    let mine = "[cleanup]\nmode = \"strict\"\n", done = DispatchSemaphore(value: 0)
    try FileLock.held(folder.configLock) {
      Thread.detachNewThread {
        try? Settings.writeTemplate(in: folder)
        done.signal()
      }
      #expect(done.wait(timeout: .now() + 0.3) == .timedOut)
      try mine.write(to: folder.config, atomically: true, encoding: .utf8)
    }
    #expect(done.wait(timeout: .now() + 20) == .success)
    #expect(try String(contentsOf: folder.config, encoding: .utf8) == mine)
  }
}

@Test(.enabled(if: Python.path != nil)) func pythonAndSwiftChangeSettingsAtTheSameTimeAndLoseNeither() throws {
  try withStore { folder in
    try Settings.writeTemplate(in: folder)  // 0.9.1 would start from its own
    let python = try Python.start(
      "for n in range(60): config.set_values([('behavior.keep_audio_count', str(n)), ('cleanup.apps.python', 'none')])",
      home: folder.home)
    var swift = 0
    while python.isRunning || swift < 60 {
      swift += 1
      try Settings.set([("wake.phrase", "swift \(swift)"), ("cleanup.apps.Swift", "cleanup")], in: folder)
    }
    #expect(python.terminationStatus == 0)
    let settings = try Settings.read(in: folder)
    #expect(settings.keepAudioCount == 59)
    #expect(settings.wakePhrase == "swift \(swift)")
    #expect(settings.appModes == ["python": "none", "Swift": "cleanup"])
    let text = try String(contentsOf: folder.config, encoding: .utf8)
    // every comment of the template, in place
    func comments(_ text: String) -> [Substring] {
      text.split(separator: "\n").compactMap { line in line.firstIndex(of: "#").map { line[$0...] } }
    }
    #expect(comments(text) == comments(Settings.template))
  }
}

/// A repeatable run of made-up numbers.
private struct Dice {
  var state: UInt64 = 20_261_223
  mutating func roll(_ sides: Int) -> Int {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Int((state >> 33) % UInt64(sides))
  }
}

/// Files broken in small ways, which Python's tomllib and this reader must take or refuse alike.
@Test(.enabled(if: Python.path != nil)) func readsAnyTOMLAsPythonDoes() throws {
  let whole = [
    Settings.template,
    """
    a.b = 1
    a."c d" = 0xFF
    'e' = [1_000, -2.5e3, +0.0, 0o17, 0b101, [], [[1], {x = "y"}],]
    [t]
    s = "tab\\t \\u00e9 \\U0001F600 \\"q\\""
    m = \"""
    one \\
        two ""three\"""\"
    l = '''
    raw \\n '' x''''
    [t.u]
    d = 2024-02-29
    v = 2026-12-23T10:11:12.5+01:00
    w = 10:11:12
    [[r]]
    i = {a.b = 1, a.c = {}}
    [[r]]
    [r.s]
    k = true
    [t.u.z.y]
    n = -7 # end
    """,
  ]
  let pieces = [
    "\"", "'", "\"\"\"", "'''", "[", "]", "[[", "]]", "{", "}", "=", ".", ",", "#", "\n", "\\", " ", "\t", "-", "_", "0", "1", "e",
    "true", "inf", "[t]\n", "[t.u]\n", "[[r]]\n", "a.b = 2\n", "a = 1\n", "é", "\u{1}", "\r",
  ]
  var dice = Dice(), files = whole
  for n in 0..<3000 {
    var text = Array(whole[n % 2].unicodeScalars)
    for _ in 0...dice.roll(3) {
      let at = dice.roll(text.count), length = dice.roll(4)
      let new = dice.roll(3) == 0 ? "" : pieces[dice.roll(pieces.count)]
      text.replaceSubrange(at..<min(at + length, text.count), with: Array(new.unicodeScalars))
    }
    var string = String.UnicodeScalarView()
    string.append(contentsOf: text)
    files.append(String(string))
  }
  // tables opened, reopened and filled in every order
  let lines = [
    "[a]", "[b]", "[a.b]", "[a.c]", "[a.b.c]", "[[a]]", "[[a.b]]", "[b.a]", "a = 1", "b = 1", "c = 1", "a.b = 1", "a.b.c = 1", "b.c = 1", "b.a.c = 1",
    "a = {b.c = 1}", "a = {b = 1, b.c = 2}", "a = [{b = 1}]", "a = []",
  ]
  for _ in 0..<3000 { files.append((0...dice.roll(5)).map { _ in lines[dice.roll(lines.count)] + "\n" }.joined()) }
  try withStore { folder in
    let cases = folder.home.appendingPathComponent("cases.json")
    try JSONEncoder().encode(files).write(to: cases)
    let said = try Python.run(
      """
      import datetime, json, os, tomllib
      def plain(value):
          if isinstance(value, dict): return {k: plain(v) for k, v in value.items()}
          if isinstance(value, list): return [plain(v) for v in value]
          if isinstance(value, (datetime.date, datetime.time)): return {"date": None}
          if isinstance(value, float): return {"float": repr(value)}
          return value
      def read(text):
          try: return plain(tomllib.loads(text))
          except tomllib.TOMLDecodeError: return None
      files = json.load(open(os.environ["V2T_HOME"] + "/cases.json"))
      print(json.dumps([read(text) for text in files]))
      """, home: folder.home)
    let python = try JSONDecoder().decode([JSONValue?].self, from: Data(said.utf8))
    #expect(python.count == files.count)
    for half in [python.prefix(3000), python.suffix(3000)] {
      #expect(half.filter { $0 != nil }.count > 300)
      #expect(half.filter { $0 == nil }.count > 300)
    }
    for (file, wanted) in zip(files, python) {
      let read = try? TOML(file).values
      guard same(read.map(JSONValue.object), wanted) else {
        Issue.record("read \(String(describing: read)), Python \(String(describing: wanted)), from:\n\(file.debugDescription)")
        return
      }
    }
  }
}

private func same(_ swift: JSONValue?, _ python: JSONValue?) -> Bool {
  switch (swift, python) {
  case (nil, nil): return true
  case (.object(let date)?, .object(let wanted)?) where wanted == ["date": .null]: return date.keys.elementsEqual(["date"])
  case (.real(let real)?, .object(let wanted)?):
    guard case .text(let text)? = wanted["float"], let float = Double(text) else { return false }
    return real == float || (real.isNaN && float.isNaN)
  case (.object(let a)?, .object(let b)?): return a.count == b.count && a.allSatisfy { same($0.value, b[$0.key]) }
  case (.list(let a)?, .list(let b)?): return a.count == b.count && zip(a, b).allSatisfy { same($0, $1) }
  default: return swift == python
  }
}
