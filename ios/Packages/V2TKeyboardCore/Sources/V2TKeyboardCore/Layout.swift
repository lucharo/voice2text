import CoreGraphics
import Foundation

public enum KeyAction: Hashable, Sendable {
  case character(String)
  case shift, delete, space, returnKey, mic
  /// Opens v2t's emoji panel, in the slot of Apple's emoji key.
  case emoji
  /// The globe: hands over to the next keyboard. Only when iOS draws no globe of its own below the keyboard.
  case nextKeyboard
  /// iPad only: hides the keyboard, as Apple's bottom-right key does.
  case dismiss
  /// The 13-inch iPad keyboard only: a tab character, and caps lock in one tap.
  case tab, capsLock
  case page(KeyboardPage)
}

public enum KeyboardPage: Hashable, Sendable {
  case letters, numbers, symbols

  /// The page a field's keyboard type moves the keys to when they come up or the field changes: a number pad
  /// or numbers-and-punctuation field opens on numbers, as Apple's keyboard does; nil leaves the page alone.
  /// Never while emoji search owns the keys, since the query is typed in letters (#138).
  public static func forField(numeric: Bool, current: KeyboardPage, emojiSearch: Bool) -> KeyboardPage? {
    numeric && current == .letters && !emojiSearch ? .numbers : nil
  }

  /// The page after the host app changed the text: letters when it emptied a field that had text (a sent
  /// message, the next sentence of a typing exercise), as Apple's keyboard does; nil leaves the page alone.
  /// Never in a numeric field, whose page is numbers, or while emoji search owns the keys.
  public static func afterHostEdit(emptied: Bool, numeric: Bool, current: KeyboardPage, emojiSearch: Bool) -> KeyboardPage? {
    emptied && !numeric && current != .letters && !emojiSearch ? .letters : nil
  }
}

/// Notices the host app emptying a field that had text. The keyboard notes whether the field has text after
/// every refresh (its own edits included) and asks on each host callback; iOS sends the text and selection
/// callbacks in either order, and the first one to see the empty field reports it, once.
public struct HostTextWatch: Sendable {
  public private(set) var hadText = false
  public init() {}
  public mutating func note(hasText: Bool) { hadText = hasText }
  public mutating func emptied(hasText: Bool) -> Bool {
    defer { hadText = hasText }
    return hadText && !hasText
  }
}

/// Which of Apple's keyboards the layout follows: the iPhone one; the iPad one (delete and return on the
/// right of their rows, a shift at each end, a hide-keyboard key); or the 13-inch iPad's full keyboard, which
/// adds a number row, tab and caps lock, with the punctuation of a hardware keyboard. An iPad's floating
/// keyboard is phone sized and uses `.phone`.
public enum KeyboardForm: Sendable {
  case phone, pad, padFull

  public var isPad: Bool { self != .phone }

  /// Apple's choice: the phone keyboard on an iPhone and for an iPad's floating keyboard, the full keyboard
  /// on 13-inch iPads (shorter screen side 1024 or 1032 pt) when it spans the screen, the iPad keyboard on
  /// every other iPad.
  public static func choose(isPad: Bool, width: CGFloat, screenShortSide: CGFloat) -> KeyboardForm {
    guard isPad, width >= 600 else { return .phone }
    return screenShortSide >= 1000 && width >= 1000 ? .padFull : .pad
  }
}

/// Where the iPhone's mic key sits: beside return, on the other side of space, or nowhere, its width going to space
/// (a web address, with no space bar to hold, shows it even so). The iPad's has a place of its own.
public enum MicKeyPlace: Sendable {
  case right, left, off
}

/// What a field asks its keyboard for (UIKeyboardType), as Apple's iPhone keyboard answers it (measured on iOS 27.2):
/// keys of its own on the letters page's bottom row, or a pad of digits. The numbers page is the same in every
/// field. The iPad's layouts take no notice of it.
public enum KeyboardField: Hashable, Sendable {
  case standard
  /// @ and . after space.
  case email
  /// . / and the region's domain in place of space, which an address has none of.
  case web
  /// . after space.
  case webSearch
  /// @ and # after space, and no return.
  case twitter
  /// Digits only, three to a row; the decimal pad has the region's separator too. iOS shows its own keyboard in
  /// the fields that ask for a phone pad, so there is none of those here.
  case numberPad, decimalPad

