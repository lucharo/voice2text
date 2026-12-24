import UIKit
import V2TKeyboardCore

/// Apple's three-slot suggestion bar, plus a hide-keyboard chevron at its end on the iPhone (as Gboard's bar
/// has): a keyboard never sees taps outside itself, so it cannot hide when the user taps away. Dictation starts
/// from the mic key on the bottom row; while it records, RecordingPanel covers the bar and the keys.
final class SuggestionBar: UIView {
  static let height: CGFloat = 44
  /// Width of the hide-keyboard button at the bar's trailing end.
  static let dismissWidth: CGFloat = 40
  /// A slot was tapped: its word and its index (0 left, 1 the middle, 2 right).
  var onPick: ((String, Int) -> Void)?
  var onDismiss: (() -> Void)?
  /// Off on the iPad, whose bottom row has its own hide-keyboard key.
  var showsDismiss = true { didSet { dismiss.isHidden = !showsDismiss; dismissDivider.isHidden = !showsDismiss; setNeedsLayout() } }
  /// Opens the recent dictations (#278).
  var onHistory: (() -> Void)?
  /// At the bar's leading end, a waveform that shrinks the keyboard to the dictation strip (#375), then a clock that
  /// opens the recent dictations.
  var showsHistory = false {
    didSet { strip.isHidden = !showsHistory; history.isHidden = !showsHistory; historyDivider.isHidden = !showsHistory; setNeedsLayout() }
  }
  private let history = UIButton(type: .system)
  var onStrip: (() -> Void)?
  private let strip = UIButton(type: .system)
  private let historyDivider = UIView()

  /// An entry of My details was tapped (#382): its index among those shown.
  var onDetail: ((Int) -> Void)?
  /// My details as chips, in place of the slots, in a field that asks for them.
  private let chipsScroll = UIScrollView()
  private let chips = UIStackView()
  private var chipValues: [String] = []
  /// Each chip at most as wide as the bar shows, so a long entry (a whole address) loses its middle, not its end.
  private var chipWidths: [NSLayoutConstraint] = []

  private let slots = (0..<3).map { _ in UIButton(type: .system) }
  private let dividers = (0..<2).map { _ in UIView() }
  private let dismiss = UIButton(type: .system)
  private let dismissDivider = UIView()
  /// The keyboard debug log is recording (#162): a small red dot at the bar's leading corner.
  var showsDebugDot = false { didSet { debugDot.isHidden = !showsDebugDot } }
  private let debugDot = UIView()
  private var words: [String] = []
  private let emojiFont = EmojiFont()
  /// A short note over the slots ("Done in 1.4 s"), gone after a moment or at the next key touch.
  private let notice = UILabel()
  private var noticeTimer: Timer?

