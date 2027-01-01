import UIKit
import V2TKeyboardCore

/// What the key area reports to the controller. Character keys fire on release, as Apple's do, so a finger
/// can slide off a wrong key; delete fires on touch-down and repeats.
@MainActor protocol KeyboardViewDelegate: AnyObject {
  /// `landed`: when the finger touched the key, the touch's own time; nil when no finger did, when it was held for an
  /// accent, or when it landed on another key and slid.
  func keyboardView(_ v: KeyboardView, typed text: String, at point: CGPoint?, landed: TimeInterval?)
  func keyboardView(_ v: KeyboardView, action: KeyAction)
  func keyboardViewDelete(_ v: KeyboardView, wholeWord: Bool)
  func keyboardView(_ v: KeyboardView, swiped trace: [CGPoint], gesture: Int)
  func keyboardView(_ v: KeyboardView, moveCursor by: Int)
  func keyboardViewKeyDown(_ v: KeyboardView)
  func keyboardView(_ v: KeyboardView, dictateIn place: DictationPlace)
  /// The iPad's mic key was held (#278).
  func keyboardViewHeldMic(_ v: KeyboardView)
  /// A held space bar now dictates when the finger lifts (`.mic`), unless it slides first.
  func keyboardViewSpaceWillDictate(_ v: KeyboardView)
}

extension KeyboardViewDelegate {
  func keyboardView(_ v: KeyboardView, dictateIn place: DictationPlace) {}
  func keyboardViewHeldMic(_ v: KeyboardView) {}
  func keyboardViewSpaceWillDictate(_ v: KeyboardView) {}
}

/// Changes layers at once and together, as Apple's keys do. Left to itself Core Animation fades and slides each one
/// for 0.25 s: all 26 letters, after every sentence's first.
@MainActor func atOnce(_ change: () -> Void) {
  CATransaction.begin()
  CATransaction.setDisableActions(true)
  change()
  CATransaction.commit()
}

/// A key's letters. Core Animation draws them only when the turn's outermost transaction ends, which is after `atOnce`
/// if anything else on screen changed before it in that turn, and would fade them in then.
private final class KeyTextLayer: CATextLayer {
  override func action(forKey event: String) -> (any CAAction)? { event == "contents" ? nil : super.action(forKey: event) }
}

/// The key area: keys drawn as Core Animation layers (no view per key, no SwiftUI on the touch path), key
/// previews, long-press alternatives, swipe trails, held delete and the space-bar trackpad.
final class KeyboardView: UIView {
  weak var delegate: KeyboardViewDelegate?
  private(set) var layout: KeyboardLayout
  private(set) var shift: ShiftState = .off
  /// The user tapped shift (rather than a sentence start): number keys show and type their second marks.
  private(set) var shiftManual = false
  func setShift(_ s: ShiftState, manual: Bool) {
    guard s != shift || manual != shiftManual else { return }
    (shift, shiftManual) = (s, manual)
    relabel()
  }
  var returnKey = ReturnKey(word: "return") {
    didSet {
      guard returnKey != oldValue else { return }
      relabel()
      if let k = layout.keys.first(where: { $0.action == .returnKey }) { setPressed(k, false) }
    }
  }
  /// Holding space and letting go dictates; holding and sliding still moves the cursor. The space bar carries the waveform.
  var spaceDictates = false { didSet { if spaceDictates != oldValue { rebuild() } } }
  /// Nil when only the app can record, or on iPad. Also sets VoiceOver action order.
  var dictationDefault: DictationPlace? {
    didSet { if oldValue != dictationDefault { updateDictationActions() } }
  }
  var canChooseRecorder: () -> Bool = { true }
  /// Emoji search owns the keys and cannot receive dictation.
  var micEnabled = true { didSet { if oldValue != micEnabled { updateDictationActions() } } }
  // A floating iPad keyboard also has the phone layout. Use the device, not the layout.
  var micHoldOpensHistory = UIDevice.current.userInterfaceIdiom == .pad
  /// How long space is held before letting go dictates: shorter than the cursor's own 0.45 s, which would make every
  /// dictation wait, and over three times the longest of 318 presses of space in real typing logs (104 ms).
  static let dictationHold: TimeInterval = 0.35
  /// How far a held finger may drift and still count as still: UILongPressGestureRecognizer's own allowance.
  static let holdDrift: CGFloat = 10
  private static func still(_ a: CGPoint, _ b: CGPoint) -> Bool { hypot(a.x - b.x, a.y - b.y) <= holdDrift }
  /// The debug log (#162), when it is on: every finger's landing, lift and the arbiter's verdict.
  var debugLog: KeyboardDebugLog?
  /// Numbers the fingers in the debug log.
  private var touchCount = 0

  private var keyLayers: [String: CALayer] = [:]
  private var keyElements: [KeyElement] = []
  /// SF Symbol glyphs for special keys, kept apart from the text layers (a CATextLayer redraws over contents).
  private var symbolLayers: [String: CALayer] = [:]
  private var labelLayers: [String: CATextLayer] = [:]
  /// The small "v2t" in the space bar's bottom-right corner, where Apple's keyboard names its language.
  private(set) var brandLayer: CATextLayer?
  private let preview = PreviewLayer()
  /// Over a held space bar that will dictate, and the arrows at its ends.
  let spaceHint = PreviewLayer()
  private var spaceArrows: [CALayer] = []
  private static let arrowSymbols = ["chevron.left", "chevron.right"]
  private let trail = CAShapeLayer()

  /// What the view shows for one finger: its key's balloon or pressed look, timers, long-press alternatives
  /// and the trackpad. Whether the finger taps or swipes, and in what order taps type, is the arbiter's.
  @MainActor private final class Track {
    let key: Key
    var alternatives: [String] = []
    var chosen = 0
    /// Where the finger was when they showed.
    var menuX: CGFloat = 0
    var trackpad = false
    var lastTrackX: CGFloat = 0
    /// Where a held space bar's finger was when it began to dictate on lifting; nil once it slides.
    var dictatesFrom: CGPoint?
    var releasePlace: DictationPlace?
    var movedUp = false
    var timer: Timer?
    var repeats = 0
    /// Its own key as drawn now: a page key's place shows another page's key once the finger has landed.
    var rest: Key
    /// The key it shows pressed: its own, or the one it slid onto (`TouchArbiter.acting`); nil once sliding called it off.
    var lit: Key?
    /// The page a page key left when the finger landed on it.
    var cameFrom: KeyboardPage?
    /// The debug log's number for this finger.
    var number = 0
    let began: TimeInterval
    init(key: Key, began: TimeInterval) { (self.key, self.rest, self.lit, self.began) = (key, key, key, began) }
  }
  private var tracks: [ObjectIdentifier: Track] = [:]
  /// When the last finger to type lifted (a touch's timestamp, seconds of uptime): the debug log times the frame
  /// that shows its key from here.
  private(set) var lastLift: TimeInterval?
  private var arbiter: TouchArbiter<ObjectIdentifier>
  /// The finger whose balloon is showing, so another finger lifting does not hide it.
  private var previewOwner: ObjectIdentifier?
  /// The key under the balloon, darkened while it shows, and what takes both down after the lift.
  private var balloonKey: Key?
  private var balloonTimer: Timer?
  /// How long a balloon stays after its finger lifts, as Apple's does: a quick tap is down for about 60 ms, too
  /// short to see. Measured on Apple's iOS 27.2 keyboard (KeyboardFeelUITests), presses of 30 to 250 ms.
  static let balloonHold: TimeInterval = 0.06
  /// Holds the screen's top rate while a finger types (#237).
  let frameBoost = FrameRateBoost()

