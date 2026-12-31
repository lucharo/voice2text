import UIKit
#if V2T_TESTS
@testable import V2T
#endif

/// Inline two-option microphone picker shared across the recording panel, the ready strip and the dictation drawer
/// (#248). Uses the same two choices as the app (#127), with a checkmark + weight + tinted border so selection never
/// relies on colour alone.
final class MicrophonePickerStrip: UIView {
  static let height: CGFloat = 48
  let isPad: Bool
  var selected: MicrophoneChoice = .iPhone { didSet { refreshStyles() } }
  var onChoose: ((MicrophoneChoice) -> Void)?

  private let buttons: [(choice: MicrophoneChoice, button: UIButton)]

  init(isPad: Bool = UIDevice.current.userInterfaceIdiom == .pad) {
    self.isPad = isPad
    let items: [(MicrophoneChoice, UIButton)] = MicrophoneChoice.allCases.map { choice in
      let b = UIButton(type: .system)
      b.accessibilityIdentifier = choice == .iPhone ? "v2t.micPicker.iphone" : "v2t.micPicker.connected"
      b.layer.cornerRadius = 10
      b.clipsToBounds = true
      return (choice, b)
    }
    self.buttons = items
    super.init(frame: .zero)
    accessibilityIdentifier = "v2t.micPicker"
    for (choice, b) in buttons {
      b.addAction(UIAction { [weak self] _ in
        self?.selected = choice
        self?.onChoose?(choice)
      }, for: .touchUpInside)
      addSubview(b)
    }
    refreshStyles()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func button(for choice: MicrophoneChoice) -> UIButton {
    buttons.first { $0.choice == choice }!.button
  }

  private func refreshStyles() {
    let tint = tintColor ?? .systemBlue
    for (choice, b) in buttons {
      let active = choice == selected
      let title = choice.label(isPad: isPad)
      var config = UIButton.Configuration.plain()
      var attrs = AttributeContainer()
      attrs.font = UIFont.systemFont(ofSize: 13, weight: active ? .semibold : .regular)
      attrs.foregroundColor = active ? UIColor.label : UIColor.secondaryLabel
      config.attributedTitle = AttributedString(title, attributes: attrs)
      let symbol = active ? "checkmark.circle.fill" : choice.symbolName(isPad: isPad)
      config.image = UIImage(systemName: symbol,
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: active ? .semibold : .medium))
      config.imagePadding = 5
      config.baseForegroundColor = active ? tint : .secondaryLabel
      config.titleLineBreakMode = .byTruncatingTail
      config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
      config.background.cornerRadius = 10
      config.background.backgroundColor = active ? tint.withAlphaComponent(0.16) : Palette.key
      config.background.strokeColor = active ? tint : .clear
      config.background.strokeWidth = active ? 1.5 : 0
      b.configuration = config
      b.isSelected = active
      b.accessibilityLabel = title
      b.accessibilityTraits = active ? [.button, .selected] : [.button]
    }
  }

  override func tintColorDidChange() {
    super.tintColorDidChange()
    refreshStyles()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    refreshStyles()  // resolves dynamic CGColor border for current light/dark traits
    let side: CGFloat = 12, gap: CGFloat = 8
    let vPad: CGFloat = bounds.height >= 44 ? 6 : 2
    let h = max(0, bounds.height - 2 * vPad)
    let w = max(0, (bounds.width - 2 * side - gap) / 2)
    for (i, pair) in buttons.enumerated() {
      pair.button.frame = CGRect(x: side + CGFloat(i) * (w + gap), y: vPad, width: w, height: h)
    }
  }
}

/// A recording strip on iPhone and a full keyboard panel on iPad. Cancel stays while the app transcribes. Cancel and
/// Done are a ✕ and a ✓ with no words, so the waveform has the room (#282). Tapping the microphone opens an inline
/// picker to switch inputs without stopping the recording (#248).
final class RecordingPanel: UIView {
  private static let stripButtonHeight: CGFloat = 44
  static let stripHeight = stripButtonHeight + 20  // room for the controls plus 10 pt above and below
  let isCompact: Bool