  override init(frame: CGRect) {
    super.init(frame: frame)
    for (i, s) in slots.enumerated() {
      s.titleLabel?.font = .systemFont(ofSize: 17)
      s.titleLabel?.lineBreakMode = .byTruncatingMiddle
      s.setTitleColor(.label, for: .normal)
      s.accessibilityIdentifier = "v2t.suggestion.\(i)"
      s.addAction(UIAction { [weak self] _ in
        guard let self else { return }
        guard i < self.words.count else { return }
        self.onPick?(self.words[i], i)
      }, for: .touchUpInside)
      addSubview(s)
    }
    let clock = UIImage(systemName: "clock.arrow.circlepath", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
    history.setImage(clock, for: .normal)
    history.tintColor = .secondaryLabel
    history.accessibilityIdentifier = "v2t.history.open"
    history.accessibilityLabel = "Recent dictations"
    history.isHidden = true
    historyDivider.isHidden = true
    history.addAction(UIAction { [weak self] _ in self?.onHistory?() }, for: .touchUpInside)
    addSubview(history)
    strip.setImage(UIImage(systemName: "waveform", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)), for: .normal)
    strip.tintColor = .secondaryLabel
    strip.accessibilityIdentifier = "v2t.bar.strip"
    strip.accessibilityLabel = "Dictation mode"
    strip.isHidden = true
    strip.addAction(UIAction { [weak self] _ in self?.onStrip?() }, for: .touchUpInside)
    addSubview(strip)
    chips.axis = .horizontal
    chips.spacing = 8
    chips.alignment = .center
    chipsScroll.showsHorizontalScrollIndicator = false
    chipsScroll.isHidden = true
    chipsScroll.addSubview(chips)
    addSubview(chipsScroll)
    for d in dividers + [dismissDivider, historyDivider] {
      d.backgroundColor = .separator
      addSubview(d)
    }
    let chevron = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
    dismiss.setImage(chevron, for: .normal)
    dismiss.tintColor = .secondaryLabel
    dismiss.accessibilityIdentifier = "v2t.dismiss"
    dismiss.accessibilityLabel = "Hide keyboard"
    dismiss.addAction(UIAction { [weak self] _ in self?.onDismiss?() }, for: .touchUpInside)
    addSubview(dismiss)
    debugDot.backgroundColor = .systemRed
    debugDot.layer.cornerRadius = 3
    debugDot.isHidden = true
    debugDot.isUserInteractionEnabled = false  // a tap on it reaches the chevron underneath
    debugDot.isAccessibilityElement = true
    debugDot.accessibilityIdentifier = "v2t.debugLog"
    debugDot.accessibilityLabel = "Keyboard debug log is on"
    addSubview(debugDot)
    notice.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
    notice.textColor = .secondaryLabel
    notice.textAlignment = .center
    notice.adjustsFontSizeToFitWidth = true
    notice.minimumScaleFactor = 0.7
    notice.isHidden = true
    notice.accessibilityIdentifier = "v2t.notice"
    addSubview(notice)
  }