  public var isPad: Bool { self == .numberPad || self == .decimalPad }
}

public struct Key: Hashable, Sendable, Identifiable {
  public let id: String
  public let action: KeyAction
  public let label: String
  public var frame: CGRect
  /// Long-press alternatives, the most likely first (Apple's order for the language).
  public let alternatives: [String]
  public let row: Int
  /// What the key types with shift on, when that is not its capital: "!" on the full keyboard's 1 key.
  public var shifted: String? = nil
  /// Long-press alternatives of `shifted` (the curly quotes for ").
  public var shiftedAlternatives: [String] = []
  /// Long-press choices that stand in for the key's own, and the one a plain release types: an address field's domains.
  public var menu: [String] = []
  public var menuStart = 0

  public var isCharacter: Bool { if case .character = action { true } else { false } }
  /// A letter key with a capital: only these start a swipe, so dragging off , . ' or Spanish º still types
  /// the mark.
  public var startsSwipe: Bool {
    guard case .character(let c) = action, c.first?.isLetter == true else { return false }
    return c.lowercased() != c.uppercased()
  }
  public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

  /// What a character key types, and shows, in a shift state: a shift the user tapped (`manual`) gives its
  /// second mark when it has one ("1" types "!"), otherwise its capital; automatic capitals at the start of
  /// a sentence and caps lock capitalise letters only, as on a hardware keyboard.
  public func output(shift: ShiftState, manual: Bool = true) -> String? {
    guard case .character(let c) = action else { return nil }
    switch shift {
    case .off: return c
    case .on: return manual ? (shifted ?? Self.capital(c)) : Self.capital(c)
    case .locked: return Self.capital(c)
    }
  }

  /// A domain (".com") has no capital.
  private static func capital(_ s: String) -> String { s.hasPrefix(".") ? s : s.uppercased() }

  /// The long-press choices, first the one a plain release types: the shifted mark's own alternatives when
  /// shift gives one, otherwise the key's, capitalised with shift.
  public func longPress(shift: ShiftState, manual: Bool = true) -> [String] {
    if !menu.isEmpty { return menu }
    guard let first = output(shift: shift, manual: manual) else { return [] }
    if let s = shifted, first == s { return [s] + shiftedAlternatives }
    return [first] + alternatives.map { shift == .off ? $0 : Self.capital($0) }
  }
}

/// Key geometry in points for one keyboard width, modelled on Apple's keyboards: four rows (five on the
/// 13-inch iPad's full keyboard), the top row of letters ten keys wide. Hit-testing gives every touch a key: gaps belong to the nearest key, so no tap is
/// lost.
public struct KeyboardLayout: Sendable {
  /// Spacing for one form and orientation; every row has the same pitch.
  public struct Metrics: Sendable, Equatable {
    public let sideInset, gap, keyHeight, rowPitch, topInset, bottomInset: CGFloat
    public var rows = 4
    public var height: CGFloat { topInset + CGFloat(rows) * rowPitch - (rowPitch - keyHeight) + bottomInset }

