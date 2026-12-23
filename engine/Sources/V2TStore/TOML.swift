import Foundation

struct TOMLError: Error, Equatable, CustomStringConvertible {
  let line: Int
  let problem: String
  var description: String { "\(problem) (line \(line))" }
}

/// A TOML 1.0 file, read as Python's tomllib reads it, that remembers where each value stands: `setting` and `removing`
/// change one line and keep every comment and every key they do not know.
struct TOML {
  /// A date or a time is an object of its own, `{"date": …}`, so that it is never taken for text.
  private(set) var values: [String: JSONValue] = [:]
  /// The file with \n line ends and one at the end.
  let text: String
  private let bytes: [UInt8]
  private let root = Table(.header)
  private var headers: [(path: [String], isArray: Bool, line: Int)] = []
  /// `name` is the key's last part only.
  private var entries: [(path: [String], line: Int, name: Range<Int>, value: Range<Int>)] = []

  init(_ file: String) throws {
    let lines = file.replacingOccurrences(of: "\r\n", with: "\n")
    text = lines.isEmpty || lines.hasSuffix("\n") ? lines : lines + "\n"
    bytes = Array(text.utf8)
    var reader = Reader(bytes)
    var table = root, path: [String] = [], section = 0
    while true {
      reader.skipSpaces()
      guard let byte = reader.next else { break }
      let line = reader.lineStart
      if byte == UInt8(ascii: "[") {
        let (name, isArray) = try reader.header()
        section += 1
        table = try root.open(name, asArray: isArray, reader)
        path = name
        headers.append((name, isArray, line))
      } else if byte != UInt8(ascii: "#"), byte != UInt8(ascii: "\n") {
        let (key, name) = try reader.key()
        try reader.expect("=")
        reader.skipSpaces()
        let start = reader.at
        let value = try reader.node()
        try table.set(key, to: value, section: section, reader)
        entries.append((path + key, line, name, start..<reader.at))
      }
      try reader.endLine()
    }
    values = root.values()
  }

  /// What a table holds, in the file's order and with every key as the file spells it.
  func pairs(of path: [String]) -> [(key: String, value: JSONValue)] { root.table(at: path)?.pairs() ?? [] }

  /// The file with one value changed, its comment kept, or added at the end of its section, and the section at the end of
  /// the file. With `ignoringCase` any spelling of the key's last part is that key, and one of them is left.
  func setting(_ path: [String], to literal: String, ignoringCase: Bool = false) -> String {
    let found = entries.filter { Self.same($0.path, path, ignoringCase) }
    let key = Self.key(path.last!)
    if let first = found.first {
      var new = removingLines(of: Array(found.dropFirst()))
      new.replaceSubrange(
        (ignoringCase ? first.name.lowerBound : first.value.lowerBound)..<first.value.upperBound,
        with: Array((ignoringCase ? "\(key) = " : "").utf8) + Array(literal.utf8))
      return String(decoding: new, as: UTF8.self)
    }
    let section = Array(path.dropLast()), new = "\(key) = \(literal)\n"
    guard let at = headers.lastIndex(where: { $0.path == section && !$0.isArray }) else {
      let gap = text.isEmpty || text.hasSuffix("\n\n") ? "" : "\n"
      return text + gap + "[\(section.map(Self.key).joined(separator: "."))]\n" + new
    }
    // after the section's last line that is not blank
    var end = at + 1 < headers.count ? headers[at + 1].line : bytes.count
    let blank: Set<UInt8> = [UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n")]
    while blank.contains(bytes[end - 1]) { end -= 1 }
    end = bytes[end...].firstIndex(of: UInt8(ascii: "\n"))! + 1
    return String(decoding: bytes[..<end] + Array(new.utf8) + bytes[end...], as: UTF8.self)
  }

  /// The file without a key, however its last part is spelled.
  func removing(_ path: [String]) -> String {
    String(decoding: removingLines(of: entries.filter { Self.same($0.path, path, true) }), as: UTF8.self)
  }

  private func removingLines(of gone: [(path: [String], line: Int, name: Range<Int>, value: Range<Int>)]) -> [UInt8] {
    var new = bytes
    for entry in gone.reversed() {
      new.removeSubrange(entry.line...bytes[entry.value.upperBound...].firstIndex(of: UInt8(ascii: "\n"))!)
    }
    return new
  }

  private static func same(_ found: [String], _ wanted: [String], _ ignoringCase: Bool) -> Bool {
    guard ignoringCase, let a = found.last, let b = wanted.last else { return found == wanted }
    return found.dropLast() == wanted.dropLast() && folded(a) == folded(b)
  }

  static func folded(_ name: String) -> [UnicodeScalar] {
    DictionaryText.folded(name.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  /// A key as the file spells it: bare where it can be.
  static func key(_ name: String) -> String {
    !name.isEmpty && name.utf8.allSatisfy(Reader.isBare) ? name : string(name)
  }

  static func string(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      case _ where scalar.value < 32 || scalar.value == 127:
        let hex = String(scalar.value, radix: 16)
        out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
      default: out.unicodeScalars.append(scalar)
      }
    }
    return out + "\""
  }
}

/// A table being filled. TOML lets a table be opened once by a header, and dotted keys fill one only within the section
/// that made it.
private final class Table {
  /// An `inline` table is closed where it ends.
  enum Origin: Equatable { case implied, header, dotted(section: Int), inline }
  enum Node {
    case value(JSONValue), table(Table), tables([Table])
    var value: JSONValue {
      switch self {
      case .value(let value): value
      case .table(let table): .object(table.values())
      case .tables(let tables): .list(tables.map { .object($0.values()) })
      }
    }
  }

