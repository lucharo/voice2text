import UIKit

/// Recent dictations inside the keyboard (#278), in two forms. The list, newest first, covers the bar and the keys: a
/// tap types a dictation again, a long press copies it, and ✕ or the keyboard key leaves it. The ready strip is how
/// the keyboard stays after a dictation (#282): a keyboard key back to the letters, how long it took, a clock that
/// opens the list, and the mic to dictate again.
final class HistoryPanel: UIView {
  /// The ready strip after a dictation, rather than the list.
  let ready: Bool
  /// "Done in 1.4 s" or "Copied", in the ready strip.
  var status: String? {
    didSet { statusLabel.text = status ?? Self.readyText }
  }
  static let readyText = "Ready for the next one"

  var onInsert: ((String) -> Void)?
  var onCopy: ((String) -> Void)?
  /// ✕: back to where the list was opened from.
  var onClose: (() -> Void)?
  /// The keyboard key: back to the letters.
  var onLetters: (() -> Void)?
  var onDictate: (() -> Void)?
  /// The ready strip's clock.
  var onOpenList: (() -> Void)?
  /// Microphone picker callbacks (#248): inline in the drawer header, or toggled from the ready strip's mic button.
  var onChooseMicrophone: ((MicrophoneChoice) -> Void)?
  var onPickerToggle: (() -> Void)?
  /// Whether the microphone picker is shown (Full Access required to write the shared setting).
  var showsMicrophonePicker = false {
    didSet {
      micButton.isHidden = !ready || !showsMicrophonePicker
      pickerStrip.isHidden = ready ? !(showsMicrophonePicker && pickerOpen) : !showsMicrophonePicker
      refreshMicrophone()
      setNeedsLayout()
    }
  }
  /// Active microphone name if warm, else nil (falls back to the chosen preference's label).
  var activeMicrophone: Microphone? { didSet { refreshMicrophone() } }
  var microphoneChoice: MicrophoneChoice = .iPhone {
    didSet {
      pickerStrip.selected = microphoneChoice
      refreshMicrophone()
    }
  }
  /// True while the ready strip's inline picker row is expanded (#248).
  private(set) var pickerOpen = false
  var preferredReadyHeight: CGFloat {
    pickerOpen ? RecordingPanel.stripHeight + MicrophonePickerStrip.height : RecordingPanel.stripHeight
  }

  private let scroll = UIScrollView()
  private let header = UILabel()
  private let hint = UILabel()
  private let empty = UILabel()
  private let statusLabel = UILabel()
  private let micButton = UIButton(type: .system)
  private let pickerStrip = MicrophonePickerStrip()
  private let close = UIButton(type: .system)
  private let keys = UIButton(type: .system)
  private let mic = UIButton(type: .system)
  private let list = UIButton(type: .system)
  private var items: [Dictation] = []
  private var rows: [UIControl] = []

  init(ready: Bool) {
    self.ready = ready
    super.init(frame: .zero)
    backgroundColor = .clear
    accessibilityIdentifier = "v2t.history"
    scroll.showsVerticalScrollIndicator = true
    scroll.alwaysBounceVertical = true
    scroll.delaysContentTouches = false
    // iOS 26's scroll edge effect blurs whatever sits under the scroll view's edges, which is the first and last row
    for e in [scroll.topEdgeEffect, scroll.bottomEdgeEffect, scroll.leftEdgeEffect, scroll.rightEdgeEffect] { e.isHidden = true }

    header.text = "Recent dictations"
    header.font = .systemFont(ofSize: 13, weight: .semibold)
    header.textColor = .secondaryLabel
    hint.text = "Tap to type · hold to copy"
    hint.font = .systemFont(ofSize: 12)
    hint.textColor = .secondaryLabel
    hint.textAlignment = .center

    empty.font = .systemFont(ofSize: 15)
    empty.textColor = .secondaryLabel
    empty.textAlignment = .center
    empty.numberOfLines = 0
    empty.isHidden = true

    close.configuration = Self.round("xmark")
    close.accessibilityIdentifier = "v2t.history.close"
    close.accessibilityLabel = "Close recent dictations"
    close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)