    /// Apple's portrait iPhone keyboard: 6 pt gaps, 3 pt side margins, a 54 pt row pitch.
    public static let phone = Metrics(sideInset: 3, gap: 6, keyHeight: 42, rowPitch: 54, topInset: 8, bottomInset: 4)
    /// Apple's iPhone keyboard on its side: the same gaps, and rows 40 pt apart (iOS 27.2, iPhone 17 Pro). iOS keeps
    /// the keyboard clear of the screen's round corners itself: its view is 724 pt wide on an 874 pt screen.
    public static let phoneLandscape = Metrics(sideInset: 4, gap: 6, keyHeight: 32, rowPitch: 40, topInset: 5, bottomInset: 4)
    /// Apple's number pad: the keyboard's rows with taller keys, 6 pt apart each way, and room above them for want of a bar.
    public static let numberPad = Metrics(sideInset: 5, gap: 6, keyHeight: 48, rowPitch: 54, topInset: 24, bottomInset: 4)
    public static let numberPadLandscape = Metrics(sideInset: 5, gap: 6, keyHeight: 34, rowPitch: 40, topInset: 8, bottomInset: 4)
    /// Apple's iPad keyboard, ESTIMATED: about 260 pt of keys in portrait and 345 pt in landscape on an
    /// 11-inch iPad, below the suggestion bar. Not yet checked against a screenshot of Apple's own iPad
    /// keyboard: the installed Simulator runtime (iOS 27.1) offers no iPad device. PadKeyboardUITests'
    /// baseline test captures one when an iPad Simulator or device is available.
    public static let padPortrait = Metrics(sideInset: 5, gap: 10, keyHeight: 53, rowPitch: 63, topInset: 8, bottomInset: 6)
    public static let padLandscape = Metrics(sideInset: 6, gap: 12, keyHeight: 72, rowPitch: 84, topInset: 8, bottomInset: 6)
    /// The 13-inch full keyboard, ESTIMATED like the iPad metrics above: five rows of letters, and the same
    /// overall height for its four-row numbers and symbols pages, so the keyboard keeps its height when the
    /// page changes.
    public static let padFullPortrait = Metrics(sideInset: 5, gap: 9, keyHeight: 52, rowPitch: 60, topInset: 8, bottomInset: 6, rows: 5)
    public static let padFullPortraitPages = Metrics(sideInset: 5, gap: 9, keyHeight: 67, rowPitch: 75, topInset: 8, bottomInset: 6)
    public static let padFullLandscape = Metrics(sideInset: 6, gap: 12, keyHeight: 64, rowPitch: 76, topInset: 8, bottomInset: 6, rows: 5)
    public static let padFullLandscapePages = Metrics(sideInset: 6, gap: 12, keyHeight: 83, rowPitch: 95, topInset: 8, bottomInset: 6)
  }

  public let width: CGFloat
  public let page: KeyboardPage
  public let language: KeyboardLanguage
  public let form: KeyboardForm
  /// The currency mark on the numbers page: the region's (£ in the UK) on the English layout, as Apple's
  /// keyboard does; € on the Spanish and French ones.
  public let currency: String
  /// The bottom row has a globe key before the emoji key: iOS asks for one (`needsInputModeSwitchKey`) when it
  /// draws no globe below the keyboard itself (Touch ID iPhones, iPads). Without it the emoji key takes the
  /// globe's slot, as on Apple's keyboard on Face ID iPhones.
  public let nextKeyboardKey: Bool
  public let field: KeyboardField
  public let metrics: Metrics
  public let keys: [Key]
  /// Width of one letter key.
  public let unitWidth: CGFloat
  /// Centre of each letter key by folded byte (a-z), for the swipe decoder and the tap corrector.
  public let letterCenters: [CGPoint?]

  public var height: CGFloat { metrics.height }

  public init(width: CGFloat, page: KeyboardPage = .letters, language: KeyboardLanguage = .english,
              form: KeyboardForm = .phone, landscape: Bool = false, currency: String? = nil, nextKeyboardKey: Bool = true,
              micKey: MicKeyPlace = .right, field: KeyboardField = .standard, region: String? = nil, decimalSeparator: String? = nil) {
    let field = form == .phone ? field : .standard
    let page = field.isPad ? .numbers : page
    self.width = width
    self.nextKeyboardKey = nextKeyboardKey
    self.field = field
    self.page = page
    self.language = language
    self.form = form
    let currency = language.info.euro ? "€" : (currency.flatMap { $0.count == 1 ? $0 : nil } ?? "$")
    self.currency = currency
    let m: Metrics
    switch form {
    case .phone where field.isPad: m = landscape ? .numberPadLandscape : .numberPad
    case .phone: m = landscape ? .phoneLandscape : .phone
    case .pad: m = landscape ? .padLandscape : .padPortrait
    case .padFull where page == .letters: m = landscape ? .padFullLandscape : .padFullPortrait
    case .padFull: m = landscape ? .padFullLandscapePages : .padFullPortraitPages
    }
    self.metrics = m
    let (keys, u): ([Key], CGFloat)
    switch form {
    case .phone where field.isPad:
      (keys, u) = Self.buildNumberPad(width: width, m: m, landscape: landscape, globe: nextKeyboardKey,
                                      separator: field == .decimalPad ? (decimalSeparator ?? ".") : nil)
    case .phone:
      (keys, u) = Self.buildPhone(width: width, page: page, language: language, currency: currency, m: m, globe: nextKeyboardKey,
                                  mic: micKey, field: field, domains: Domains(region: region))
    case .padFull where page == .letters: (keys, u) = Self.buildFull(width: width, language: language, m: m, globe: nextKeyboardKey)
    case .pad, .padFull: (keys, u) = Self.buildPad(width: width, page: page, language: language, currency: currency, m: m, globe: nextKeyboardKey)
    }
    self.keys = keys
    self.unitWidth = u
    var centers = [CGPoint?](repeating: nil, count: 128)
    for k in keys where page == .letters {
      if case .character(let c) = k.action, let b = c.unicodeScalars.first, c.unicodeScalars.count == 1, (0x61...0x7A).contains(b.value) {
        centers[Int(b.value)] = k.center
      }
    }
    self.letterCenters = centers
  }