  var origin: Origin
  /// By a key's bytes: TOML takes "é" and "e" with an accent of its own for two keys, Swift's text for one.
  private var nodes: [[UInt8]: Node] = [:]
  private var order: [[UInt8]] = []
  init(_ origin: Origin) { self.origin = origin }

  private subscript(key: [UInt8]) -> Node? {
    get { nodes[key] }
    set {
      if nodes[key] == nil { order.append(key) }
      nodes[key] = newValue
    }
  }

  func pairs() -> [(key: String, value: JSONValue)] { order.map { (String(decoding: $0, as: UTF8.self), nodes[$0]!.value) } }

  func values() -> [String: JSONValue] { Dictionary(pairs().map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last }) }

  func table(at path: [String]) -> Table? {
    var table = self
    for part in path {
      guard case .table(let next)? = table[Array(part.utf8)] else { return nil }
      table = next
    }
    return table
  }

  func open(_ path: [String], asArray: Bool, _ reader: Reader) throws -> Table {
    var table = self
    for part in path.dropLast() {
      let key = Array(part.utf8)
      switch table[key] {
      case nil:
        let new = Table(.implied)
        table[key] = .table(new)
        table = new
      case .table(let next)? where next.origin != .inline: table = next
      case .tables(let all)?: table = all.last!
      default: throw reader.error("\(part) is not a table to add to")
      }
    }
    let name = path.last!, key = Array(name.utf8), new = Table(.header)
    switch (table[key], asArray) {
    case (nil, false): table[key] = .table(new)
    case (nil, true): table[key] = .tables([new])
    case (.tables(let all)?, true): table[key] = .tables(all + [new])
    case (.table(let implied)?, false) where implied.origin == .implied:
      implied.origin = .header
      return implied
    default: throw reader.error("\(name) is there twice")
    }
    return new
  }

  func set(_ path: [String], to node: Node, section: Int, _ reader: Reader) throws {
    var table = self
    for part in path.dropLast() {
      let key = Array(part.utf8)
      switch table[key] {
      case nil:
        let new = Table(.dotted(section: section))
        table[key] = .table(new)
        table = new
      case .table(let next)? where next.origin == .implied || next.origin == .dotted(section: section):
        next.origin = .dotted(section: section)
        table = next
      default: throw reader.error("\(part) is there twice")
      }
    }
    let key = Array(path.last!.utf8)
    guard table[key] == nil else { throw reader.error("\(path.last!) is there twice") }
    table[key] = node
  }
}

/// Reads one key, value or header at a time.
private struct Reader {
  let bytes: [UInt8]
  var at = 0
  init(_ bytes: [UInt8]) { self.bytes = bytes }

  var next: UInt8? { at < bytes.count ? bytes[at] : nil }
  var lineStart: Int { (bytes[..<at].lastIndex(of: UInt8(ascii: "\n")) ?? -1) + 1 }

  func error(_ problem: String) -> TOMLError {
    TOMLError(line: 1 + bytes[..<min(at, bytes.count)].filter { $0 == UInt8(ascii: "\n") }.count, problem: problem)
  }

