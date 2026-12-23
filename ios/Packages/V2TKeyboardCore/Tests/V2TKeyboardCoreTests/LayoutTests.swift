import CoreGraphics
import Testing
@testable import V2TKeyboardCore

struct LayoutTests {
  let en = KeyboardLayout(width: 402, language: .english)
  let es = KeyboardLayout(width: 402, language: .spanish)

  func labels(_ l: KeyboardLayout, row: Int) -> [String] {
    l.keys.filter { $0.row == row && $0.isCharacter }.sorted { $0.frame.minX < $1.frame.minX }.map(\.label)
  }

  @Test func englishLettersFollowQwerty() {
    #expect(labels(en, row: 0) == "qwertyuiop".map(String.init))
    #expect(labels(en, row: 1) == "asdfghjkl".map(String.init))
    #expect(labels(en, row: 2) == "zxcvbnm".map(String.init))
  }

  @Test func spanishHomeRowEndsWithEnye() {
    #expect(labels(es, row: 1) == "asdfghjklñ".map(String.init))
  }

  /// French is QWERTY with nothing added, named in French, types the euro, and holds é first under e.
  @Test func frenchIsQwertyNamedInFrench() {
    let fr = KeyboardLayout(width: 402, language: .french, currency: "£")
    #expect(labels(fr, row: 0) == "qwertyuiop".map(String.init))
    #expect(labels(fr, row: 1) == "asdfghjkl".map(String.init))
    #expect(fr.keys.first { $0.id == "space" }?.label == "espace")
    #expect(fr.keys.first { $0.id == "return" }?.label == "retour")
    #expect(KeyboardLayout(width: 402, page: .numbers, language: .french, currency: "£").keys.contains { $0.label == "€" })
    #expect(fr.keys.first { $0.label == "e" }?.alternatives.first == "é")
    #expect(fr.keys.first { $0.label == "c" }?.alternatives.first == "ç")
  }

  /// Every language names all the return key's actions and emoji categories, so a new one cannot leave a gap.
  @Test func everyLanguageNamesEverything() {
    for lang in KeyboardLanguage.allCases {
      #expect(lang.info.returnActions.count == 6, "\(lang)")
      #expect(lang.info.emojiCategories.count == 9, "\(lang)")
    }
  }