  /// The characters of each page's three rows, as on the iPhone keyboard (the iPad moves the last of the
  /// numbers and symbols middle rows down, beside its wider return key).
  static func rows(_ page: KeyboardPage, _ language: KeyboardLanguage, currency: String = "$") -> [[String]] {
    switch page {
    case .letters:
      return ["qwertyuiop", "asdfghjkl" + language.info.extraLetters, "zxcvbnm"].map { $0.map(String.init) }
    case .numbers:
      return ["1234567890".map(String.init), ["-", "/", ":", ";", "(", ")", currency, "&", "@", "\""], [".", ",", "?", "!", "'"]]
    case .symbols:
      // the other currencies, with $ standing in for the one the numbers page already has
      let others = ["€", "£", "¥"].map { $0 == currency ? "$" : $0 }
      return [["[", "]", "{", "}", "#", "%", "^", "*", "+", "="], ["_", "\\", "|", "~", "<", ">"] + others + ["•"], [".", ",", "?", "!", "'"]]
    }
  }

  /// The row-2 key that switches page, beside the characters (shift on the letters page).
  static func pageSwitch(_ page: KeyboardPage) -> (id: String, action: KeyAction, label: String) {
    switch page {
    case .letters: ("shift", .shift, "shift")
    case .numbers: ("symbols", .page(.symbols), "#+=")
    case .symbols: ("numbers", .page(.numbers), "123")
    }
  }

