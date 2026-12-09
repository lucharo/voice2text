import UIKit

/// Recent dictations inside the keyboard (#278), newest first: a tap types one again, a long press copies it. Shown
/// from the keys, or after a dictation as the keyboard's ready state, with the mic to dictate again (#282).
/// PROTOTYPE: three looks to choose from (`Style`); the ones not chosen go before this lands.
final class HistoryPanel: UIView {
  enum Style: String {
    /// A: a list covering the bar and the keys; after a dictation, a strip with the mic, and a clock for the list.
    case list = "A"
    /// B: one row of chips in the suggestion bar's place; after a dictation, a strip of chips with the mic.
    case strip = "B"
    /// C: cards in two columns covering the bar and the keys, with the words as heard; the same after a
    /// dictation, with the mic in its header.
    case cards = "C"
  }

  let style: Style
  /// Shown after a dictation: the mic dictates again and the keyboard key goes back to the keys.
  let ready: Bool
  /// As tall as the recording strip rather than the bar and the keys.
  var isStrip: Bool { ready ? style != .cards : style == .strip }
  /// "Done in 1.4 s", in the ready strip.
  var status: String? { didSet { statusLabel.text = status ?? "Ready for the next one"; setNeedsLayout() } }

  var onInsert: ((String) -> Void)?
  var onCopy: ((String) -> Void)?
  var onLetters: (() -> Void)?
  var onDictate: (() -> Void)?
  var onOpenList: (() -> Void)?

  private let scroll = UIScrollView()
  private let header = UILabel()
  private let hint = UILabel()
  private let empty = UILabel()
  private let statusLabel = UILabel()
  private let letters = UIButton(type: .system)
  private let close = UIButton(type: .system)
  private let keys = UIButton(type: .system)
  private let mic = UIButton(type: .system)
  private let list = UIButton(type: .system)
  private var items: [Dictation] = []
  private var rows: [UIControl] = []