    keys.configuration = RecordingPanel.icon("keyboard", background: Palette.key, foreground: .label)
    keys.accessibilityIdentifier = "v2t.history.keys"
    keys.accessibilityLabel = "Keyboard"
    keys.addAction(UIAction { [weak self] _ in self?.onLetters?() }, for: .touchUpInside)
    addSubview(keys)

    pickerStrip.isHidden = true
    pickerStrip.onChoose = { [weak self] choice in
      guard let self else { return }
      self.microphoneChoice = choice
      if self.ready { self.setPickerOpen(false) }
      self.onChooseMicrophone?(choice)
    }
    addSubview(pickerStrip)

    if ready {
      statusLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
      statusLabel.textColor = .secondaryLabel
      statusLabel.adjustsFontSizeToFitWidth = true
      statusLabel.text = Self.readyText
      statusLabel.accessibilityIdentifier = "v2t.history.status"
      addSubview(statusLabel)

      micButton.contentHorizontalAlignment = .leading
      micButton.titleLabel?.lineBreakMode = .byTruncatingTail
      micButton.isHidden = true
      micButton.accessibilityIdentifier = "v2t.history.mic"
      micButton.addAction(UIAction { [weak self] _ in self?.togglePicker() }, for: .touchUpInside)
      addSubview(micButton)

      list.configuration = RecordingPanel.icon("clock.arrow.circlepath", background: Palette.key, foreground: .label)
      list.accessibilityIdentifier = "v2t.history.open"
      list.accessibilityLabel = "Recent dictations"
      list.addAction(UIAction { [weak self] _ in self?.onOpenList?() }, for: .touchUpInside)
      addSubview(list)

      var m = RecordingPanel.icon("mic", background: Palette.record, foreground: .white)
      m.image = V2TMark.glyph(height: 18, color: .white)
      mic.configuration = m
      mic.accessibilityIdentifier = "v2t.history.dictate"
      mic.accessibilityLabel = "Dictate"
      mic.addAction(UIAction { [weak self] _ in self?.onDictate?() }, for: .touchUpInside)
      addSubview(mic)
    } else {
      for v in [scroll, header, hint, empty, close] as [UIView] { addSubview(v) }
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  /// A small round key-coloured button with a symbol, for ✕ in the list's header.
  private static func round(_ symbol: String) -> UIButton.Configuration {
    var c = RecordingPanel.icon(symbol, background: Palette.key, foreground: .label)
    c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
    return c
  }

  /// Shows `items` in the list, or `emptyText` when there are none.
  func show(_ items: [Dictation], emptyText: String) {
    guard !ready else { return }  // the ready strip lists nothing; its clock opens the list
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
    row.layer.cornerRadius = 10
    row.accessibilityIdentifier = "v2t.history.\(index)"
    row.isAccessibilityElement = true
    row.accessibilityLabel = d.text
    row.accessibilityHint = "Types this dictation. Hold to copy it."
    row.accessibilityTraits = .button
    let text = UILabel()
    text.text = d.text
    text.font = .systemFont(ofSize: 15)
    text.textColor = .label
    text.numberOfLines = 2
    text.lineBreakMode = .byTruncatingTail
    text.tag = 1
    row.addSubview(text)
    let date = UILabel()
    date.text = Self.when(d.date)
    date.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    date.textColor = .secondaryLabel
    date.textAlignment = .right
    date.tag = 2
    row.addSubview(date)
    row.addAction(UIAction { [weak self] _ in self?.onInsert?(d.text) }, for: .touchUpInside)
    row.addAction(UIAction { [weak row] _ in row?.backgroundColor = Palette.pressed }, for: .touchDown)
    for e: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit] {
      row.addAction(UIAction { [weak row] _ in row?.backgroundColor = Palette.key }, for: e)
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

  private func togglePicker() {
    guard ready, showsMicrophonePicker else { return }
    setPickerOpen(!pickerOpen)
  }

  private func setPickerOpen(_ open: Bool) {
    let next = open && ready && showsMicrophonePicker
    guard next != pickerOpen else { return }
    pickerOpen = next
    pickerStrip.isHidden = !next
    refreshMicrophone()
    setNeedsLayout()
    onPickerToggle?()
  }

  private func refreshMicrophone() {
    guard ready, showsMicrophonePicker else { return }
    let displayName = activeMicrophone?.name ?? microphoneChoice.label(isPad: pickerStrip.isPad)
    let font = UIFont.systemFont(ofSize: 13, weight: .medium)
    let color: UIColor = pickerOpen ? (tintColor ?? .systemBlue) : .secondaryLabel
    let text = NSMutableAttributedString()
    if let image = UIImage(systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(font: font))?
      .withTintColor(color, renderingMode: .alwaysOriginal) {
      text.append(NSAttributedString(attachment: NSTextAttachment(image: image)))
      text.append(NSAttributedString(string: " "))
    }
    text.append(NSAttributedString(string: displayName, attributes: [.font: font, .foregroundColor: color]))
    if let chevron = UIImage(systemName: pickerOpen ? "chevron.up" : "chevron.down",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))?
      .withTintColor(color, renderingMode: .alwaysOriginal) {
      text.append(NSAttributedString(string: " "))
      text.append(NSAttributedString(attachment: NSTextAttachment(image: chevron)))
    }
    micButton.setAttributedTitle(text, for: .normal)
    micButton.accessibilityLabel = "Microphone: \(displayName)"
    micButton.accessibilityHint = "Choose microphone"
    micButton.accessibilityValue = pickerOpen ? "Picker open" : nil
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let pad: CGFloat = 8, gap: CGFloat = 6, side: CGFloat = 12, button: CGFloat = 44
    if ready {
      let stripMidY = RecordingPanel.stripHeight / 2
      let y = stripMidY - button / 2
      keys.frame = CGRect(x: side, y: y, width: button, height: button)
      mic.frame = CGRect(x: bounds.width - side - button, y: y, width: button, height: button)
      list.frame = CGRect(x: mic.frame.minX - pad - button, y: y, width: button, height: button)
      let labelX = keys.frame.maxX + 12
      let labelW = max(0, list.frame.minX - labelX - 8)
      if showsMicrophonePicker {
        statusLabel.sizeToFit()
        let statusH = statusLabel.frame.height
        statusLabel.frame = CGRect(x: labelX, y: stripMidY - statusH, width: labelW, height: statusH)
        micButton.sizeToFit()
        micButton.frame = CGRect(x: labelX, y: stripMidY, width: min(labelW, max(micButton.frame.width, 60)), height: max(24, micButton.frame.height))
      } else {
        statusLabel.frame = CGRect(x: labelX, y: 0, width: labelW, height: RecordingPanel.stripHeight)
      }
      pickerStrip.frame = CGRect(x: 0, y: RecordingPanel.stripHeight, width: bounds.width, height: MicrophonePickerStrip.height)
      return
    }
    let headerH: CGFloat = 44, pickerH: CGFloat = showsMicrophonePicker ? 38 : 0, bottomH: CGFloat = 48
    header.frame = CGRect(x: pad + 4, y: 0, width: bounds.width / 2, height: headerH)
    close.frame = CGRect(x: bounds.width - pad - 32, y: (headerH - 32) / 2, width: 32, height: 32)
    pickerStrip.frame = CGRect(x: 0, y: headerH, width: bounds.width, height: pickerH)
    let scrollTop = headerH + (pickerH > 0 ? pickerH + 4 : 0)
    scroll.frame = CGRect(x: 0, y: scrollTop, width: bounds.width, height: max(0, bounds.height - scrollTop - bottomH))
    keys.frame = CGRect(x: side, y: bounds.height - bottomH + (bottomH - button) / 2, width: button, height: button)
    hint.frame = CGRect(x: keys.frame.maxX + 8, y: keys.frame.minY, width: max(0, bounds.width - 2 * (keys.frame.maxX + 8)), height: button)
    empty.frame = scroll.frame.insetBy(dx: 24, dy: 0)
    let w = bounds.width - 2 * pad, h: CGFloat = 60
    for (i, row) in rows.enumerated() {
      row.frame = CGRect(x: pad, y: CGFloat(i) * (h + gap), width: w, height: h)
      let inner = row.bounds.insetBy(dx: 12, dy: 8)
      row.viewWithTag(2)?.frame = CGRect(x: inner.maxX - 64, y: inner.minY, width: 64, height: 18)
      row.viewWithTag(1)?.frame = CGRect(x: inner.minX, y: inner.minY, width: inner.width - 70, height: inner.height)
    }
    scroll.contentSize = CGSize(width: bounds.width, height: CGFloat(rows.count) * (h + gap) + pad)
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