  init(layout: KeyboardLayout, spaceDictates: Bool = false) {
    self.layout = layout
    self.spaceDictates = spaceDictates
    arbiter = TouchArbiter(unitWidth: layout.unitWidth)
    super.init(frame: .zero)
    isMultipleTouchEnabled = true
    trail.fillColor = nil
    trail.lineWidth = 6
    trail.lineCap = .round
    trail.lineJoin = .round
    trail.strokeColor = UIColor.systemBlue.withAlphaComponent(0.55).cgColor
    layer.addSublayer(trail)
    preview.zPosition = 10
    preview.isHidden = true
    layer.addSublayer(preview)
    spaceHint.zPosition = 10
    spaceHint.isHidden = true
    layer.addSublayer(spaceHint)
    rebuild()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func setLayout(_ l: KeyboardLayout) {
    if previewOwner == nil { hidePreview() }  // a balloon still up after its finger belongs to a key now gone
    layout = l
    arbiter.unitWidth = l.unitWidth
    if l.page != .letters { arbiter.stopSwipes(); clearTrail() }  // a finger still down from the letters page taps
    rebuild()
  }

  override func traitCollectionDidChange(_ previous: UITraitCollection?) {
    super.traitCollectionDidChange(previous)
    rebuild()
  }

  // MARK: drawing

  private func isSpecial(_ k: Key) -> Bool {
    switch k.action {
    case .character, .space: false
    default: true
    }
  }

  /// A key's resting colour: the mic key is red, with a white waveform, so it stands out (#111).
  private func keyColor(_ k: Key) -> UIColor {
    if k.action == .mic { return Palette.record }
    if k.action == .returnKey, returnKey.waits { return Palette.waiting }
    if k.action == .returnKey, returnKey.finishes, !returnPressed { return Palette.finish }
    if layout.field.isPad, k.row == 3, k.id != "numbers-0" { return .clear }  // Apple's pad draws no key behind these
    return isSpecial(k) ? Palette.specialKey : Palette.key
  }

  private func rebuild() {
    keyLayers.values.forEach { $0.removeFromSuperlayer() }
    keyLayers = [:]
    labelLayers = [:]
    symbolLayers = [:]
    glyphs = [:]
    brandLayer = nil
    spaceArrows = []
    returnPressed = false
    tracks.values.forEach { $0.dictatesFrom = nil }  // its key is gone
    atOnce { spaceHint.isHidden = true }
    let scale = window?.screen.scale ?? UIScreen.main.scale
    for k in layout.keys {
      let l = CALayer()
      l.frame = k.frame
      l.cornerRadius = layout.field.isPad ? 10 : 8.5
      l.backgroundColor = keyColor(k).resolvedColor(with: traitCollection).cgColor
      let t = KeyTextLayer()
      t.contentsScale = scale
      t.alignmentMode = .center
      t.foregroundColor = UIColor.label.resolvedColor(with: traitCollection).cgColor
      l.addSublayer(t)
      let sym = CALayer()
      sym.contentsGravity = .center
      l.addSublayer(sym)
      symbolLayers[k.id] = sym
      if k.action == .space {
        l.addSublayer(makeBrand(in: k.frame.size, scale: scale))
        if spaceDictates { spaceArrows = makeArrows(in: k.frame.size); spaceArrows.forEach(l.addSublayer) }
      }
      if let letters = Self.padLetters[k.id], layout.field.isPad { l.addSublayer(makePadLetters(letters, in: k.frame.size, scale: scale)) }
      layer.insertSublayer(l, below: trail)
      keyLayers[k.id] = l
      labelLayers[k.id] = t
    }
    keyElements = layout.keys.map { k in
      let e = KeyElement(accessibilityContainer: self)
      e.key = k
      e.accessibilityIdentifier = "key.\(k.id)"
      e.accessibilityFrameInContainerSpace = k.frame
      e.accessibilityTraits = .keyboardKey
      e.activate = { [weak self] in self?.activate(k) }
      return e
    }
    updateDictationActions()
    relabel()
  }

  private func updateDictationActions() {
    for e in keyElements where e.key?.action == .mic || (spaceDictates && e.key?.action == .space) {
      if e.key?.action == .mic {
        e.accessibilityTraits = micEnabled ? .keyboardKey : [.keyboardKey, .notEnabled]
        if !micEnabled {
          e.accessibilityCustomActions = nil
          continue
        }
      }
      if let first = dictationDefault {
        e.accessibilityCustomActions = [first, first.other].map { place in
          let name = place == .keyboard ? "Dictate in the keyboard" : "Dictate in the background"
          return UIAccessibilityCustomAction(name: name) { [weak self] _ in
            guard let self else { return false }
            delegate?.keyboardView(self, dictateIn: place)
            return true
          }
        }
      } else if e.key?.action == .space {
        e.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Dictate") { [weak self] _ in
          guard let self else { return false }
          delegate?.keyboardView(self, action: .mic)
          return true
        }]
      } else {
        e.accessibilityCustomActions = nil
      }
    }
  }

  /// Small and secondary, like the language name Apple's space bar shows; not an accessibility element (the
  /// key is still read as "space").
  private func makeBrand(in size: CGSize, scale: CGFloat) -> CATextLayer {
    let b = KeyTextLayer()
    b.contentsScale = scale
    b.string = "v2t"
    b.font = UIFont.systemFont(ofSize: 11, weight: .medium)
    b.fontSize = 11
    b.alignmentMode = .right
    b.foregroundColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection).cgColor
    b.frame = CGRect(x: 0, y: size.height - 18, width: size.width - 9, height: 14)
    brandLayer = b
    return b
  }

  /// Arrows at the ends of the space bar, shown while a hold can slide the cursor.
  private func makeArrows(in size: CGSize) -> [CALayer] {
    Self.arrowSymbols.indices.map { i in
      let a = CALayer()
      a.contentsGravity = .center
      a.frame = CGRect(x: i == 0 ? 6 : size.width - 30, y: 0, width: 24, height: size.height)
      a.isHidden = true
      return a
    }
  }

  private static let padLetters = ["numbers-2": "ABC", "numbers-3": "DEF", "numbers-4": "GHI", "numbers-5": "JKL",
                                   "numbers-6": "MNO", "numbers-7": "PQRS", "numbers-8": "TUV", "numbers-9": "WXYZ"]

  /// A pad digit's letters, under it, or beside it in landscape, where the key is too low for both.
  private func makePadLetters(_ letters: String, in size: CGSize, scale: CGFloat) -> CATextLayer {
    let t = KeyTextLayer()
    t.contentsScale = scale
    t.string = NSAttributedString(string: letters, attributes: [.font: UIFont.systemFont(ofSize: 10, weight: .semibold), .kern: 2,
                                                                .foregroundColor: UIColor.label.resolvedColor(with: traitCollection)])
    t.alignmentMode = padIsLow ? .left : .center
    t.frame = padIsLow ? CGRect(x: size.width / 2 + 14, y: (size.height - 12) / 2, width: size.width / 2 - 14, height: 13)
      : CGRect(x: 1, y: size.height - 17, width: size.width, height: 13)
    return t
  }

  private var padIsLow: Bool { layout.metrics.keyHeight < 40 }

  override var accessibilityElements: [Any]? { get { keyElements } set {} }

  /// VoiceOver's double tap (and UI tests' accessibility activation) on a key.
  private func activate(_ k: Key) {
    lastLift = nil  // no finger: the edit's lift to frame is not timed, rather than timed from an earlier tap
    switch k.action {
    case .character: delegate?.keyboardView(self, typed: k.output(shift: shift, manual: shiftManual)!, at: k.center, landed: nil)
    case .delete: delegate?.keyboardViewDelete(self, wholeWord: false)
    default: delegate?.keyboardView(self, action: k.action)
    }
  }

  private func relabel() { atOnce(drawLabels) }

  private func drawLabels() {
    for k in layout.keys {
      guard let t = labelLayers[k.id] else { continue }
      let (text, size) = label(for: k)
      if let symbol = symbol(for: k), let sym = symbolLayers[k.id] {
        t.string = nil
        if k.action == .space, tracks.values.contains(where: { $0.dictatesFrom != nil }) { continue }  // red just now
        sym.show(glyph(symbol, size: size, color: ink(k)))
        // Apple's arrows, tick and glass sit a little above the middle of the key; its return arrow does not
        sym.frame = CGRect(x: 0, y: k.action == .returnKey && symbol != ReturnKey.newline ? -1.7 : 0, width: k.frame.width, height: k.frame.height)
        if let e = keyElements.first(where: { $0.key?.id == k.id }) {
          e.accessibilityLabel = spoken(k)
          if k.action == .returnKey { e.accessibilityTraits = returnKey.waits ? [.keyboardKey, .notEnabled] : .keyboardKey }
        }
        if k.action == .shift {
          keyLayers[k.id]?.backgroundColor = (shift == .off ? Palette.specialKey : Palette.key).resolvedColor(with: traitCollection).cgColor
        }
        continue
      }
      symbolLayers[k.id]?.contents = nil
      t.string = text
      t.font = UIFont.systemFont(ofSize: size, weight: k.isCharacter ? .regular : .regular)
      t.fontSize = size
      let h = size * 1.25
      let up: CGFloat = layout.field.isPad ? (padIsLow ? 0 : 5) : k.isCharacter && layout.page == .letters && shift == .off ? 1.3 : 0
      t.frame = CGRect(x: 0, y: (k.frame.height - h) / 2 - up, width: k.frame.width, height: h)
      if let e = keyElements.first(where: { $0.key?.id == k.id }) { e.accessibilityLabel = spoken(k) }
      if k.action == .shift {
        keyLayers[k.id]?.backgroundColor = (shift == .off ? Palette.specialKey : Palette.key).resolvedColor(with: traitCollection).cgColor
      }
    }
  }

  private func spoken(_ k: Key) -> String {
    switch k.action {
    case .character: k.output(shift: shift, manual: shiftManual)!
    case .shift: shift == .locked ? "caps lock" : "shift"
    case .delete: "delete"
    case .space: "space"
    case .returnKey: returnKey.word
    case .mic: "dictate"
    case .emoji: "emoji"
    case .nextKeyboard: "next keyboard"
    case .dismiss: "hide keyboard"
    case .tab: "tab"
    case .capsLock: shift == .locked ? "caps lock on" : "caps lock"
    case .page(let p): p == .letters ? "letters" : (p == .numbers ? "numbers" : "symbols")
    }
  }

  /// Special keys draw SF Symbols, as Apple's do.
  private func symbol(for k: Key) -> String? {
    switch k.action {
    case .shift: shift == .locked ? "capslock.fill" : (shift == .on ? "shift.fill" : "shift")
    case .delete: "delete.left"
    case .returnKey: returnKey.symbol
    case .mic: V2TMark.name
    case .space where spaceDictates:
      // Keep the compact mark beside a mic key or on a shorter space bar shared with address keys.
      keyLayers["mic"] == nil && (layout.page != .letters || layout.field == .standard) ? V2TMark.wideName : V2TMark.name
    case .emoji: "face.smiling"
    case .nextKeyboard: "globe"
    case .dismiss: "keyboard.chevron.compact.down"
    case .tab: "arrow.right.to.line"
    case .capsLock: shift == .locked ? "capslock.fill" : "capslock"
    default: nil
    }
  }

  /// Special keys' glyphs, rasterised once per symbol, size and colour: relabel runs whenever shift changes (at
  /// least twice a sentence), inside the key's own frame, and drawing every special key's symbol again each time
  /// took that frame's time for nothing. Cleared with the layers in `rebuild` (a new layout, light or dark).
  private var glyphs: [String: UIImage] = [:]

  private func ink(_ k: Key) -> UIColor {
    switch k.action {
    case .mic: .white
    case .space: .secondaryLabel
    case .returnKey where returnKey.waits: .label.withAlphaComponent(0.1)
    case .returnKey where returnKey.finishes && !returnPressed: .white
    default: .label
    }
  }

  private func glyph(_ symbol: String, size: CGFloat, color: UIColor) -> UIImage {
    let color = color.resolvedColor(with: traitCollection)
    let key = "\(symbol) \(size) \(color.description)"
    if let img = glyphs[key] { return img }
    let img = switch symbol {
    case V2TMark.name, V2TMark.wideName: V2TMark.glyph(height: size, color: color, wide: symbol == V2TMark.wideName)
    default: Self.render(symbol, size: size, color: color)
    }
    glyphs[key] = img
    return img
  }

  static func render(_ name: String, size: CGFloat, color: UIColor) -> UIImage {
    let cfg = UIImage.SymbolConfiguration(pointSize: size, weight: .regular)
    let symbol = (UIImage(systemName: name, withConfiguration: cfg) ?? UIImage()).withTintColor(color, renderingMode: .alwaysOriginal)
    // rasterised: a symbol image has no CGImage of its own for a layer to show
    return UIGraphicsImageRenderer(size: symbol.size).image { _ in symbol.draw(at: .zero) }
  }

  /// What a key shows, and its size: on the iPhone Apple's, measured on its iOS 27.2 keyboard (small letters are larger
  /// than capitals).
  private func label(for k: Key) -> (String, CGFloat) {
    switch k.action {
    case .character(let c) where c.count > 1: return (c, 17)  // a domain
    case .character: return (k.output(shift: shift, manual: shiftManual)!, layout.form.isPad ? (layout.metrics.keyHeight > 60 ? 28 : 24) : (layout.page == .letters && shift == .off ? 25 : 22))
    case .shift: return (shift == .locked ? "⇪" : "⇧", layout.form.isPad ? 22 : 19)
    case .delete: return ("⌫", layout.form.isPad ? 22 : layout.field.isPad ? 23 : 19)
    case .space: return ("", 16)  // Apple's space bar carries no label
    case .returnKey: return (returnKey.word, layout.form.isPad ? 20 : 19)
    case .mic: return ("🎙", 20)
    case .emoji: return ("☺", 19)
    case .nextKeyboard: return ("🌐", 19)
    case .dismiss: return ("⌨", 19)
    case .tab: return ("⇥", 20)
    case .capsLock: return ("⇪", 20)
    case .page: return (k.label, 18)
    }
  }

  /// A finger is on the return key: Apple's blue one is a plain key meanwhile, and one that waits does not change.
  private var returnPressed = false

  private func setPressed(_ k: Key, _ on: Bool) {
    if k.action == .returnKey { returnPressed = on }
    guard let l = keyLayers[k.id] else { return }
    let coloured = k.action == .returnKey && (returnKey.finishes || returnKey.waits)
    let pressed = k.action == .mic ? Palette.recordPressed : coloured ? keyColor(k) : Palette.pressed
    atOnce {
      l.backgroundColor = (on ? pressed : keyColor(k)).resolvedColor(with: traitCollection).cgColor
      if coloured, let symbol = symbol(for: k) { symbolLayers[k.id]?.show(glyph(symbol, size: label(for: k).1, color: ink(k))) }
    }
  }

  // MARK: touches

  /// Touches whose start reached this view, until the debug log's watcher (StrayTouchLog) asks about them.
  private var started = Set<ObjectIdentifier>()

  /// Whether this view got the touch's start, forgetting it: a touch on the keys that it never got was lost.
  func took(_ touch: UITouch) -> Bool { started.remove(ObjectIdentifier(touch)) != nil }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    frameBoost.touch()
    if started.count > 32 { started.removeAll() }  // a touch the debug log's watcher never asked about
    for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
      let id = ObjectIdentifier(touch)
      let log = debugLog.flatMap { $0.isOn ? $0 : nil }
      if log != nil { started.insert(id) }  // arrival counts even if there is no key at this point
      let p = touch.location(in: self)
      guard let key = layout.key(at: p) else { continue }
      if !micEnabled && key.action == .mic { continue }
      tracks.values.forEach(slide)  // another finger is typing: letting go of space no longer dictates
      let track = Track(key: key, began: touch.timestamp)
      tracks[id] = track
      arbiter.began(id, key: key, at: p, time: touch.timestamp, canSwipe: canSwipe(key))
      if let log {
        touchCount += 1
        track.number = touchCount
        log.log("down", [.init("n", .i(touchCount)), .init("key", .s(key.id)), .init("p", .pt(p)), .init("fingers", .i(tracks.count))],
                at: touch.timestamp)
      }
      delegate?.keyboardViewKeyDown(self)
      switch key.action {
      case .character:
        press(track, id)
      case .delete:
        setPressed(key, true)
        delegate?.keyboardViewDelete(self, wholeWord: false)
        track.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self, weak track] _ in
          MainActor.assumeIsolated { if let self, let track { self.startDeleteRepeat(track) } }
        }
      case .space:
        setPressed(key, true)
        track.timer = Timer.scheduledTimer(withTimeInterval: spaceDictates ? Self.dictationHold : 0.45, repeats: false) { [weak self, weak track] _ in
          MainActor.assumeIsolated {
            guard let self, let track, self.arbiter.hold(id, types: false) else { return }
            let path = self.arbiter.points(of: id), now = path.last ?? p
            track.trackpad = true
            track.lastTrackX = now.x
            self.setTrackpad(true)
            // a finger already sliding, or one of several, only moves the cursor
            if self.spaceDictates, self.tracks.count == 1, path.allSatisfy({ Self.still($0, p) }) {
              track.dictatesFrom = now
              track.releasePlace = self.offeredPlace
              self.delegate?.keyboardViewSpaceWillDictate(self)
            }
            self.showSpaceHold(track)
          }
        }
      case .mic:
        setPressed(key, true)
        track.timer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self, self.arbiter.hold(id, types: false) else { return }
            if self.micHoldOpensHistory {
              self.delegate?.keyboardViewHeldMic(self)
              return
            }
            guard let track = self.tracks[id], self.tracks.count == 1 else { return }
            track.releasePlace = self.offeredPlace
            track.dictatesFrom = self.arbiter.points(of: id).last ?? p
            self.delegate?.keyboardViewSpaceWillDictate(self)
            self.showChoices(track)
          }
        }
      case .page:
        // at once, as Apple's: the finger may slide on to a mark and type it
        let typed = arbiter.turnPage(id, time: touch.timestamp)
        if let log { logTypedEarly(typed, by: track, id, to: log, at: touch.timestamp) }
        apply(typed)
        track.cameFrom = layout.page
        delegate?.keyboardView(self, action: key.action)
        track.rest = layout.key(at: p) ?? key
        track.lit = track.rest
        setPressed(track.rest, true)
      default:
        setPressed(key, true)
      }
    }
  }

  /// The key a finger is over: its own until it leaves the place it landed, whatever page shows there now; nil above
  /// the keys, where letting go types nothing.
  private func key(under p: CGPoint, for track: Track) -> Key? {
    guard p.y >= 0, let key = layout.key(at: p) else { return nil }
    return key.id == track.rest.id || track.key.frame.contains(p) ? track.key : key
  }

  /// A finger that landed on a key that types nothing slid: shows the key that would act if it lifted here.
  private func follow(_ track: Track, _ id: ObjectIdentifier, to p: CGPoint) {
    let acting = TouchArbiter<ObjectIdentifier>.acting(track.key, liftedOver: key(under: p, for: track))
    let now = acting?.id == track.key.id ? track.rest : acting
    guard now?.id != track.lit?.id else { return }
    track.timer?.invalidate()  // the mic's hold
    if previewOwner == id { hidePreview() } else if let lit = track.lit { setPressed(lit, false) }
    track.lit = now
    guard let now else { return }
    guard now.isCharacter, balloons else { return setPressed(now, true) }
    let text = track.key.action == .shift && shift == .off ? now.output(shift: .on)! : label(for: now).0
    showPreview(now, text: text, for: id)
  }

  /// The iPhone's letters show in a balloon; the iPad's keys and the number pad's darken instead, as Apple's do.
  private var balloons: Bool { !layout.form.isPad && !layout.field.isPad }

  private func canSwipe(_ key: Key) -> Bool { key.startsSwipe && layout.page == .letters }

  /// A character key's balloon (the iPhone) or darkened key (Apple's iPad keyboard), and its long-press timer.
  private func press(_ track: Track, _ id: ObjectIdentifier) {
    let key = track.key
    if balloons { showPreview(key, text: label(for: key).0, for: id) } else { setPressed(key, true) }
    guard key.longPress(shift: shift, manual: shiftManual).count > 1 else { return }
    track.timer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self, weak track] _ in
      MainActor.assumeIsolated {
        guard let self, let track, self.arbiter.hold(id, types: true) else { return }
        self.showAlternatives(track, for: id)
      }
    }
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    frameBoost.touch()
    for touch in touches {
      let id = ObjectIdentifier(touch)
      guard let track = tracks[id] else { continue }
      let p = touch.location(in: self)
      let samples = (event?.coalescedTouches(for: touch) ?? [touch]).map { ($0.location(in: self), $0.timestamp) }
      apply(arbiter.moved(id, samples))
      if track.dictatesFrom != nil {
        for (point, _) in samples { updateHold(track, at: point) }
        if track.dictatesFrom != nil { continue }
      }
      if track.trackpad {
        let step: CGFloat = 9
        let dx = p.x - track.lastTrackX
        if abs(dx) >= step {
          let n = Int(dx / step)
          delegate?.keyboardView(self, moveCursor: n)
          track.lastTrackX += CGFloat(n) * step
        }
        continue
      }
      if !track.alternatives.isEmpty {
        updateAlternativeChoice(track, x: p.x, for: id)
        continue
      }
      switch arbiter.mode(of: id) {
      case .swiping?: drawTrail(arbiter.points(of: id))
      case .press? where track.key.action != .delete: follow(track, id, to: p)
      default: break
      }
    }
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    for touch in touches { finish(touch, cancelled: false) }
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    for touch in touches { finish(touch, cancelled: true) }
  }

  private func finish(_ touch: UITouch, cancelled: Bool) {
    frameBoost.touch()  // the lift's own edit (a slow tap, a long-press alternative) draws at the fast rate too
    let id = ObjectIdentifier(touch)
    guard let track = tracks.removeValue(forKey: id) else { return }
    if track.dictatesFrom != nil {
      if !cancelled { updateHold(track, at: touch.location(in: self)) }
      atOnce { spaceHint.isHidden = true }
    }
    release(track, id)
    let logging = debugLog?.isOn == true && track.number > 0
    let mode = logging ? arbiter.mode(of: id) : nil, path = logging ? arbiter.points(of: id) : []
    if cancelled {
      if arbiter.mode(of: id) == .swiping { clearTrail() }
      arbiter.cancelled(id)
      if track.trackpad { setTrackpad(false) }
      if let page = track.cameFrom, layout.page != page { delegate?.keyboardView(self, action: .page(page)) }
      if logging { logLift(track, touch, verdict: "cancelled", path: path) }
      return
    }
    // older fingers still down type first (rollover), then this one
    let p = touch.location(in: self)
    let events = arbiter.ended(id, at: p, over: key(under: p, for: track), time: touch.timestamp)
    lastLift = touch.timestamp
    if logging { logLift(track, touch, mode: mode, path: path, events: events, id: id) }
    apply(events, lifted: (id, track))
    if track.trackpad || track.dictatesFrom != nil {
      if track.trackpad { setTrackpad(false) }
      if let action = holdAction(track, touch) {
        if action == .mic, let place = track.releasePlace {
          delegate?.keyboardView(self, dictateIn: track.movedUp ? place.other : place)
        } else {
          delegate?.keyboardView(self, action: action)
        }
      }
      return
    }
    if !track.alternatives.isEmpty {
      // older fingers typed just above may have used up an automatic capital. A letter key's menu is the same
      // letters in either case ("ß" shows as "SS"), so re-read it at today's shift; other keys' shifted menus
      // hold other marks, so the one chosen stays
      let now = track.key.longPress(shift: shift, manual: shiftManual)
      let pick = track.key.startsSwipe && now.count == track.alternatives.count ? now[track.chosen] : track.alternatives[track.chosen]
      delegate?.keyboardView(self, typed: pick, at: nil, landed: nil)
    }
  }

  /// A cancelled choice or a cursor slide does nothing. A space tap whose lift reached the main
  /// thread after the hold timer fired is still a space.
  private func holdAction(_ track: Track, _ touch: UITouch) -> KeyAction? {
    guard track.dictatesFrom != nil else { return nil }
    return track.trackpad && touch.timestamp - track.began < Self.dictationHold ? .space : .mic
  }

  /// The debug log's line for a finger lifting: where it landed and lifted, its path and how long it was down,
  /// and what the arbiter made of it. Fingers it typed early first get a "rollover" line each.
  private func logLift(_ track: Track, _ touch: UITouch, mode: TouchArbiter<ObjectIdentifier>.Mode? = nil, verdict: String? = nil,
                       path: [CGPoint], events: [TouchArbiter<ObjectIdentifier>.Event] = [], id: ObjectIdentifier? = nil) {
    guard let log = debugLog else { return }
    logTypedEarly(events, by: track, id, to: log, at: touch.timestamp)
    let p = touch.location(in: self)
    let v: String = verdict ?? {
      switch mode {
      case .tap?: "tap"
      case .press?:
        switch events.last {  // its own event comes after those of the older fingers
        case .tapped(let key, _, let other)? where other == id: key.id == track.key.id ? "tap" : "slide"
        default: track.lit == nil ? "off" : "tap"  // a page key acted when the finger landed
        }
      case .swiping?: "swipe"
      case .held?:
        switch holdAction(track, touch) {
        case .mic?: "dictate"
        case .some: "tap"
        case nil: track.trackpad ? "trackpad" : "accent"
        }
      case .spent?: "rolled"  // already typed by an older finger's rollover, or a swipe dropped by a page change
      case nil: "unknown"
      }
    }()
    let start = path.first ?? p
    log.log("up", [.init("n", .i(track.number)), .init("key", .s(track.key.id)), .init("liftKey", .s(layout.key(at: p)?.id ?? "")),
                   .init("p", .pt(p)), .init("ms", .d((touch.timestamp - track.began) * 1000)),
                   .init("travel", .d(Double(hypot(p.x - start.x, p.y - start.y)))), .init("verdict", .s(v)),
                   .init("path", .list(KeyboardDebugLog.sample(path + [p], limit: 24).map { .pt($0) }))], at: touch.timestamp)
  }

  /// The debug log's "rollover" line for each finger typed while still down: a newer one lifted, or landed on a page key.
  private func logTypedEarly(_ events: [TouchArbiter<ObjectIdentifier>.Event], by track: Track, _ id: ObjectIdentifier?, to log: KeyboardDebugLog,
                             at time: TimeInterval) {
    for case .tapped(let key, let at, let other) in events where other != id {
      log.log("rollover", [.init("n", .i(tracks[other]?.number ?? 0)), .init("key", .s(key.id)), .init("p", .pt(at)),
                           .init("by", .i(track.number))], at: time)
    }
  }

  /// Takes down a finger's balloon, pressed look and timer.
  private func release(_ track: Track, _ id: ObjectIdentifier) {
    track.timer?.invalidate()
    track.timer = nil
    if previewOwner == id {
      // a finger still holding an accent menu gets it back (#145)
      if let other = tracks.first(where: { $0.key != id && !$0.value.alternatives.isEmpty }) {
        showMenu(other.value, for: other.key)
      } else if track.alternatives.isEmpty {
        hidePreviewSoon()
      } else {
        hidePreview()
      }
    }
    if let lit = track.lit, balloonKey?.id != lit.id { setPressed(lit, false) }  // else with its balloon
  }

  private func apply(_ events: [TouchArbiter<ObjectIdentifier>.Event], lifted: (id: ObjectIdentifier, track: Track)? = nil) {
    for e in events {
      switch e {
      case .tapped(let key, let at, let id):
        // a finger typed by rollover is still down: it shows nothing more
        if let track = tracks[id] { release(track, id) }
        let landed = lifted?.id == id ? lifted?.track : nil
        // slid from shift to a letter: its capital
        if key.isCharacter, landed?.key.action == .shift, shift == .off { delegate?.keyboardView(self, action: .shift) }
        switch key.action {
        case .page: break  // acted when the finger landed
        case .character:
          let finger = landed ?? tracks[id]
          delegate?.keyboardView(self, typed: key.output(shift: shift, manual: shiftManual)!, at: at,
                                 landed: finger?.key.id == key.id ? finger?.began : nil)
        case .delete: break
        default: delegate?.keyboardView(self, action: key.action)
        }
        // slid from 123 to a mark: back to the letters
        if let page = landed?.cameFrom, key.id != landed?.key.id, layout.page != page { delegate?.keyboardView(self, action: .page(page)) }
      case .swipeStarted(let id):
        if let track = tracks[id] { track.timer?.invalidate(); track.timer = nil }
        if let log = debugLog, log.isOn, let n = tracks[id]?.number, n > 0 { log.log("swipe-start", [.init("n", .i(n))]) }
        if previewOwner == id { hidePreview() }
      case .swiped(let trace, let id):
        clearTrail()
        let gesture = lifted?.id == id ? lifted!.track.number : (tracks[id]?.number ?? 0)
        delegate?.keyboardView(self, swiped: trace, gesture: gesture)
      }
    }
  }

  // MARK: held delete

  private func startDeleteRepeat(_ track: Track) {
    track.timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self, weak track] _ in
      MainActor.assumeIsolated {
        guard let self, let track else { return }  // finish() invalidates the timer when the finger lifts
        self.frameBoost.touch()  // a held, still finger: each deletion keeps the fast rate
        track.repeats += 1
        // after a dozen characters, Apple's delete speeds up to whole words
        if track.repeats > 12 {
          if track.repeats % 2 == 0 { self.delegate?.keyboardViewDelete(self, wholeWord: true) }
        } else {
          self.delegate?.keyboardViewDelete(self, wholeWord: false)
        }
      }
    }
  }

  // MARK: previews and alternatives

  /// Where a balloon may be drawn: this view and the bar above it. The system cuts off whatever a keyboard
  /// extension draws outside its own view, so Apple's balloon over the top row has room this one has not.
  private var reach: CGRect { CGRect(x: 0, y: -frame.minY, width: bounds.width, height: frame.minY + bounds.height) }

  private func showPreview(_ key: Key, text: String, for id: ObjectIdentifier) {
    atOnce {
      claimPreview(key, for: id)
      preview.show(text: text, over: key.frame, in: reach, traits: traitCollection)
    }
  }

  /// Gives the one balloon to finger `id`'s key, from whichever key had it.
  private func claimPreview(_ key: Key, for id: ObjectIdentifier) {
    hidePreview()
    previewOwner = id
    guard balloons else { return }  // pressed keys that darken do so by themselves
    balloonKey = key
    keyLayers[key.id]?.backgroundColor = Palette.underBalloon.resolvedColor(with: traitCollection).cgColor
  }

  /// The finger lifted: its balloon goes a moment later, or at once when another letter is pressed.
  private func hidePreviewSoon() {
    previewOwner = nil
    balloonTimer = Timer.scheduledTimer(withTimeInterval: Self.balloonHold, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.hidePreview() }
    }
  }

  private func hidePreview() {
    balloonTimer?.invalidate()
    balloonTimer = nil
    previewOwner = nil
    if let key = balloonKey { setPressed(key, false) }
    balloonKey = nil
    atOnce { preview.isHidden = true }
  }

  private func showAlternatives(_ track: Track, for id: ObjectIdentifier) {
    guard case .character = track.key.action else { return }
    track.alternatives = track.key.longPress(shift: shift, manual: shiftManual)
    track.chosen = track.key.menuStart
    track.menuX = arbiter.points(of: id).last?.x ?? track.key.center.x
    showMenu(track, for: id)
  }

  /// A held key's row of accents, with the one under the finger marked.
  private func showMenu(_ track: Track, for id: ObjectIdentifier) {
    atOnce {
      if previewOwner != id { claimPreview(track.key, for: id) }
      preview.showAlternatives(track.alternatives, chosen: track.chosen, start: track.key.menuStart, over: track.key.frame, in: reach, traits: traitCollection)
    }
  }

  private func updateAlternativeChoice(_ track: Track, x: CGFloat, for id: ObjectIdentifier) {
    // another finger's balloon or menu may have taken the overlay over meanwhile: draw this menu back
    // first, so the choice is read from its own cells (#145)
    if previewOwner != id { showMenu(track, for: id) }
    // domains are narrower than their key: the choice moves with the finger, from wherever on the key it was held
    let x = track.key.menu.isEmpty ? x : preview.alternativeCenter(track.key.menuStart) + x - track.menuX
    let i = preview.alternativeIndex(at: x, count: track.alternatives.count)
    guard i != track.chosen else { return }
    track.chosen = i
    showMenu(track, for: id)
  }

  // MARK: trails and trackpad

  private func drawTrail(_ pts: [CGPoint]) {
    let path = UIBezierPath()
    path.move(to: pts[0])
    for p in pts.dropFirst() { path.addLine(to: p) }
    atOnce { trail.path = path.cgPath }
  }

  private func clearTrail() { atOnce { trail.path = nil } }

  /// The keys go blank while space is a trackpad.
  private func setTrackpad(_ on: Bool) {
    atOnce {
      for t in labelLayers.values { t.opacity = on ? 0 : 1 }
      for t in symbolLayers.values { t.opacity = on ? 0 : 1 }
      brandLayer?.opacity = on ? 0 : 1
      if !on {
        spaceHint.isHidden = true
        spaceArrows.forEach { $0.isHidden = true }
        if spaceDictates { drawLabels() }  // the space bar's own waveform again
      }
    }
  }

  /// A held space bar that dictates: red with the waveform, as the mic key, under the words for it, until it slides.
  private func showSpaceHold(_ track: Track) {
    guard spaceDictates, let key = keyLayers[track.key.id] else { return }
    let dictates = track.dictatesFrom != nil
    let ink = dictates ? UIColor.white : .label
    atOnce {
      key.backgroundColor = (dictates ? Palette.record : Palette.pressed).resolvedColor(with: traitCollection).cgColor
      for (arrow, name) in zip(spaceArrows, Self.arrowSymbols) {
        arrow.show(glyph(name, size: 15, color: ink))
        arrow.isHidden = false
      }
      if let mark = symbolLayers[track.key.id] {
        mark.show(glyph(V2TMark.name, size: 20, color: .white))
        mark.opacity = dictates ? 1 : 0
      }
      spaceHint.isHidden = !dictates
      if dictates { showChoices(track) }
    }
  }

  private var offeredPlace: DictationPlace? {
    guard let dictationDefault, canChooseRecorder() else { return nil }
    return dictationDefault
  }

  /// Use the same drift allowance as the cursor. A sideways slide wins ties and is irreversible;
  /// coming back down from the upper choice restores the lower one.
  private func updateHold(_ track: Track, at point: CGPoint) {
    guard let from = track.dictatesFrom else { return }
    let up = from.y - point.y
    let outside = !Self.still(point, from)
    if outside, track.releasePlace == nil || up <= abs(point.x - from.x) {
      return slide(track)
    }
    guard outside != track.movedUp else { return }
    track.movedUp = outside
    showChoices(track)
  }

  private func showChoices(_ track: Track) {
    atOnce {
      if let place = track.releasePlace {
        spaceHint.showRecorders(first: place, movedUp: track.movedUp, over: track.key.frame, in: reach, traits: traitCollection)
      } else {
        spaceHint.show(words: "Let go to dictate", over: track.key.frame, in: reach, traits: traitCollection)
      }
    }
  }

  /// Another finger or a sideways slide cancels the choice. Only space moves the cursor.
  private func slide(_ track: Track) {
    guard track.dictatesFrom != nil else { return }
    track.dictatesFrom = nil
    if track.trackpad { showSpaceHold(track) } else { atOnce { spaceHint.isHidden = true } }
  }
}