  var onStop: (() -> Void)?
  var onCancel: (() -> Void)?
  /// Reads the dictation state now; checked once a second while the panel is up.
  var liveState: (() -> DictationState?)?
  var liveProgress: (() -> DictationProgress?)?
  private var progress: DictationProgress?
  private var announced: String?
  private var announcementRequest: String?
  /// The waveform's levels and the microphone's name: the keyboard's own while it records by itself (#243), else
  /// what the app writes to the App Group.
  var levelsSource: (() -> [Float]?)?
  /// When the recording shown began, if known; otherwise the strip counts from when it appeared.
  var listeningSinceSource: (() -> Date?)?
  var microphoneSource: (() -> Microphone?)?
  /// Reads the stored microphone choice so the picker highlights it (#248).
  var microphoneChoiceSource: (() -> MicrophoneChoice)?
  /// The user picked a microphone from the inline picker (#248).
  var onChooseMicrophone: ((MicrophoneChoice) -> Void)?
  /// The inline picker opened or closed: the keyboard resizes its compact strip to hold it (#248).
  var onPickerToggle: (() -> Void)?
  /// False when the keyboard lacks Full Access and cannot change App Group settings.
  var canChooseMicrophone = true { didSet { refreshMicrophone(force: true) } }
  /// The state read through liveState changed without a notification (the app quit or crashed).
  var onStateChange: ((DictationState) -> Void)?
  /// The control VoiceOver lands on when the panel appears.
  var focusTarget: UIView { state == .listening ? done : status }

  /// True while the inline microphone picker is open (#248).
  private(set) var pickerOpen = false
  /// Height of the compact iPhone strip: 64 pt normally, 112 pt while the inline mic picker is open (#248).
  var preferredCompactHeight: CGFloat {
    pickerOpen ? Self.stripHeight + MicrophonePickerStrip.height : Self.stripHeight
  }

  private let wave = CAShapeLayer()
  private let status = UILabel()
  /// Tappable microphone button while listening ("iPhone Microphone", "AirPods Pro"): top right on iPad, under
  /// the timer in the iPhone's strip (#282, #248).
  let mic = UIButton(type: .system)
  let pickerStrip: MicrophonePickerStrip
  private var shownMicrophone: Microphone?
  private var shownChoice: MicrophoneChoice?
  private var shownPickerOpen = false
  private let dot = UIView()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let cancel = UIButton(type: .system)
  private let done = UIButton(type: .system)
  private var timer: Timer?
  private var started = Date()
  /// When Done was tapped (or the wait was first shown): the wait after it ticks from here, and the
  /// controller reads it once the text is in, for "Done in 1.4 s".
  private(set) var stoppedAt: Date?
  private var levels: [Float] = []
  private(set) var state: DictationState = .idle
  private var ticks = 0
  /// The iPad's bottom row of keys, in this view's coordinates.
  private var bottomRow: CGRect = .zero
  /// UI tests: a made-up waveform instead of the app's levels file.
  var preview = false