  static func isBare(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
      UInt8(ascii: "_"), UInt8(ascii: "-"):
      true
    default: false
    }
  }

  mutating func take(_ text: StaticString) -> Bool {
    let wanted = UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount)
    guard bytes[at...].starts(with: wanted) else { return false }
    at += wanted.count
    return true
  }

  mutating func expect(_ text: StaticString) throws {
    skipSpaces()
    guard take(text) else { throw error("expected \(text)") }
  }

  mutating func skipSpaces() {
    while let byte = next, byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") { at += 1 }
  }

  /// Spaces, a comment, and the end of the line or file.
  mutating func endLine() throws {
    skipSpaces()
    try skipComment()
    guard next == nil || take("\n") else { throw error("expected the end of the line") }
  }

  private mutating func skipComment() throws {
    guard next == UInt8(ascii: "#") else { return }
    while let byte = next, byte != UInt8(ascii: "\n") {
      try check(byte)
      at += 1
    }
  }

  private func check(_ byte: UInt8) throws {
    if (byte < 32 && byte != UInt8(ascii: "\t")) || byte == 127 { throw error("a character TOML does not allow") }
  }

  mutating func header() throws -> (path: [String], isArray: Bool) {
    let isArray = take("[[")
    if !isArray { _ = take("[") }
    let path = try key().path
    skipSpaces()
    guard isArray ? take("]]") : take("]") else { throw error("a [table] line that does not end") }
    return (path, isArray)
  }

  mutating func key() throws -> (path: [String], last: Range<Int>) {
    var path: [String] = []
    while true {
      skipSpaces()
      let start = at
      if take("\"") {
        path.append(try basic(multiline: false))
      } else if take("'") {
        path.append(try literal(multiline: false))
      } else {
        while let byte = next, Self.isBare(byte) { at += 1 }
        guard at > start else { throw error("expected a key") }
        path.append(String(decoding: bytes[start..<at], as: UTF8.self))
      }
      let last = start..<at
      skipSpaces()
      guard take(".") else { return (path, last) }
    }
  }

  mutating func node() throws -> Table.Node {
    if take("{") { return .table(try inlineTable()) }
    return .value(try value())
  }

  private mutating func value() throws -> JSONValue {
    if take("\"\"\"") { return .text(try basic(multiline: true)) }
    if take("\"") { return .text(try basic(multiline: false)) }
    if take("'''") { return .text(try literal(multiline: true)) }
    if take("'") { return .text(try literal(multiline: false)) }
    if take("true") { return .bool(true) }
    if take("false") { return .bool(false) }
    if take("[") { return .list(try array()) }
    return try number()
  }

  private mutating func array() throws -> [JSONValue] {
    func skip(_ reader: inout Reader) throws {
      repeat {
        reader.skipSpaces()
        try reader.skipComment()
      } while reader.take("\n")
    }
    var list: [JSONValue] = []
    while true {
      try skip(&self)
      if take("]") { return list }
      list.append(try node().value)
      try skip(&self)
      if take("]") { return list }
      guard take(",") else { throw error("expected , or ]") }
    }
  }

  private mutating func inlineTable() throws -> Table {
    let table = Table(.inline)
    skipSpaces()
    if take("}") { return table }
    while true {
      let path = try key().path
      try expect("=")
      skipSpaces()
      let value = try node()
      try table.set(path, to: value, section: 0, self)
      skipSpaces()
      if take("}") { return table }
      guard take(",") else { throw error("expected , or }") }
    }
  }

  private mutating func literal(multiline: Bool) throws -> String {
    if multiline { _ = take("\n") }
    let start = at
    while let byte = next {
      if multiline, take("'''") {
        for _ in 0..<2 where take("'") {}  // up to two quotes of the text's own
        return String(decoding: bytes[start..<at - 3], as: UTF8.self)
      }
      if !multiline, take("'") { return String(decoding: bytes[start..<at - 1], as: UTF8.self) }
      if !(multiline && byte == UInt8(ascii: "\n")) { try check(byte) }
      at += 1
    }
    throw error("text that does not end")
  }

  private mutating func basic(multiline: Bool) throws -> String {
    if multiline { _ = take("\n") }
    var out: [UInt8] = []
    while let byte = next {
      if multiline, take("\"\"\"") {
        for _ in 0..<2 where take("\"") { out.append(UInt8(ascii: "\"")) }  // up to two quotes of the text's own
        return String(decoding: out, as: UTF8.self)
      }
      if !multiline, take("\"") { return String(decoding: out, as: UTF8.self) }
      if take("\\") {
        try escape(into: &out, multiline: multiline)
        continue
      }
      if !(multiline && byte == UInt8(ascii: "\n")) { try check(byte) }
      out.append(byte)
      at += 1
    }
    throw error("text that does not end")
  }

  private mutating func escape(into out: inout [UInt8], multiline: Bool) throws {
    if multiline {  // a backslash at the end of a line joins the next one that is not blank
      let start = at
      skipSpaces()
      if take("\n") {
        repeat { skipSpaces() } while take("\n")
        return
      }
      at = start
    }
    let escapes: [UInt8: UInt8] = [
      UInt8(ascii: "b"): 8, UInt8(ascii: "t"): 9, UInt8(ascii: "n"): 10, UInt8(ascii: "f"): 12, UInt8(ascii: "r"): 13,
      UInt8(ascii: "\""): 34, UInt8(ascii: "\\"): 92,
    ]
    let digits: Int
    if let byte = next, let plain = escapes[byte] {
      at += 1
      out.append(plain)
      return
    } else if take("u") {
      digits = 4
    } else if take("U") {
      digits = 8
    } else {
      throw error("an unknown \\ sequence")
    }
    let hex = bytes[at...].prefix(digits)
    guard hex.count == digits, hex.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }),
      let scalar = UInt32(String(decoding: hex, as: UTF8.self), radix: 16).flatMap(UnicodeScalar.init)
    else { throw error("an unknown character number") }
    at += digits
    out += Array(String(Character(scalar)).utf8)
  }

  private static func pattern(_ text: String) -> NSRegularExpression { try! NSRegularExpression(pattern: "^(?:\(text))") }
  private static let time = #"(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?"#
  private static let dates = pattern(
    #"([0-9]{4})-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])(?:[Tt ]\#(time)(?:[Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])?)?"#)
  private static let times = pattern(time)
  private static let integers = pattern(#"0(?:x[0-9A-Fa-f](?:_?[0-9A-Fa-f])*|b[01](?:_?[01])*|o[0-7](?:_?[0-7])*)"#)
  private static let numbers = pattern(
    #"[+-]?(?:0|[1-9](?:_?[0-9])*)((?:\.[0-9](?:_?[0-9])*)?(?:[eE][+-]?[0-9](?:_?[0-9])*)?)"#)
  private static let others = pattern("[+-]?(?:inf|nan)")

  private mutating func number() throws -> JSONValue {
    let rest = String(decoding: bytes[at...].prefix { $0 != UInt8(ascii: "\n") }, as: UTF8.self) as NSString
    func match(_ pattern: NSRegularExpression) -> NSTextCheckingResult? {
      pattern.firstMatch(in: rest as String, range: NSRange(location: 0, length: rest.length))
    }
    if let found = match(Self.dates) {
      let part = (1...3).map { Int(rest.substring(with: found.range(at: $0)))! }
      let leap = part[0] % 4 == 0 && (part[0] % 100 != 0 || part[0] % 400 == 0)
      guard part[0] > 0, part[2] <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][part[1] - 1] else {
        throw error("a day that does not exist")
      }
      at += found.range.length
      return .object(["date": .text(rest.substring(with: found.range))])
    }
    if let found = match(Self.times) {
      at += found.range.length
      return .object(["date": .text(rest.substring(with: found.range))])
    }
    if let found = match(Self.integers) {
      let text = rest.substring(with: found.range).replacingOccurrences(of: "_", with: "")
      let radix = text.hasPrefix("0x") ? 16 : text.hasPrefix("0o") ? 8 : 2
      guard let int = Int64(text.dropFirst(2), radix: radix) else { throw error("a number too large") }
      at += found.range.length
      return .int(int)
    }
    if let found = match(Self.numbers) {
      let text = rest.substring(with: found.range).replacingOccurrences(of: "_", with: "")
      at += found.range.length
      if found.range(at: 1).length > 0, let real = Double(text) { return .real(real) }
      guard let int = Int64(text) else { throw error("a number too large") }
      return .int(int)
    }
    if let found = match(Self.others), let real = Double(rest.substring(with: found.range)) {
      at += found.range.length
      return .real(real)
    }
    throw error("not a value")
  }
}
