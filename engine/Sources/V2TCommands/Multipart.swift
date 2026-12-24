import Foundation

/// The parts of a multipart/form-data body, the first of each name.
struct Multipart {
  struct Problem: Error { let description: String }
  /// A file's name; empty for a plain field.
  private(set) var parts: [String: (file: String, data: Data)] = [:]

  init(_ body: Data, type: String) throws {
    let header = Self.parameters(of: type)
    guard type.lowercased().hasPrefix("multipart/form-data"), let boundary = header["boundary"], !boundary.isEmpty else {
      throw Problem(description: "expected a multipart/form-data body with a boundary")
    }
    // a part starts after a new line and --boundary; the first has no new line before it
    let mark = Data("\r\n--\(boundary)".utf8), blank = Data("\r\n\r\n".utf8)
    var next = body.starts(with: mark.dropFirst(2)) ? body.startIndex + mark.count - 2 : body.range(of: mark)?.upperBound
    while let start = next, !body[start...].starts(with: Data("--".utf8)) {
      let end = body.range(of: mark, in: start..<body.endIndex)
      next = end?.upperBound
      let part = body[start..<(end?.lowerBound ?? body.endIndex)]
      guard let gap = part.range(of: blank) else { continue }
      for line in String(decoding: part[..<gap.lowerBound], as: UTF8.self).split(whereSeparator: \.isNewline)
      where line.lowercased().hasPrefix("content-disposition:") {
        let about = Self.parameters(of: String(line))
        guard let name = about["name"], parts[name] == nil else { continue }
        parts[name] = (about["filename"] ?? "", Data(part[gap.upperBound...]))
      }
    }
  }

  func text(_ name: String) -> String? { parts[name].map { String(decoding: $0.data, as: UTF8.self) } }

  /// `boundary` and its like in a header: `form-data; name="file"; filename="a; b.wav"`.
  static func parameters(of header: String) -> [String: String] {
    var pieces = [""], isQuoted = false, isEscaped = false
    for character in header {
      if isEscaped || (character != "\"" && character != "\\" && character != ";") || (isQuoted && character == ";") {
        pieces[pieces.count - 1].append(character)
        isEscaped = false
      } else if character == "\"" {
        isQuoted.toggle()
      } else if character == ";" {
        pieces.append("")
      } else {
        isEscaped = true
      }
    }
    let pairs = pieces.dropFirst().compactMap { piece -> (String, String)? in
      let sides = piece.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard sides.count == 2 else { return nil }
      return (sides[0].trimmingCharacters(in: .whitespaces).lowercased(), sides[1].trimmingCharacters(in: .whitespaces))
    }
    return Dictionary(pairs) { first, _ in first }
  }
}