  init(isCompact: Bool) {
    self.isCompact = isCompact
    self.pickerStrip = MicrophonePickerStrip(isPad: !isCompact)
    super.init(frame: .zero)
    backgroundColor = .clear  // the keyboard's glass, as behind the keys (the controller hides the keys)
    wave.fillColor = UIColor.label.cgColor
    layer.addSublayer(wave)
    status.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
    status.textColor = .secondaryLabel
    status.accessibilityIdentifier = "v2t.recording.status"
    mic.contentHorizontalAlignment = isCompact ? .leading : .trailing
    mic.titleLabel?.lineBreakMode = .byTruncatingTail
    mic.accessibilityIdentifier = "v2t.recording.mic"
    mic.addAction(UIAction { [weak self] _ in self?.togglePicker() }, for: .touchUpInside)
    pickerStrip.isHidden = true
    pickerStrip.onChoose = { [weak self] choice in
      guard let self else { return }
      self.setPickerOpen(false)
      self.onChooseMicrophone?(choice)
      self.refreshMicrophone(force: true)
    }
    dot.backgroundColor = .systemRed
    dot.layer.cornerRadius = 4
    spinner.hidesWhenStopped = true
    for v in [status, mic, dot, spinner, cancel, done, pickerStrip] as [UIView] { addSubview(v) }

    done.configuration = Self.icon("checkmark", background: .systemBlue, foreground: .white)
    done.accessibilityLabel = "Done"
    done.accessibilityIdentifier = "v2t.recording.done"
    done.addAction(UIAction { [weak self] _ in
      self?.stoppedAt = Date()  // the tap itself, before the app hears of it
      self?.onStop?()
    }, for: .touchUpInside)
    cancel.configuration = Self.icon("xmark", background: Palette.key, foreground: .label)
    cancel.accessibilityLabel = "Cancel"
    cancel.accessibilityIdentifier = "v2t.recording.cancel"
    cancel.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  /// A round button with one symbol and no title.
  static func icon(_ symbol: String, background: UIColor, foreground: UIColor) -> UIButton.Configuration {
    var c = UIButton.Configuration.filled()
    c.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .semibold))
    c.baseBackgroundColor = background
    c.baseForegroundColor = foreground
    c.cornerStyle = .capsule
    c.contentInsets = .zero
    return c
  }

  /// On iPad, lay the buttons over the keyboard's `bottomRow`; on iPhone, put them in the strip.
  /// `stoppedAt` carries an earlier stop time when reopening in a waiting state for the same request (#170).
  func show(_ state: DictationState, bottomRow: CGRect, stoppedAt: Date? = nil, request: String = "") {
    if isHidden || state != self.state { started = state == .listening ? listeningSinceSource?() ?? Date() : started }
    // a new recording forgets the last wait; Done's own tap re-shows .listening and must keep its time
    if state == .listening {
      if isHidden || self.state != .listening { self.stoppedAt = nil }
    } else {
      self.stoppedAt = stoppedAt ?? self.stoppedAt ?? Date()
    }
    self.state = state
    progress = state == .transcribing ? liveProgress?() : nil
    if state == .listening || request != announcementRequest { announced = nil }
    announcementRequest = request
    self.bottomRow = bottomRow
    isHidden = false
    let listening = state == .listening
    cancel.isHidden = ![.listening, .transcribing, .cleaningUp].contains(state)
    done.isHidden = !listening
    dot.isHidden = !listening
    mic.isHidden = !listening
    if !listening { setPickerOpen(false) }
    refreshMicrophone(force: true)
    if listening { spinner.stopAnimating() } else { spinner.startAnimating() }
    if timer == nil {
      timer = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.tick() }
      }
    }
    tick()
    setNeedsLayout()
  }

  func hide() {
    isHidden = true
    stoppedAt = nil  // the controller took it before hiding; a later wait (the app hand-off) starts afresh
    setPickerOpen(false)
    stopTimer()
    levels = []
    state = .idle
    if announcementRequest?.isEmpty != false { announced = nil }
  }

  func togglePicker() {
    guard state == .listening, canChooseMicrophone else { return }
    setPickerOpen(!pickerOpen)
  }

  func setPickerOpen(_ open: Bool) {
    let next = open && state == .listening && canChooseMicrophone
    guard next != pickerOpen else { return }
    pickerOpen = next
    pickerStrip.isHidden = !next
    if next { pickerStrip.selected = currentChoice }
    refreshMicrophone(force: true)
    setNeedsLayout()
    onPickerToggle?()
  }

  private var currentChoice: MicrophoneChoice {
    microphoneChoiceSource?() ?? Settings.shared.microphoneChoice
  }

  /// Stops the 30 Hz UI timer when the keyboard disappears or the view leaves its window so it never leaks or
  /// polls `dictation-levels.bin` off-screen; `show()` restarts it when the keyboard reappears.
  func stopTimer() {
    timer?.invalidate()
    timer = nil
  }

  override func willMove(toWindow newWindow: UIWindow?) {
    super.willMove(toWindow: newWindow)
    if newWindow == nil { stopTimer() }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // A multiline label's sizeToFit wraps at its previous width (often just the recording timer).
    // Measure the explicit update line break at full width before reserving room for Cancel.
    status.bounds.size = status.intrinsicContentSize
    if isCompact { layoutStrip(); return }
    let side: CGFloat = 12
    dot.frame = CGRect(x: side + 4, y: 18, width: 8, height: 8)
    status.frame.origin = CGPoint(x: dot.isHidden ? side + 4 : dot.frame.maxX + 6, y: 22 - status.frame.height / 2)
    mic.sizeToFit()
    let micWidth = min(mic.frame.width, max(0, bounds.width - status.frame.maxX - 2 * side - 8))
    let micHeight = max(28, mic.frame.height)
    mic.frame = CGRect(x: bounds.maxX - side - 4 - micWidth, y: 22 - micHeight / 2, width: micWidth, height: micHeight)
    let pickerW = min(360, max(0, bounds.width - 2 * side))
    pickerStrip.frame = CGRect(x: bounds.maxX - side - pickerW, y: 40, width: pickerW, height: MicrophonePickerStrip.height)
    spinner.center = CGPoint(x: bounds.midX, y: (bottomRow.minY > 0 ? bottomRow.midY : bounds.maxY - 30))
    let row = bottomRow.height > 0 ? bottomRow : CGRect(x: 3, y: bounds.maxY - 50, width: bounds.width - 6, height: 42)
    let cw = (row.width - 2 * side) * 0.32
    cancel.frame = CGRect(x: row.minX + side, y: row.minY - 3, width: cw, height: row.height + 6)
    done.frame = CGRect(x: cancel.frame.maxX + 10, y: row.minY - 3, width: row.maxX - side - cancel.frame.maxX - 10, height: row.height + 6)
    let top: CGFloat = pickerOpen ? 40 + MicrophonePickerStrip.height + 6 : 40
    let bottom = (bottomRow.minY > 0 ? bottomRow.minY : bounds.maxY - 56) - 14
    drawWave(in: CGRect(x: side, y: top, width: bounds.width - 2 * side, height: max(0, bottom - top)))
  }

  private func layoutStrip() {
    let side: CGFloat = 12, gap: CGFloat = 8, size = Self.stripButtonHeight
    let stripMidY = Self.stripHeight / 2
    let y = stripMidY - size / 2
    done.frame = CGRect(x: bounds.maxX - side - size, y: y, width: size, height: size)
    cancel.frame = CGRect(x: (done.isHidden ? bounds.maxX - side : done.frame.minX - gap) - size, y: y, width: size, height: size)
    mic.sizeToFit()
    // the timer, and under it the tappable microphone while listening; the waveform takes the rest of the strip
    let twoLines = !mic.isHidden && mic.attributedTitle(for: .normal) != nil
    let statusY = twoLines ? stripMidY - status.frame.height : stripMidY - status.frame.height / 2
    dot.frame = CGRect(x: side, y: statusY + status.frame.height / 2 - 4, width: 8, height: 8)
    let statusX = dot.isHidden ? side : dot.frame.maxX + 6
    let spinnerWidth = spinner.isAnimating ? spinner.bounds.width + gap : 0
    status.frame = CGRect(x: statusX, y: statusY,
                          width: min(status.frame.width, max(0, cancel.frame.minX - gap - spinnerWidth - statusX)),
                          height: status.frame.height)
    spinner.center = CGPoint(x: status.frame.maxX + gap + spinner.bounds.width / 2, y: stripMidY)
    let micWidth = min(mic.frame.width, 165)
    let micHeight = max(24, mic.frame.height)
    mic.frame = CGRect(x: side, y: stripMidY, width: micWidth, height: micHeight)
    let waveX = max(status.frame.maxX, twoLines ? mic.frame.maxX : 0) + gap + 4
    let waveWidth = max(0, cancel.frame.minX - gap - waveX)
    drawWave(in: done.isHidden ? .zero : CGRect(x: waveX, y: stripMidY - 14, width: waveWidth, height: 28))
    pickerStrip.frame = CGRect(x: 0, y: Self.stripHeight, width: bounds.width, height: MicrophonePickerStrip.height)
  }

  private func tick() {
    ticks += 1
    if !preview, ticks % 30 == 0, let live = liveState?(), live != state {
      onStateChange?(live)
      return
    }
    if ticks % 30 == 0 {
      refreshMicrophone()  // the input can change mid-dictation (a headset plugged in)
      if state == .transcribing { progress = liveProgress?() }  // recover a missed Darwin notification
    }
    if state == .listening {
      if preview { levels = Self.fakeLevels(Date().timeIntervalSince(started)) } else if let read = levelsSource?() ?? DictationChannel.readLevels() { levels = read }
      let s = Int(Date().timeIntervalSince(started))
      status.numberOfLines = 1
      status.text = String(format: "%d:%02d", s / 60, s % 60)
      status.accessibilityLabel = nil
      status.accessibilityValue = nil
    } else {
      let now = Date()
      let label = progress?.label(at: now) ?? state.waitingLabel
      let since: Date?
      switch progress {
      case .transcribing(let start): since = start
      case .loading, .finishing: since = nil
      case nil: since = stoppedAt  // cleanup or an older app
      }
      let elapsed = since.map { now.timeIntervalSince($0) }
      status.numberOfLines = label.contains("\n") ? 2 : 1
      status.text = elapsed.map { state.waitingLabel(elapsed: $0) } ?? label
      status.accessibilityLabel = label
      status.accessibilityValue = elapsed.map { DictationState.seconds($0, locale: .current) }
      if !label.isEmpty, label != announced {
        announced = label
        UIAccessibility.post(notification: .announcement, argument: label)
      }
    }
    setNeedsLayout()
  }

  /// Shows the active microphone (or the chosen preference before a route reports) as a tappable button (#248).
  func refreshMicrophone(force: Bool = false) {
    guard !mic.isHidden else { return }
    let choice = currentChoice
    let now = preview ? Microphone(name: choice == .connected ? "Connected headset" : "iPhone Microphone")
      : microphoneSource.map { $0() } ?? DictationChannel.readMicrophone(from: Settings.shared.defaults)
    guard force || now != shownMicrophone || choice != shownChoice || pickerOpen != shownPickerOpen else { return }
    shownMicrophone = now
    shownChoice = choice
    shownPickerOpen = pickerOpen
    pickerStrip.selected = choice
    let displayName = now?.name ?? choice.label(isPad: !isCompact)
    let font = UIFont.systemFont(ofSize: 13, weight: .medium)
    let color: UIColor = pickerOpen ? (tintColor ?? .systemBlue) : .secondaryLabel
    let text = NSMutableAttributedString()
    if let image = UIImage(systemName: "mic.fill", withConfiguration: UIImage.SymbolConfiguration(font: font))?
      .withTintColor(color, renderingMode: .alwaysOriginal) {
      text.append(NSAttributedString(attachment: NSTextAttachment(image: image)))
      text.append(NSAttributedString(string: " "))
    }
    text.append(NSAttributedString(string: displayName, attributes: [.font: font, .foregroundColor: color]))
    if canChooseMicrophone,
       let chevron = UIImage(systemName: pickerOpen ? "chevron.up" : "chevron.down",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))?
         .withTintColor(color, renderingMode: .alwaysOriginal) {
      text.append(NSAttributedString(string: " "))
      text.append(NSAttributedString(attachment: NSTextAttachment(image: chevron)))
    }
    mic.setAttributedTitle(text, for: .normal)
    mic.isEnabled = canChooseMicrophone
    mic.accessibilityLabel = "Microphone: \(displayName)"
    mic.accessibilityHint = canChooseMicrophone ? "Choose microphone" : nil
    mic.accessibilityValue = pickerOpen ? "Picker open" : nil
    setNeedsLayout()
  }

  /// Bars 3 pt wide, newest on the right, scrolling left as Voice Memos does; flat while transcribing.
  private func drawWave(in rect: CGRect) {
    let bar: CGFloat = 3, pitch: CGFloat = 6
    guard rect.height > 0, rect.width >= pitch else { wave.path = nil; return }
    let n = Int(rect.width / pitch)
    let recent = state == .listening ? Array(levels.suffix(n)) : []
    let path = UIBezierPath()
    for i in 0..<n {
      let j = i - (n - recent.count)
      let v = j >= 0 ? CGFloat(recent[j]) : 0
      let h = max(bar, v * rect.height)
      let x = rect.minX + CGFloat(i) * pitch
      path.append(UIBezierPath(roundedRect: CGRect(x: x, y: rect.midY - h / 2, width: bar, height: h), cornerRadius: bar / 2))
    }
    atOnce {
      wave.frame = bounds
      wave.fillColor = (state == .listening ? UIColor.label : UIColor.tertiaryLabel).resolvedColor(with: traitCollection).cgColor
      wave.path = path.cgPath
    }
  }

  /// Speech-like levels for UI-test screenshots: syllables of varied loudness with short pauses.
  static func fakeLevels(_ t: TimeInterval) -> [Float] {
    let n = DictationChannel.levelHistory
    return (0..<n).map { i in
      let x = t * 20 - Double(n - 1 - i)
      let syllable = abs(sin(x * 0.55)) * (0.55 + 0.45 * sin(x * 0.13 + 1))
      let pause = sin(x * 0.07) > 0.85 ? 0.08 : 1
      return Float(max(0.04, min(1, syllable * pause + 0.05 * sin(x * 3.1))))
    }
  }
}