  static func buildPhone(width: CGFloat, page: KeyboardPage, language: KeyboardLanguage, currency: String, m: Metrics, globe: Bool,
                         mic: MicKeyPlace, field: KeyboardField, domains: Domains) -> ([Key], CGFloat) {
    let sideInset = m.sideInset, gap = m.gap, keyHeight = m.keyHeight
    func y(_ row: Int) -> CGFloat { m.topInset + CGFloat(row) * m.rowPitch }
    let u = (width - 2 * sideInset - 9 * gap) / 10
    var keys: [Key] = []
    func charRow(_ row: Int, _ chars: [String], leading: CGFloat) {
      for (i, c) in chars.enumerated() {
        let x = leading + CGFloat(i) * (u + gap)
        keys.append(Key(id: "\(page)-\(c)", action: .character(c), label: c, frame: CGRect(x: x, y: y(row), width: u, height: keyHeight),
                        alternatives: alternatives(c, language), row: row))
      }
    }
    func centred(_ n: Int) -> CGFloat { (width - (CGFloat(n) * u + CGFloat(n - 1) * gap)) / 2 }
    let side = 1.3 * u + 0.5 * gap  // shift / delete
    let r = rows(page, language, currency: currency)
    charRow(0, r[0], leading: sideInset)
    charRow(1, r[1], leading: page == .letters ? centred(r[1].count) : sideInset)
    if page == .letters {
      charRow(2, r[2], leading: centred(r[2].count))
    } else {
      // Apple's numbers and symbols pages: the five marks share the row between the page key and delete,
      // each about 1.5 keys wide, set off from those two by a double gap (measured on an iPhone 17 Pro, iOS 26)
      let inner = width - 2 * (sideInset + side) - 4 * gap - 4 * gap
      let w = inner / CGFloat(r[2].count)
      for (i, c) in r[2].enumerated() {
        let x = sideInset + side + 2 * gap + CGFloat(i) * (w + gap)
        keys.append(Key(id: "\(page)-\(c)", action: .character(c), label: c, frame: CGRect(x: x, y: y(2), width: w, height: keyHeight),
                        alternatives: alternatives(c, language), row: 2))
      }
    }
    let sw = pageSwitch(page)
    keys.append(Key(id: sw.id, action: sw.action, label: sw.label, frame: CGRect(x: sideInset, y: y(2), width: side, height: keyHeight), alternatives: [], row: 2))
    keys.append(Key(id: "delete", action: .delete, label: "delete", frame: CGRect(x: width - sideInset - side, y: y(2), width: side, height: keyHeight), alternatives: [], row: 2))

    // bottom row as Apple's iOS 27 keyboard: page switch, emoji (after the globe when iOS asks for one), space,
    // mic, return; or the mic before space, or none. An address field's own keys follow space, or stand in for it
    let small = 1.2 * u
    let pageKey: (KeyAction, String) = page == .letters ? (.page(.numbers), "123") : (.page(.letters), "ABC")
    /// A nil width shares what the row has left with the others.
    typealias Slot = (id: String, action: KeyAction, label: String, width: CGFloat?, domains: Domains?)
    func mark(_ c: String, _ w: CGFloat?, _ domains: Domains? = nil) -> Slot { ("\(page)-\(c)", .character(c), c, w, domains) }
    let space: Slot = ("space", .space, language.info.space, nil, nil)
    let middle: [Slot]
    switch page == .letters ? field : .standard {
    case .email: middle = [space, mark("@", small), mark(".", small, domains)]
    case .web: middle = [mark(".", nil), mark("/", nil), mark(domains.all[domains.first], nil, domains)]
    case .webSearch: middle = [space, mark(".", u, domains)]
    case .twitter: middle = [space, mark("@", small), mark("#", small)]
    case .standard, .numberPad, .decimalPad: middle = [space]
    }
    // with no space bar to hold, the mic key is the way to dictate
    let mic = mic == .off && !middle.contains { $0.action == .space } ? .left : mic
    // Apple's standard row without a mic key: Return spans 279 of 1206 pixels on an iPhone 17 Pro
    // (iOS 27.2). Keep the narrower key where address marks or a mic share the row.
    let ret = mic == .off && middle.count == 1 ? width * 93 / 402 : 1.6 * u
    let micKey: [Slot] = [("mic", .mic, "mic", small, nil)]
    let bottom: [Slot] = [("page", pageKey.0, pageKey.1, small, nil)] + Self.switchKeys(globe: globe, small).map { ($0.0, $0.1, $0.2, $0.3, nil) }
      + (mic == .left ? micKey : []) + middle + (mic == .right ? micKey : [])
      + (page == .letters && field == .twitter ? [] : [("return", .returnKey, language.info.returnKey, ret, nil)])
    let fixed = bottom.compactMap(\.width).reduce(0, +) + CGFloat(bottom.count - 1) * gap
    let share = (width - 2 * sideInset - fixed) / CGFloat(bottom.count(where: { $0.width == nil }))
    var x = sideInset
    for slot in bottom {
      let w = slot.width ?? share
      let alts: [String] = if case .character(let c) = slot.action { alternatives(c, language) } else { [] }
      keys.append(Key(id: slot.id, action: slot.action, label: slot.label, frame: CGRect(x: x, y: y(3), width: w, height: keyHeight),
                      alternatives: alts, row: 3, menu: slot.domains?.all ?? [], menuStart: slot.domains?.first ?? 0))
      x += w + gap
    }
    return (keys, u)
  }

