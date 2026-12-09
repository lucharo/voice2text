import UIKit

/// Recent dictations inside the keyboard (#278), newest first, as one row of chips: a tap types one again, a long press
/// copies it. Two places: in the suggestion bar's place over the keys (hold the mic key; ✕ closes it), and as the
/// keyboard's ready strip after a dictation (#282), between a keyboard key back to the letters and the mic to dictate
/// again.
final class HistoryPanel: UIView {
  /// The ready strip after a dictation, rather than the row over the keys.
  let ready: Bool
  /// "Done in 1.4 s" or "Copied", before the chips of the ready strip.
  var status: String? {
    didSet {
      statusLabel.text = status
      statusLabel.isHidden = status == nil
      setNeedsLayout()
    }
  }

  var onInsert: ((String) -> Void)?
  var onCopy: ((String) -> Void)?
  /// ✕, or the keyboard key: back to the letters.
  var onLetters: (() -> Void)?
  var onDictate: (() -> Void)?

  private let scroll = UIScrollView()
  private let statusLabel = UILabel()
  private let empty = UILabel()
  private let close = UIButton(type: .system)
  private let keys = UIButton(type: .system)
  private let mic = UIButton(type: .system)
  private var items: [Dictation] = []
  private var chips: [UIControl] = []

  init(ready: Bool) {
    self.ready = ready
    super.init(frame: .zero)
    backgroundColor = .clear
    accessibilityIdentifier = "v2t.history"
    scroll.showsHorizontalScrollIndicator = false
    scroll.alwaysBounceHorizontal = true
    scroll.delaysContentTouches = false
    // iOS 26's scroll edge effect blurs whatever sits under the scroll view's edges, which is every chip in the row
    for e in [scroll.topEdgeEffect, scroll.bottomEdgeEffect, scroll.leftEdgeEffect, scroll.rightEdgeEffect] { e.isHidden = true }
    addSubview(scroll)

    statusLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
    statusLabel.textColor = .secondaryLabel
    statusLabel.accessibilityIdentifier = "v2t.history.status"
    statusLabel.isHidden = true
    scroll.addSubview(statusLabel)

    empty.font = .systemFont(ofSize: 14)
    empty.textColor = .secondaryLabel
    empty.numberOfLines = 2
    empty.adjustsFontSizeToFitWidth = true
    empty.isHidden = true
    addSubview(empty)

    close.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)), for: .normal)
    close.tintColor = .secondaryLabel
    close.accessibilityIdentifier = "v2t.history.close"
    close.accessibilityLabel = "Close recent dictations"
    close.isHidden = ready
    close.addAction(UIAction { [weak self] _ in self?.onLetters?() }, for: .touchUpInside)
    addSubview(close)

    keys.configuration = RecordingPanel.icon("keyboard", background: Palette.key, foreground: .label)
    keys.accessibilityIdentifier = "v2t.history.keys"
    keys.accessibilityLabel = "Keyboard"
    keys.isHidden = !ready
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
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  /// Shows `items` as chips, or `emptyText` when there are none.
  func show(_ items: [Dictation], emptyText: String) {
    self.items = items
    chips.forEach { $0.removeFromSuperview() }
    chips = items.enumerated().map { i, d in makeChip(d, index: i) }
    chips.forEach(scroll.addSubview)
    empty.text = emptyText
    empty.isHidden = !items.isEmpty
    scroll.contentOffset = .zero
    setNeedsLayout()
  }

  private func makeChip(_ d: Dictation, index: Int) -> UIControl {
    let chip = UIControl()
    chip.backgroundColor = Palette.key
    chip.layer.cornerRadius = 8
    chip.accessibilityIdentifier = "v2t.history.\(index)"
    chip.isAccessibilityElement = true
    chip.accessibilityLabel = d.text
    chip.accessibilityHint = "Types this dictation. Hold to copy it."
    chip.accessibilityTraits = .button
    let text = UILabel()
    text.text = d.text
    text.font = .systemFont(ofSize: 15)
    text.textColor = .label
    text.lineBreakMode = .byTruncatingTail
    chip.addSubview(text)
    chip.addAction(UIAction { [weak self] _ in self?.onInsert?(d.text) }, for: .touchUpInside)
    chip.addAction(UIAction { [weak chip] _ in chip?.backgroundColor = Palette.pressed }, for: .touchDown)
    for e: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
      chip.addAction(UIAction { [weak chip] _ in chip?.backgroundColor = Palette.key }, for: e)
    }
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
    hold.minimumPressDuration = 0.45
    chip.addGestureRecognizer(hold)
    return chip
  }

  @objc private func held(_ g: UILongPressGestureRecognizer) {
    guard g.state == .began, let chip = g.view as? UIControl, let i = chips.firstIndex(of: chip), i < items.count else { return }
    chip.backgroundColor = Palette.key
    onCopy?(items[i].text)
  }

  /// Chips at most this wide; the rest of a long dictation is cut with "…".
  static let chipMaxWidth: CGFloat = 220

  override func layoutSubviews() {
    super.layoutSubviews()
    let gap: CGFloat = 6, side: CGFloat = 12, button: CGFloat = 44
    var lead: CGFloat = 40, trail = bounds.width
    if ready {
      keys.frame = CGRect(x: side, y: bounds.midY - button / 2, width: button, height: button)
      mic.frame = CGRect(x: bounds.width - side - button, y: bounds.midY - button / 2, width: button, height: button)
      lead = keys.frame.maxX + 8
      trail = mic.frame.minX - 8
    } else {
      close.frame = CGRect(x: 0, y: 0, width: lead, height: bounds.height)
    }
    scroll.frame = CGRect(x: lead, y: 0, width: max(0, trail - lead), height: bounds.height)
    empty.frame = scroll.frame.insetBy(dx: 4, dy: 0)
    let chipH = min(44, bounds.height - 12)
    var x: CGFloat = 0
    if !statusLabel.isHidden {
      statusLabel.sizeToFit()
      statusLabel.frame = CGRect(x: 4, y: 0, width: statusLabel.frame.width, height: bounds.height)
      x = statusLabel.frame.maxX + 10
      empty.frame.origin.x = scroll.frame.minX + x
      empty.frame.size.width = max(0, scroll.frame.width - x)
    }
    for chip in chips {
      guard let label = chip.subviews.first as? UILabel else { continue }
      let w = min(Self.chipMaxWidth, ceil(label.sizeThatFits(CGSize(width: 1000, height: 20)).width) + 24)
      chip.frame = CGRect(x: x, y: (bounds.height - chipH) / 2, width: w, height: chipH)
      label.frame = chip.bounds.insetBy(dx: 12, dy: 0)
      x += w + gap
    }
    scroll.contentSize = CGSize(width: x, height: bounds.height)
  }
}