enum Palette {
  // Apple's iOS 27 keyboard, sampled from Simulator screenshots: keys white in light mode and rgb(68-70) in dark
  // mode, pressed keys rgb(197, 198, 204) in light mode.
  static let key = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.27, alpha: 1) : .white }
  static let specialKey = key
  static let pressed = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.42, alpha: 1) : UIColor(red: 197 / 255, green: 198 / 255, blue: 204 / 255, alpha: 1) }
  /// A letter key under its balloon: Apple's, sampled from a recording of both keyboards (sim_kb_feel.py).
  static let underBalloon = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.405, alpha: 1) : UIColor(white: 0.89, alpha: 1) }
  /// A return key that finishes the field, and one that waits for the field to have text: Apple's, sampled from its
  /// iOS 27.2 keyboard. `systemBlue` is another blue there.
  static let finish = UIColor(red: 0, green: 122 / 255, blue: 1, alpha: 1)
  static let waiting = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.4) : UIColor(white: 0, alpha: 0.145) }
  /// The mic key's red, Apple's record red, and a darker red while it is pressed.
  static let record = UIColor.systemRed
  static let recordPressed = UIColor { UIColor.systemRed.resolvedColor(with: $0).withAlphaComponent(0.7) }
  /// What the system's keyboard glass looks like behind the keys over a plain page (sampled: rgb(224, 226, 232)
  /// light, rgb(32-34) dark), for off-screen renders only. On screen the keyboard draws no background of its
  /// own, so the glass shows through as it does behind Apple's keys.
  static let background = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(red: 224 / 255, green: 226 / 255, blue: 232 / 255, alpha: 1) }
}