  /// The domains an address field offers, in the menu's order, and the one its key types. The UK's are Apple's (iOS
  /// 27.2); elsewhere, not checked against Apple's, .com leads and the region's own is in the menu.
  struct Domains {
    let all: [String]
    let first: Int
    init(region: String?) {
      if region == "GB" {
        (all, first) = ([".net", ".uk", ".eu", ".edu", ".ie", ".co.uk", ".com", ".org"], 5)
      } else {
        let own = region.flatMap { $0.count == 2 ? [".\($0.lowercased())"] : nil } ?? []
        (all, first) = ([".net", ".edu"] + own + [".com", ".org"], 2 + own.count)
      }
    }
  }

  /// Apple's number pad: 1 to 9, then the separator (or nothing), 0 and delete. On its side it is 3/5 of the width, in
  /// the middle. The globe, when iOS asks for one, takes the empty corner, or half of the separator's.
  static func buildNumberPad(width: CGFloat, m: Metrics, landscape: Bool, globe: Bool, separator: String?) -> ([Key], CGFloat) {
    let span = landscape ? 0.6 * width : width - 2 * m.sideInset
    let w = (span - 2 * m.gap) / 3, x0 = (width - span) / 2
    func frame(_ row: Int, _ column: CGFloat, _ w: CGFloat) -> CGRect {
      CGRect(x: x0 + column, y: m.topInset + CGFloat(row) * m.rowPitch, width: w, height: m.keyHeight)
    }
    var keys = (1...9).map { n in
      Key(id: "numbers-\(n)", action: .character("\(n)"), label: "\(n)", frame: frame((n - 1) / 3, CGFloat((n - 1) % 3) * (w + m.gap), w),
          alternatives: [], row: (n - 1) / 3)
    }
    let corner: [(String, KeyAction, String)] = (globe ? [("globe", .nextKeyboard, "next keyboard")] : [])
      + (separator.map { [("numbers-\($0)", .character($0), $0)] } ?? [])
    let cw = corner.count == 2 ? (w - m.gap) / 2 : w
    for (i, k) in corner.enumerated() {
      keys.append(Key(id: k.0, action: k.1, label: k.2, frame: frame(3, CGFloat(i) * (cw + m.gap), cw), alternatives: [], row: 3))
    }
    keys.append(Key(id: "numbers-0", action: .character("0"), label: "0", frame: frame(3, w + m.gap, w), alternatives: [], row: 3))
    keys.append(Key(id: "delete", action: .delete, label: "delete", frame: frame(3, 2 * (w + m.gap), w), alternatives: [], row: 3))
    return (keys, w)
  }

  /// Apple's iPad keyboard: an 11.45-unit grid. Top row ten keys and delete; middle row indented, then
  /// return; third row a shift at each end around the letters and , and . ; bottom row next keyboard and
  /// emoji, page switch, mic, space, page switch, hide keyboard.
  static func buildPad(width: CGFloat, page: KeyboardPage, language: KeyboardLanguage, currency: String, m: Metrics, globe: Bool) -> ([Key], CGFloat) {
    let s = m.sideInset, g = m.gap, h = m.keyHeight
    func y(_ row: Int) -> CGFloat { m.topInset + CGFloat(row) * m.rowPitch }
    let u = (width - 2 * s - 10 * g) / 11.45
    var keys: [Key] = []
    /// Lays `items` left to right from `x0`; a nil width takes whatever the row has left.
    func row(_ r: Int, from x0: CGFloat, _ items: [(id: String, action: KeyAction, label: String, w: CGFloat?, alts: [String])]) {
      let fixed = items.compactMap(\.w).reduce(0, +)
      let flex = max(u, width - s - x0 - fixed - CGFloat(items.count - 1) * g)
      var x = x0
      for it in items {
        let w = it.w ?? flex
        keys.append(Key(id: it.id, action: it.action, label: it.label, frame: CGRect(x: x, y: y(r), width: w, height: h), alternatives: it.alts, row: r))
        x += w + g
      }
    }
    func chars(_ cs: [String]) -> [(id: String, action: KeyAction, label: String, w: CGFloat?, alts: [String])] {
      cs.map { c in
        let alts: [String] = page == .letters && c == "," ? ["!"] : page == .letters && c == "." ? ["?", "…"] : alternatives(c, language)
        return ("\(page)-\(c)", .character(c), c, u, alts)
      }
    }
    var r = rows(page, language, currency: currency)
    if page != .letters { r[2].append(r[1].removeLast()) }  // the quote or bullet moves down beside the wider return
    // the third row holds nine keys between its two page keys, as the letters row does with , and .
    switch page {
    case .letters: r[2] += [",", "."]
    case .numbers: r[2] += ["%", "*", "#"]
    case .symbols: r[2] += ["…", "°", "§"]
    }
    row(0, from: s, chars(r[0]) + [("delete", .delete, "delete", nil, [])])
    let indent: CGFloat = page == .letters ? (r[1].count == 10 ? 0.2 * u : 0.5 * u) : 0
    row(1, from: s + indent, chars(r[1]) + [("return", .returnKey, language.info.returnKey, nil, [])])
    let sw = pageSwitch(page)
    row(2, from: s, [(sw.id, sw.action, sw.label, u, [])] + chars(r[2]) + [("\(sw.id)-right", sw.action, sw.label, nil, [])])
    let pageKey: (KeyAction, String) = page == .letters ? (.page(.numbers), ".?123") : (.page(.letters), "ABC")
    row(3, from: s, Self.switchKeys(globe: globe, u).map { ($0.0, $0.1, $0.2, $0.3, []) } + [
      ("page", pageKey.0, pageKey.1, 1.45 * u, []),
      ("mic", .mic, "mic", u, []),
      ("space", .space, language.info.space, nil, []),
      ("page-right", pageKey.0, pageKey.1, 1.45 * u, []),
      ("dismiss", .dismiss, "hide keyboard", 1.45 * u, []),
    ])
    return (keys, u)
  }