  init(style: Style, ready: Bool) {
    self.style = style
    self.ready = ready
    super.init(frame: .zero)
    backgroundColor = .clear
    accessibilityIdentifier = "v2t.history"
    let chips = isStrip
    scroll.showsHorizontalScrollIndicator = false
    scroll.alwaysBounceVertical = !chips
    scroll.alwaysBounceHorizontal = chips
    scroll.delaysContentTouches = false
    // iOS 26's scroll edge effect blurs whatever sits under the scroll view's edges, which is every chip in a strip
    for e in [scroll.topEdgeEffect, scroll.bottomEdgeEffect, scroll.leftEdgeEffect, scroll.rightEdgeEffect] { e.isHidden = true }
    scroll.isHidden = ready && style == .list  // A's ready strip lists nothing; its clock opens the list
    addSubview(scroll)

    header.text = "Recent dictations"
    header.font = .systemFont(ofSize: 13, weight: .semibold)
    header.textColor = .secondaryLabel
    hint.text = "Tap to type · hold to copy"
    hint.font = .systemFont(ofSize: 12)
    hint.textColor = .tertiaryLabel
    hint.textAlignment = .center
    for l in [header, hint] { l.isHidden = chips; addSubview(l) }

    statusLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
    statusLabel.textColor = .secondaryLabel
    statusLabel.text = "Ready for the next one"
    statusLabel.accessibilityIdentifier = "v2t.history.status"
    statusLabel.isHidden = !(ready && style == .list)
    addSubview(statusLabel)

    empty.font = .systemFont(ofSize: 15)
    empty.textColor = .secondaryLabel
    empty.textAlignment = .center
    empty.numberOfLines = 0
    empty.isHidden = true
    addSubview(empty)

    letters.setTitle("ABC", for: .normal)
    letters.titleLabel?.font = .systemFont(ofSize: 16)
    letters.tintColor = .label
    letters.accessibilityIdentifier = "v2t.history.abc"
    letters.accessibilityLabel = "letters"
    letters.isHidden = chips
    letters.addAction(UIAction { [weak self] _ in self?.onLetters?() }, for: .touchUpInside)
    addSubview(letters)

    close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)), for: .normal)
    close.tintColor = .secondaryLabel
    close.accessibilityIdentifier = "v2t.history.close"
    close.accessibilityLabel = "Close recent dictations"
    close.isHidden = !(chips && !ready)
    close.addAction(UIAction { [weak self] _ in self?.onLetters?() }, for: .touchUpInside)
    addSubview(close)

    keys.configuration = RecordingPanel.icon("keyboard", background: Palette.key, foreground: .label)
    keys.accessibilityIdentifier = "v2t.history.keys"
    keys.accessibilityLabel = "Keyboard"
    keys.isHidden = !(ready && chips)
    keys.addAction(UIAction { [weak self] _ in self?.onLetters?() }, for: .touchUpInside)
    addSubview(keys)

    var m = RecordingPanel.icon("mic", background: Palette.record, foreground: .white)
    m.image = V2TMark.glyph(height: 18, color: .white)
    mic.configuration = m
    mic.accessibilityIdentifier = "v2t.history.dictate"
    mic.accessibilityLabel = "Dictate"
    mic.isHidden = !ready
    mic.addAction(UIAction { [weak self] _ in self?.onDictate?() }, for: .touchUpInside)
    addSubview(mic)

    list.configuration = RecordingPanel.icon("clock.arrow.circlepath", background: Palette.key, foreground: .label)
    list.accessibilityIdentifier = "v2t.history.open"
    list.accessibilityLabel = "Recent dictations"
    list.isHidden = !(ready && style == .list)
    list.addAction(UIAction { [weak self] _ in self?.onOpenList?() }, for: .touchUpInside)
    addSubview(list)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  /// Shows `items`, or `emptyText` when there are none.
  func show(_ items: [Dictation], emptyText: String) {
    self.items = items
    rows.forEach { $0.removeFromSuperview() }
    rows = items.enumerated().map { i, d in makeRow(d, index: i) }
    rows.forEach(scroll.addSubview)
    empty.text = emptyText
    empty.isHidden = !items.isEmpty || scroll.isHidden
    scroll.contentOffset = .zero
    setNeedsLayout()
  }

  private func makeRow(_ d: Dictation, index: Int) -> UIControl {
    let row = UIControl()
    row.backgroundColor = Palette.key
    row.layer.cornerRadius = isStrip ? 8 : 10
    row.accessibilityIdentifier = "v2t.history.\(index)"
    row.isAccessibilityElement = true
    row.accessibilityLabel = d.text
    row.accessibilityHint = "Types this dictation. Hold to copy it."
    row.accessibilityTraits = .button
    let text = UILabel()
    text.text = d.text
    text.textColor = .label
    text.lineBreakMode = .byTruncatingTail
    if isStrip {
      text.font = .systemFont(ofSize: 15); text.numberOfLines = 1
    } else if style == .cards {
      text.font = .systemFont(ofSize: 14); text.numberOfLines = 3
    } else {
      text.font = .systemFont(ofSize: 15); text.numberOfLines = 2
    }
    text.tag = 1
    row.addSubview(text)
    if !isStrip {
      let date = UILabel()
      date.text = Self.when(d.date)
      date.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
      date.textColor = .secondaryLabel
      date.tag = 2
      row.addSubview(date)
    }
    if style == .cards, let heard = d.heard, heard != d.text {
      let h = UILabel()
      h.text = "Heard: " + heard
      h.font = .systemFont(ofSize: 12)
      h.textColor = .secondaryLabel
      h.lineBreakMode = .byTruncatingTail
      h.tag = 3
      row.addSubview(h)
    }
    row.addAction(UIAction { [weak self] _ in self?.onInsert?(d.text) }, for: .touchUpInside)
    row.addAction(UIAction { _ in row.backgroundColor = Palette.pressed }, for: .touchDown)
    for e: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
      row.addAction(UIAction { _ in row.backgroundColor = Palette.key }, for: e)
    }
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
    hold.minimumPressDuration = 0.45
    row.addGestureRecognizer(hold)
    return row
  }

  @objc private func held(_ g: UILongPressGestureRecognizer) {
    guard g.state == .began, let row = g.view as? UIControl, let i = rows.firstIndex(of: row), i < items.count else { return }
    row.backgroundColor = Palette.key
    onCopy?(items[i].text)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let pad: CGFloat = 8, gap: CGFloat = 6, side: CGFloat = 12, button: CGFloat = 44
    if isStrip {
      let midY = bounds.midY
      var lead: CGFloat = 0, trail = bounds.width
      if ready {
        keys.frame = CGRect(x: side, y: midY - button / 2, width: button, height: button)
        mic.frame = CGRect(x: bounds.width - side - button, y: midY - button / 2, width: button, height: button)
        lead = keys.frame.maxX + pad
        trail = mic.frame.minX - pad
        if style == .list {
          list.frame = CGRect(x: mic.frame.minX - pad - button, y: midY - button / 2, width: button, height: button)
          statusLabel.frame = CGRect(x: lead + 4, y: 0, width: list.frame.minX - lead - 8, height: bounds.height)
        }
      } else {
        close.frame = CGRect(x: 0, y: 0, width: 40, height: bounds.height)
        lead = 40
      }
      scroll.frame = CGRect(x: lead, y: 0, width: max(0, trail - lead), height: bounds.height)
      let chipH = min(44, bounds.height - 12)
      var x: CGFloat = 0
      for row in rows {
        let label = row.viewWithTag(1) as! UILabel
        let w = min(220, ceil(label.sizeThatFits(CGSize(width: 1000, height: 20)).width) + 24)
        row.frame = CGRect(x: x, y: (bounds.height - chipH) / 2, width: w, height: chipH)
        label.frame = row.bounds.insetBy(dx: 12, dy: 0)
        x += w + gap
      }
      scroll.contentSize = CGSize(width: x, height: bounds.height)
      empty.frame = scroll.frame
      return
    }
    let bottomH: CGFloat = 44
    header.frame = CGRect(x: pad + 4, y: 6, width: bounds.width / 2, height: 24)
    if ready { mic.frame = CGRect(x: bounds.width - pad - 4 - 64, y: bounds.height - bottomH + 2, width: 64, height: bottomH - 4) }
    scroll.frame = CGRect(x: 0, y: 38, width: bounds.width, height: bounds.height - 38 - bottomH)
    letters.frame = CGRect(x: pad, y: bounds.height - bottomH, width: 56, height: bottomH)
    hint.frame = CGRect(x: 72, y: bounds.height - bottomH, width: bounds.width - 144, height: bottomH)
    empty.frame = scroll.frame.insetBy(dx: 24, dy: 0)
    let cols = style == .cards ? 2 : 1
    let w = (bounds.width - 2 * pad - CGFloat(cols - 1) * gap) / CGFloat(cols)
    let h: CGFloat = style == .cards ? 104 : 60
    for (i, row) in rows.enumerated() {
      let c = i % cols, r = i / cols
      row.frame = CGRect(x: pad + CGFloat(c) * (w + gap), y: CGFloat(r) * (h + gap), width: w, height: h)
      let inner = row.bounds.insetBy(dx: 12, dy: 8)
      let date = row.viewWithTag(2) as? UILabel
      let text = row.viewWithTag(1) as! UILabel
      let heard = row.viewWithTag(3) as? UILabel
      if style == .list {
        date?.frame = CGRect(x: inner.maxX - 64, y: inner.minY, width: 64, height: 18)
        date?.textAlignment = .right
        text.frame = CGRect(x: inner.minX, y: inner.minY, width: inner.width - 70, height: inner.height)
      } else {
        date?.frame = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: 16)
        let room = heard == nil ? inner.height - 18 : inner.height - 36
        let fit = text.sizeThatFits(CGSize(width: inner.width, height: room)).height
        text.frame = CGRect(x: inner.minX, y: inner.minY + 18, width: inner.width, height: min(fit, room))
        heard?.frame = CGRect(x: inner.minX, y: inner.maxY - 16, width: inner.width, height: 16)
      }
    }
    let rowsN = (rows.count + cols - 1) / cols
    scroll.contentSize = CGSize(width: bounds.width, height: CGFloat(rowsN) * (h + gap) + pad)
  }

  /// "4 min", "14:05" today, "Yesterday", "Mon" this week, "12 Nov" before.
  static func when(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    let s = now.timeIntervalSince(date)
    if s < 60 { return "now" }
    if s < 3600 { return "\(Int(s / 60)) min" }
    if calendar.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
    if calendar.isDateInYesterday(date) { return "Yesterday" }
    if s < 6 * 86400 { return date.formatted(.dateTime.weekday(.abbreviated)) }
    return date.formatted(.dateTime.day().month(.abbreviated))
  }
}