private extension CALayer {
  func show(_ img: UIImage) {
    contents = img.cgImage
    contentsScale = img.scale
  }
}

/// The balloon above a pressed key, and the row of long-press alternatives.
final class PreviewLayer: CALayer {
  private let text = KeyTextLayer()
  private var cells: [CATextLayer] = []
  /// Behind the choice under the finger.
  private let mark = CALayer()
  private var cellWidth: CGFloat = 0
  private var originX: CGFloat = 0

  override init() {
    super.init()
    cornerRadius = 14
    shadowColor = UIColor.black.cgColor
    shadowOpacity = 0.12
    shadowRadius = 9
    shadowOffset = CGSize(width: 0, height: 3)
    text.alignmentMode = .center
    mark.cornerRadius = 8
    addSublayer(text)
    addSublayer(mark)
  }
  override init(layer: Any) { super.init(layer: layer) }
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func show(text s: String, over key: CGRect, in reach: CGRect, traits: UITraitCollection) {
    cells.forEach { $0.removeFromSuperlayer() }
    cells = []
    // Apple's size and gap, measured on its iOS 27.2 keyboard; shorter where the top row has less room
    let w = key.width + 24, bottom = key.minY - 3, h = min(66, bottom - reach.minY)
    var x = key.midX - w / 2
    x = max(reach.minX + 1, min(reach.maxX - w - 1, x))
    frame = CGRect(x: x, y: bottom - h, width: w, height: h)
    shadowPath = UIBezierPath(roundedRect: self.bounds, cornerRadius: cornerRadius).cgPath
    backgroundColor = Palette.key.resolvedColor(with: traits).cgColor
    text.contentsScale = UIScreen.main.scale
    text.string = s
    let size: CGFloat = s.count > 1 ? 22 : 35, line = ceil(size * 1.3)
    text.font = UIFont.systemFont(ofSize: size)  // a text layer's own default is Helvetica
    text.fontSize = size
    text.foregroundColor = UIColor.label.resolvedColor(with: traits).cgColor
    text.frame = CGRect(x: 0, y: (h - line) * 0.6, width: w, height: line)
    text.isHidden = false
    mark.isHidden = true
    isHidden = false
  }

