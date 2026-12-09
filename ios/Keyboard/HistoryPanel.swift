import UIKit

/// Recent dictations inside the keyboard (#278), newest first: a tap types one again, a long press copies it.
/// PROTOTYPE: three looks to choose from (`Style`); the one not chosen goes before this lands.
final class HistoryPanel: UIView {
  enum Style: String {
    /// A: a list covering the bar and the keys, two lines of each dictation.
    case list = "A"
    /// B: one row of chips in the suggestion bar's place; the keys stay.
    case strip = "B"
    /// C: cards in two columns covering the bar and the keys, with the words as heard under each.
    case cards = "C"
  }

  let style: Style
  var onInsert: ((String) -> Void)?
  var onCopy: ((String) -> Void)?
  var onLetters: (() -> Void)?

  private let scroll = UIScrollView()
  private let header = UILabel()
  private let hint = UILabel()
  private let empty = UILabel()
  private let letters = UIButton(type: .system)
  private let close = UIButton(type: .system)
  private var items: [Dictation] = []
  private var rows: [UIControl] = []

  init(style: Style) {
    self.style = style
    super.init(frame: .zero)
    backgroundColor = .clear
    accessibilityIdentifier = "v2t.history"
    scroll.showsHorizontalScrollIndicator = false
    scroll.alwaysBounceVertical = style != .strip
    scroll.alwaysBounceHorizontal = style == .strip
    scroll.delaysContentTouches = false
    addSubview(scroll)

    header.text = "Recent dictations"
    header.font = .systemFont(ofSize: 13, weight: .semibold)
    header.textColor = .secondaryLabel
    hint.text = "Tap to type · hold to copy"
    hint.font = .systemFont(ofSize: 12)
    hint.textColor = .tertiaryLabel
    hint.textAlignment = .right
    for l in [header, hint] { l.isHidden = style == .strip; addSubview(l) }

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
    letters.isHidden = style == .strip
    letters.addAction(UIAction { [weak self] _ in self?.onLetters?() }, for: .touchUpInside)
    addSubview(letters)

    close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)), for: .normal)
    close.tintColor = .secondaryLabel
    close.accessibilityIdentifier = "v2t.history.close"
    close.accessibilityLabel = "Close recent dictations"
    close.isHidden = style != .strip
    close.addAction(UIAction { [weak self] _ in self?.onLetters?() }, for: .touchUpInside)
    addSubview(close)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  /// Shows `items`, or `emptyText` when there are none.
  func show(_ items: [Dictation], emptyText: String) {
    self.items = items
    rows.forEach { $0.removeFromSuperview() }
    rows = items.enumerated().map { i, d in makeRow(d, index: i) }
    rows.forEach(scroll.addSubview)
    empty.text = emptyText
    empty.isHidden = !items.isEmpty
    scroll.contentOffset = .zero
    setNeedsLayout()
  }

  private func makeRow(_ d: Dictation, index: Int) -> UIControl {
    let row = UIControl()
    row.backgroundColor = Palette.key
    row.layer.cornerRadius = style == .strip ? 8 : 10
    row.accessibilityIdentifier = "v2t.history.\(index)"
    row.isAccessibilityElement = true
    row.accessibilityLabel = d.text
    row.accessibilityHint = "Types this dictation. Hold to copy it."
    row.accessibilityTraits = .button
    let text = UILabel()
    text.text = d.text
    text.textColor = .label
    text.lineBreakMode = .byTruncatingTail
    switch style {
    case .strip: text.font = .systemFont(ofSize: 15); text.numberOfLines = 1
    case .list: text.font = .systemFont(ofSize: 15); text.numberOfLines = 2
    case .cards: text.font = .systemFont(ofSize: 14); text.numberOfLines = 3
    }
    text.tag = 1
    row.addSubview(text)
    if style != .strip {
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
    hold.cancelsTouchesInView = true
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
    let pad: CGFloat = 8, gap: CGFloat = 6
    switch style {
    case .strip:
      let closeW: CGFloat = 40
      close.frame = CGRect(x: 0, y: 0, width: closeW, height: bounds.height)
      scroll.frame = CGRect(x: closeW, y: 0, width: bounds.width - closeW, height: bounds.height)
      var x: CGFloat = 0
      for row in rows {
        let label = row.viewWithTag(1) as! UILabel
        let w = min(220, ceil(label.sizeThatFits(CGSize(width: 1000, height: 20)).width) + 24)
        row.frame = CGRect(x: x, y: 6, width: w, height: bounds.height - 12)
        label.frame = row.bounds.insetBy(dx: 12, dy: 0)
        x += w + gap
      }
      scroll.contentSize = CGSize(width: x + pad, height: bounds.height)
      empty.frame = scroll.frame
    case .list, .cards:
      let bottomH: CGFloat = 44
      header.frame = CGRect(x: pad + 4, y: 6, width: bounds.width / 2, height: 24)
      hint.frame = CGRect(x: bounds.width / 2, y: 6, width: bounds.width / 2 - pad - 4, height: 24)
      scroll.frame = CGRect(x: 0, y: 34, width: bounds.width, height: bounds.height - 34 - bottomH)
      letters.frame = CGRect(x: pad, y: bounds.height - bottomH, width: 56, height: bottomH)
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
          text.frame = CGRect(x: inner.minX, y: inner.minY + 18, width: inner.width, height: heard == nil ? inner.height - 18 : inner.height - 36)
          text.sizeToFit(); text.frame.size.width = inner.width
          heard?.frame = CGRect(x: inner.minX, y: inner.maxY - 16, width: inner.width, height: 16)
        }
      }
      let rowsN = (rows.count + cols - 1) / cols
      scroll.contentSize = CGSize(width: bounds.width, height: CGFloat(rowsN) * (h + gap) + pad)
    }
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
