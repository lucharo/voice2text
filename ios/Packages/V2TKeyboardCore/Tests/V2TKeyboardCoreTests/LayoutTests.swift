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
    for l in [en, es, KeyboardLayout(width: 402, page: .numbers), KeyboardLayout(width: 375, page: .symbols)] {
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
}