  /// Apple's 13-inch iPad keyboard, letters page: the number row and delete; tab, the letters and brackets;
  /// caps lock, the home row and return; shift, the letters and punctuation, shift; then the iPad bottom row.
  /// Shift types a key's second mark as on a hardware keyboard (1 gives !). Spanish follows Apple's Spanish
  /// layout without its ´ and ` dead keys (accents come from long-press and autocorrect, as on the other
  /// layouts); @ and + take their place on the tab row.
  static func buildFull(width: CGFloat, language: KeyboardLanguage, m: Metrics, globe: Bool) -> ([Key], CGFloat) {
    let s = m.sideInset, g = m.gap, h = m.keyHeight
    func y(_ row: Int) -> CGFloat { m.topInset + CGFloat(row) * m.rowPitch }
    let u = (width - 2 * s - 13 * g) / 14.6  // the number row: 13 character keys and a 1.6-unit delete
    typealias Item = (id: String, action: KeyAction, label: String, w: CGFloat?, shifted: String?)
    var keys: [Key] = []
    func row(_ r: Int, _ items: [Item]) {
      let fixed = items.compactMap(\.w).reduce(0, +)
      let flex = max(u, width - 2 * s - fixed - CGFloat(items.count - 1) * g)
      var x = s
      for it in items {
        let w = it.w ?? flex
        let alts: [String] = if case .character(let c) = it.action { alternatives(c, language) } else { [] }
        keys.append(Key(id: it.id, action: it.action, label: it.label, frame: CGRect(x: x, y: y(r), width: w, height: h),
                        alternatives: alts, row: r, shifted: it.shifted,
                        shiftedAlternatives: it.shifted.map { alternatives($0, language) } ?? []))
        x += w + g
      }
    }
    /// Character keys from pairs of base and shifted marks ("1!"); a single character shifts to its capital.
    func chars(_ pairs: [String]) -> [Item] {
      pairs.map { pair in
        let base = String(pair.first!), up = pair.count > 1 ? String(pair.dropFirst()) : nil
        return ("letters-\(base)", .character(base), base, u, up)
      }
    }
    let es = language == .spanish
    let numbers = es ? ["ºª", "1!", "2\"", "3·", "4$", "5%", "6&", "7/", "8(", "9)", "0=", "'?", "¡¿"]
                     : ["`~", "1!", "2@", "3#", "4$", "5%", "6^", "7&", "8*", "9(", "0)", "-_", "=+"]
    let tabRow = "qwertyuiop".map(String.init) + (es ? ["@#", "+*"] : ["[{", "]}", "\\|"])
    let homeRow = (es ? "asdfghjklñç" : "asdfghjkl").map(String.init) + (es ? [] : [";:", "'\""])
    let bottomRow = (es ? ["<>"] : []) + "zxcvbnm".map(String.init) + (es ? [",;", ".:", "-_"] : [",<", ".>", "/?"])
    row(0, chars(numbers) + [("delete", .delete, "delete", nil, nil)])
    row(1, [("tab", .tab, "tab", nil, nil)] + chars(tabRow))
    row(2, [("capslock", .capsLock, "caps lock", 1.9 * u, nil)] + chars(homeRow) + [("return", .returnKey, language.info.returnKey, nil, nil)])
    row(3, [("shift", .shift, "shift", (es ? 1.4 : 2.4) * u, nil)] + chars(bottomRow) + [("shift-right", .shift, "shift", nil, nil)])
    row(4, Self.switchKeys(globe: globe, 1.6 * u).map { ($0.0, $0.1, $0.2, $0.3, nil) } + [
      ("page", .page(.numbers), ".?123", 1.6 * u, nil),
      ("mic", .mic, "mic", 1.3 * u, nil),
      ("space", .space, language.info.space, nil, nil),
      ("page-right", .page(.numbers), ".?123", 1.6 * u, nil),
      ("dismiss", .dismiss, "hide keyboard", 1.6 * u, nil),
    ])
    return (keys, u)
  }