  /// The single-recorder hint stays on screen even over a mic key near the edge.
  func show(words: String, over key: CGRect, in reach: CGRect, traits: UITraitCollection) {
    cells.forEach { $0.removeFromSuperlayer() }
    cells = []
    mark.isHidden = true
    text.isHidden = false
    let font = UIFont.systemFont(ofSize: 17, weight: .semibold)
    let w = ceil((words as NSString).size(withAttributes: [.font: font]).width) + 32, h: CGFloat = 44
    let x = max(6, min(reach.maxX - w - 6, key.midX - w / 2))
    frame = CGRect(x: x, y: key.minY - h - 10, width: w, height: h)
    shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: cornerRadius).cgPath
    backgroundColor = Palette.key.resolvedColor(with: traits).cgColor
    text.contentsScale = UIScreen.main.scale
    text.string = words
    text.font = font
    text.fontSize = 17
    text.foregroundColor = UIColor.label.resolvedColor(with: traits).cgColor
    text.frame = CGRect(x: 0, y: (h - 21) / 2, width: w, height: 21)
    isHidden = false
  }

  /// The two 40 pt choices use the same mark as a held accent, one key clear of the thumb.
  func showRecorders(first: DictationPlace, movedUp: Bool, over key: CGRect, in reach: CGRect, traits: UITraitCollection) {
    let width: CGFloat = 226, height: CGFloat = 88
    let x = max(6, min(reach.maxX - width - 6, key.midX - width / 2))
    frame = CGRect(x: x, y: max(reach.minY, key.minY - key.height - height), width: width, height: height)
    shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: cornerRadius).cgPath
    backgroundColor = Palette.key.resolvedColor(with: traits).cgColor
    text.isHidden = true
    mark.backgroundColor = UIColor.systemFill.resolvedColor(with: traits).cgColor
    mark.frame = CGRect(x: 4, y: movedUp ? 4 : 44, width: width - 8, height: 40)
    mark.isHidden = false
    cells.forEach { $0.removeFromSuperlayer() }
    cells = []
    func label(_ value: String, x: CGFloat, y: CGFloat, w: CGFloat, alignment: CATextLayerAlignmentMode = .left) {
      let c = KeyTextLayer()
      c.contentsScale = UIScreen.main.scale
      c.alignmentMode = alignment
      c.string = value
      c.fontSize = alignment == .right ? 14 : 16
      c.font = UIFont.systemFont(ofSize: c.fontSize)
      c.foregroundColor = UIColor.label.resolvedColor(with: traits).cgColor
      c.frame = CGRect(x: x, y: y - ceil(c.fontSize * 0.6), width: w, height: 22)
      addSublayer(c)
      cells.append(c)
    }
    label("✓", x: 10, y: mark.frame.midY, w: 22, alignment: .center)
    label(first.other.rawValue, x: 36, y: 24, w: 102)
    label(first.rawValue, x: 36, y: 64, w: 102)
    label(movedUp ? "Let go" : "↑ Slide up", x: 136, y: 24, w: 74, alignment: .right)
    if !movedUp { label("Let go", x: 136, y: 64, w: 74, alignment: .right) }
    isHidden = false
  }

  /// `start`: the choice that sits over the key, where the finger is.
  func showAlternatives(_ alts: [String], chosen: Int, start: Int, over key: CGRect, in reach: CGRect, traits: UITraitCollection) {
    text.isHidden = true
    cells.forEach { $0.removeFromSuperlayer() }
    cells = []
    let words = alts.contains { $0.count > 2 }  // domains; "SS" is a letter's capital
    cellWidth = words ? min(52, (reach.width - 10) / CGFloat(alts.count)) : max(32, key.width)
    let w = cellWidth * CGFloat(alts.count) + 8, h: CGFloat = 50
    var x = words ? key.midX - (CGFloat(start) + 0.5) * cellWidth - 4 : key.minX - 4
    x = max(reach.minX + 1, min(reach.maxX - w - 1, x))
    originX = x + 4
    frame = CGRect(x: x, y: max(reach.minY, key.minY - h - 4), width: w, height: h)
    shadowPath = UIBezierPath(roundedRect: self.bounds, cornerRadius: cornerRadius).cgPath
    backgroundColor = Palette.key.resolvedColor(with: traits).cgColor
    mark.backgroundColor = UIColor.systemFill.resolvedColor(with: traits).cgColor
    mark.frame = CGRect(x: 4 + CGFloat(chosen) * cellWidth, y: 5, width: cellWidth, height: h - 10)
    mark.isHidden = false
    for (i, a) in alts.enumerated() {
      let c = KeyTextLayer()
      c.contentsScale = UIScreen.main.scale
      c.alignmentMode = .center
      c.string = a
      let size: CGFloat = words ? 16 : 26
      c.font = UIFont.systemFont(ofSize: size)
      c.fontSize = size
      c.foregroundColor = UIColor.label.resolvedColor(with: traits).cgColor
      c.frame = CGRect(x: 4 + CGFloat(i) * cellWidth, y: words ? 14 : 6, width: cellWidth, height: words ? 22 : 38)
      addSublayer(c)
      cells.append(c)
    }
    isHidden = false
  }

  func alternativeCenter(_ i: Int) -> CGFloat { originX + (CGFloat(i) + 0.5) * cellWidth }

  func alternativeIndex(at x: CGFloat, count: Int) -> Int {
    max(0, min(count - 1, Int((x - originX) / max(cellWidth, 1))))
  }
}

/// One key as an accessibility element, so VoiceOver can read and type it like Apple's keys.
final class KeyElement: UIAccessibilityElement {
  var key: Key?
  var activate: (() -> Void)?
  override func accessibilityActivate() -> Bool {
    if key?.action == .mic && accessibilityTraits.contains(.notEnabled) { return false }
    activate?()
    return true
  }
}