  /// Shows `text` in place of the suggestions for `seconds`, or until `clearNotice()`.
  func showNotice(_ text: String, for seconds: TimeInterval = 2) {
    notice.text = text
    setNotice(visible: true)
    noticeTimer?.invalidate()
    noticeTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.clearNotice() }
    }
  }

  func clearNotice() {
    noticeTimer?.invalidate()
    noticeTimer = nil
    guard !notice.isHidden else { return }
    UIView.animate(withDuration: 0.2) { self.setNotice(visible: false) } completion: { _ in
      if self.noticeTimer == nil { self.notice.isHidden = true }  // unless a new notice came meanwhile
    }
  }

  private func setNotice(visible: Bool) {
    if visible { notice.isHidden = false }
    notice.alpha = visible ? 1 : 0
    for v in slots as [UIView] + dividers + [history, historyDivider, chipsScroll] { v.alpha = visible ? 0 : 1 }  // hidden slots take no taps
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override func layoutSubviews() {
    super.layoutSubviews()
    let inset: CGFloat = 4, hairline = 1 / UIScreen.main.scale
    let end = showsDismiss ? bounds.width - Self.dismissWidth : bounds.width - inset
    let start = showsHistory ? 2 * Self.dismissWidth : inset
    strip.frame = CGRect(x: 0, y: 0, width: Self.dismissWidth, height: bounds.height)
    history.frame = CGRect(x: Self.dismissWidth, y: 0, width: Self.dismissWidth, height: bounds.height)
    historyDivider.frame = CGRect(x: start, y: 11, width: hairline, height: 22)
    let w = (end - start) / 3
    for (i, s) in slots.enumerated() { s.frame = CGRect(x: start + CGFloat(i) * w, y: 0, width: w, height: bounds.height) }
    for (i, d) in dividers.enumerated() { d.frame = CGRect(x: start + CGFloat(i + 1) * w, y: 11, width: hairline, height: 22) }
    dismissDivider.frame = CGRect(x: end, y: 11, width: hairline, height: 22)
    dismiss.frame = CGRect(x: end, y: 0, width: Self.dismissWidth, height: bounds.height)
    chipsScroll.frame = CGRect(x: start + 6, y: 0, width: end - start - 12, height: bounds.height)
    for c in chipWidths { c.constant = max(0, chipsScroll.frame.width) }
    let size = chips.systemLayoutSizeFitting(CGSize(width: UIView.layoutFittingCompressedSize.width, height: bounds.height))
    chips.frame = CGRect(x: 0, y: 0, width: size.width, height: bounds.height)
    chipsScroll.contentSize = chips.frame.size
    // a badge at the chevron's top right, clear of the keyboard's rounded corners and of the words; without
    // the chevron, at the bar's right edge, centred
    debugDot.frame = showsDismiss
      ? CGRect(x: end + Self.dismissWidth / 2 + 7, y: bounds.midY - 12, width: 6, height: 6)
      : CGRect(x: bounds.width - 12, y: bounds.midY - 3, width: 6, height: 6)
    bringSubviewToFront(debugDot)
    notice.frame = CGRect(x: start, y: 0, width: end - start, height: bounds.height)
  }

  /// Shows up to three suggestions: the word as typed in quotes (when it is not the best guess), then the
  /// best guess in the middle, as Apple's bar does. `pending` is the word a space would put in, shown bold.
  /// The words change at once: a system button otherwise fades from its old title to its new one, on every key typed.
  func show(_ suggestions: [Suggestion], pending: String?) {
    UIView.performWithoutAnimation {
      setSlots(suggestions, pending: pending)
      slots.forEach { $0.layoutIfNeeded() }  // the fade starts at the button's next layout: make that this one
    }
  }

  private func setSlots(_ ordered: [Suggestion], pending: String?) {  // the word as typed first, then the best guesses
    words = ordered.map(\.word)
    showSlots()
    for (i, s) in slots.enumerated() {
      guard i < ordered.count else { s.setTitle(nil, for: .normal); s.isEnabled = false; continue }
      let sug = ordered[i]
      let title = sug.kind == .typed && ordered.count > 1 ? "“\(sug.word)”" : sug.word
      s.setTitle(title, for: .normal)
      if sug.kind == .emoji {
        // a private emoji font, renewed like the panel's, so emoji offered while typing don't pile up decoded
        if emojiFont.note(sug.word) { emojiFont.renew() }
        s.titleLabel?.font = emojiFont.font(size: 24)
      } else {
        s.titleLabel?.font = .systemFont(ofSize: 17, weight: pending != nil && sug.word == pending ? .semibold : .regular)
      }
      s.isEnabled = true
    }
  }

  /// My details (#382) as chips with a person icon, in place of the slots, scrolling when they overflow.
  func showDetails(_ values: [String]) {
    guard chipsScroll.isHidden || values != chipValues else { return }
    chipValues = values
    for v in slots as [UIView] + dividers { v.isHidden = true }
    chipsScroll.isHidden = false
    chips.arrangedSubviews.forEach { $0.removeFromSuperview() }
    chipWidths = []
    for (i, value) in values.enumerated() {
      var c = UIButton.Configuration.gray()
      c.cornerStyle = .capsule
      c.image = UIImage(systemName: "person.crop.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14))
      c.imagePadding = 6
      c.baseForegroundColor = .label
      c.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 12)
      var t = AttributeContainer()
      t.font = UIFont.systemFont(ofSize: 15)
      c.attributedTitle = AttributedString(value, attributes: t)
      c.titleLineBreakMode = .byTruncatingMiddle
      let b = UIButton(configuration: c)
      b.accessibilityIdentifier = "v2t.detail.\(i)"
      let width = b.widthAnchor.constraint(lessThanOrEqualToConstant: max(0, chipsScroll.frame.width))
      width.isActive = true
      chipWidths.append(width)
      b.addAction(UIAction { [weak self] _ in self?.onDetail?(i) }, for: .touchUpInside)
      chips.addArrangedSubview(b)
    }
    chipsScroll.contentOffset = .zero
    setNeedsLayout()
  }

  /// The word slots again, after My details showed in their place.
  private func showSlots() {
    chipsScroll.isHidden = true
    for v in slots as [UIView] + dividers { v.isHidden = false }
  }
}