  /// The bottom row's globe (when iOS asks for one) and emoji keys, each `w` wide. Apple's own keyboard has one
  /// key for both, since its emoji keyboard is one of the keyboards the globe cycles through; v2t's emoji
  /// panel is not, so it needs a key of its own.
  static func switchKeys(globe: Bool, _ w: CGFloat) -> [(String, KeyAction, String, CGFloat)] {
    (globe ? [("globe", KeyAction.nextKeyboard, "next keyboard", w)] : []) + [("emoji", KeyAction.emoji, "emoji", w)]
  }

  /// The key a touch at `p` belongs to: its row by the midpoint between rows, then the horizontally nearest
  /// key in that row.
  public func key(at p: CGPoint) -> Key? {
    let m = metrics
    let row = max(0, min(m.rows - 1, Int(((p.y - m.topInset + (m.rowPitch - m.keyHeight) / 2) / m.rowPitch).rounded(.down))))
    var best: Key?, bestD = CGFloat.infinity
    for k in keys where k.row == row {
      let d = p.x < k.frame.minX ? k.frame.minX - p.x : (p.x > k.frame.maxX ? p.x - k.frame.maxX : 0)
      if d < bestD { bestD = d; best = k }
    }
    return best
  }


  static func alternatives(_ c: String, _ lang: KeyboardLanguage) -> [String] {
    // Apple's long-press sets; a language's own order (its letter first) where it has one.
    if let own = lang.info.accents[c] { return own }
    return switch c {
    case "a": ["à", "á", "â", "ä", "æ", "ã", "å", "ā"]
    case "e": ["è", "é", "ê", "ë", "ē", "ė", "ę"]
    case "i": ["î", "ï", "í", "ī", "į", "ì"]
    case "o": ["ô", "ö", "ò", "ó", "œ", "ø", "ō", "õ"]
    case "u": ["û", "ü", "ù", "ú", "ū"]
    case "n": ["ñ", "ń"]
    case "c": ["ç", "ć", "č"]
    case "s": ["ß", "ś", "š"]
    case "y": ["ÿ"]
    case "z": ["ž", "ź", "ż"]
    case "l": ["ł"]
    case "?": ["¿"]
    case "!": ["¡"]
    case "'": ["’", "‘", "`"]
    case "\"": ["”", "“", "„", "«", "»"]
    case "-": ["–", "—", "•"]
    case "$", "€", "£", "¥", "₹", "₩", "₽": ["$", "€", "£", "¥", "₩", "₽", "¢"].filter { $0 != c }
    case ".": ["…"]
    case "/": ["\\"]
    default: []
    }
  }
}