  @Test func everyKeyFitsInsideTheKeyboardWithoutOverlap() {
    var layouts = [en, es, KeyboardLayout(width: 402, page: .numbers), KeyboardLayout(width: 375, page: .symbols)]
    for f in Self.fields {
      layouts.append(KeyboardLayout(width: 724, landscape: true, field: f))
      for w in [402, 320] { layouts += [true, false].map { KeyboardLayout(width: CGFloat(w), nextKeyboardKey: $0, field: f, region: "GB") } }
    }
    for l in layouts {
      #expect(Set(l.keys.map(\.id)).count == l.keys.count, "a key is there twice")
      for k in l.keys {
        #expect(k.frame.minX >= 0 && k.frame.maxX <= l.width && k.frame.maxY <= l.height, "\(k.id)")
        for o in l.keys where o.id != k.id { #expect(!k.frame.insetBy(dx: 0.5, dy: 0.5).intersects(o.frame), "\(k.id) overlaps \(o.id)") }
      }
    }
  }

  @Test func touchesInGapsAndMarginsStillHitTheNearestKey() {
    let q = en.keys.first { $0.label == "q" }!, w = en.keys.first { $0.label == "w" }!
    #expect(en.key(at: CGPoint(x: 0.5, y: q.frame.midY))?.label == "q")  // left margin
    #expect(en.key(at: CGPoint(x: q.frame.maxX + 2, y: q.frame.midY))?.label == "q")  // gap, nearer q
    #expect(en.key(at: CGPoint(x: w.frame.minX - 2, y: w.frame.minY - 4))?.label == "w")  // gap above the row
    #expect(en.key(at: CGPoint(x: q.frame.midX, y: q.frame.maxY + 5))?.label == "q")  // row gap, upper half
    #expect(en.key(at: CGPoint(x: q.frame.midX, y: q.frame.maxY + 7))?.label == "a")  // row gap, lower half
  }

  @Test func currencyAndLongPressFollowTheLanguage() {
    #expect(KeyboardLayout(width: 402, page: .numbers, language: .spanish).keys.contains { $0.label == "€" })
    #expect(KeyboardLayout(width: 402, page: .numbers, language: .english).keys.contains { $0.label == "$" })
    #expect(es.keys.first { $0.label == "e" }?.alternatives.first == "é")
    #expect(es.keys.first { $0.label == "n" }?.alternatives.first == "ñ")
  }

  @Test func theRegionCurrencyLeadsAndDollarMovesToSymbols() {
    let numbers = KeyboardLayout(width: 402, page: .numbers, currency: "£"), symbols = KeyboardLayout(width: 402, page: .symbols, currency: "£")
    #expect(numbers.keys.contains { $0.label == "£" } && !numbers.keys.contains { $0.label == "$" })
    #expect(symbols.keys.filter { $0.row == 1 }.map(\.label).suffix(4) == ["€", "$", "¥", "•"])
    // a multi-character symbol ("CHF") is not a key; the dollar stays
    #expect(KeyboardLayout(width: 402, page: .numbers, currency: "CHF").keys.contains { $0.label == "$" })
    // the region's currency key keeps the long-press list the dollar key had
    #expect(numbers.keys.first { $0.label == "£" }?.alternatives.first == "$")
  }

  /// Measured on an iPhone 17 Pro (iOS 26): the five marks of the numbers page's third row are about 1.5
  /// letter keys wide and fill the row between the page key and delete.
  @Test func numbersThirdRowMarksAreWideAndFillTheRow() {
    let l = KeyboardLayout(width: 402, page: .numbers)
    let row = l.keys.filter { $0.row == 2 }.sorted { $0.frame.minX < $1.frame.minX }
    #expect(row.map(\.label) == ["#+=", ".", ",", "?", "!", "'", "delete"])
    let marks = row.dropFirst().dropLast()
    for k in marks { #expect(abs(k.frame.width / l.unitWidth - 1.48) < 0.1, "\(k.label) is \(k.frame.width / l.unitWidth) keys wide") }
    #expect(abs((marks.first!.frame.minX - row.first!.frame.maxX) - (row.last!.frame.minX - marks.last!.frame.maxX)) < 0.5)
  }

  static let fields: [KeyboardField] = [.standard, .email, .web, .webSearch, .twitter, .numberPad, .decimalPad]

  func bottom(_ field: KeyboardField, page: KeyboardPage = .letters, mic: MicKeyPlace = .right) -> [String] {
    KeyboardLayout(width: 402, page: page, nextKeyboardKey: false, micKey: mic, field: field, region: "GB").keys
      .filter { $0.row == 3 }.sorted { $0.frame.minX < $1.frame.minX }.map(\.label)
  }

  /// The keys Apple's iOS 27.2 keyboard puts beside space in each field, among v2t's own emoji and mic keys.
  @Test func anAddressFieldHasItsOwnKeysOnTheLettersPage() {
    #expect(bottom(.standard) == ["123", "emoji", "space", "mic", "return"])
    #expect(bottom(.email) == ["123", "emoji", "space", "@", ".", "mic", "return"])
    #expect(bottom(.web) == ["123", "emoji", ".", "/", ".co.uk", "mic", "return"])
    #expect(bottom(.webSearch) == ["123", "emoji", "space", ".", "mic", "return"])
    #expect(bottom(.twitter) == ["123", "emoji", "space", "@", "#", "mic"])
    for f in [KeyboardField.email, .web, .webSearch, .twitter] {
      #expect(bottom(f, page: .numbers) == ["ABC", "emoji", "space", "mic", "return"], "\(f)")
    }
  }

  /// Without a mic key, holding space dictates; a web address has no space bar, so its row keeps the mic key.
  @Test func everyFieldWithLettersHasAWayToDictate() {
    #expect(bottom(.email, mic: .off) == ["123", "emoji", "space", "@", ".", "return"])
    #expect(bottom(.webSearch, mic: .off) == ["123", "emoji", "space", ".", "return"])
    #expect(bottom(.twitter, mic: .off) == ["123", "emoji", "space", "@", "#"])
    #expect(bottom(.web, mic: .off) == ["123", "emoji", "mic", ".", "/", ".co.uk", "return"])
    #expect(bottom(.web, page: .numbers, mic: .off) == ["ABC", "emoji", "space", "return"])
    #expect(bottom(.email, mic: .left) == ["123", "emoji", "mic", "space", "@", ".", "return"])
  }

  /// Holding . in an email field offers the domains, the UK's own picked first, as Apple's keyboard does there.
  @Test func aHeldFullStopOffersDomains() throws {
    func held(_ field: KeyboardField, _ label: String, region: String?) throws -> (menu: [String], first: String) {
      let k = try #require(KeyboardLayout(width: 402, field: field, region: region).keys.first { $0.label == label })
      return (k.longPress(shift: .on), k.longPress(shift: .on)[k.menuStart])
    }
    let uk = try held(.email, ".", region: "GB")
    #expect(uk == ([".net", ".uk", ".eu", ".edu", ".ie", ".co.uk", ".com", ".org"], ".co.uk"))
    #expect(try held(.webSearch, ".", region: "ES") == ([".net", ".edu", ".es", ".com", ".org"], ".com"))
    #expect(try held(.web, ".com", region: nil) == ([".net", ".edu", ".com", ".org"], ".com"))
    #expect(try held(.web, ".", region: "GB") == ([".", "…"], "."))
    #expect(try held(.web, "/", region: "GB") == (["/", "\\"], "/"))
  }

  @Test func aDomainHasNoCapital() throws {
    let k = try #require(KeyboardLayout(width: 402, field: .web).keys.first { $0.label == ".com" })
    #expect([ShiftState.off, .on, .locked].map { k.output(shift: $0) } == [".com", ".com", ".com"])
  }

  @Test func aNumberFieldGetsApplesPadOnAnyPage() {
    func rows(_ field: KeyboardField, globe: Bool = false) -> [[String]] {
      let l = KeyboardLayout(width: 402, page: .letters, nextKeyboardKey: globe, field: field, decimalSeparator: ",")
      #expect(l.page == .numbers)
      return (0..<4).map { r in l.keys.filter { $0.row == r }.sorted { $0.frame.minX < $1.frame.minX }.map(\.label) }
    }
    let digits = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]]
    #expect(rows(.numberPad) == digits + [["0", "delete"]])
    #expect(rows(.decimalPad) == digits + [[",", "0", "delete"]])
    #expect(rows(.numberPad, globe: true) == digits + [["next keyboard", "0", "delete"]])
    #expect(rows(.decimalPad, globe: true) == digits + [["next keyboard", ",", "0", "delete"]])
    let l = KeyboardLayout(width: 402, nextKeyboardKey: false, field: .numberPad)
    #expect(l.key(at: CGPoint(x: 60, y: l.height - 20))?.label == "0")  // the empty corner belongs to the nearest key
  }

  /// Apple's iPhone keyboard on its side: rows 40 pt apart against 54 upright. The iPad has metrics of its own.
  @Test func anIPhoneOnItsSideGetsLowerKeys() {
    #expect(KeyboardLayout(width: 724, landscape: true).metrics == .phoneLandscape)
    #expect(KeyboardLayout(width: 724, landscape: true, field: .decimalPad).metrics == .numberPadLandscape)
    #expect(KeyboardLayout(width: 402).height - KeyboardLayout(width: 724, landscape: true).height > 50)
    let pad = KeyboardLayout(width: 1194, form: .pad, landscape: true, field: .email)
    #expect(pad.metrics == .padLandscape && pad.field == .standard)
  }
}
