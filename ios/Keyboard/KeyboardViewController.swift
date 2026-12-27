import OSLog
import UIKit
import V2TKeyboardCore
import V2TSpeech

let latencyLog = Logger(subsystem: "es.luischav.v2t.keyboard", category: "latency")

/// The v2t keyboard: Apple-style typing (tap, swipe, autocorrect, suggestions) plus a mic key that hands
/// recording to the v2t app, which transcribes on the device and sends the text back.
final class KeyboardViewController: UIInputViewController, KeyboardViewDelegate {
  private var language: KeyboardLanguage = .english
  private var engine: TypingEngine!
  /// Reloads the words autocorrect leaves alone when the app's iCloud sync downloads some while the keyboard is
  /// open, as a background push lets it do; the keyboard also reloads them each time it appears.
  private var syncObserver: DarwinObserver?
  /// Reloads or clears the on-device personal word/pair counts when the app toggles the switch or taps Reset (#191).
  private var personalObserver: DarwinObserver?
  private var personalModel: PersonalLanguageModel?
  private let personalQueue = DispatchQueue(label: "v2t.personal-model", qos: .utility)
  /// The app the keyboard types into going to the background (#273): its view may not disappear first.
  private var hostObserver: NSObjectProtocol?
  private var powerObservers: [NSObjectProtocol] = []
  private var proxy: ProxyAdapter!
  /// The opt-in debug log (#162), while the app's switch is on.
  private var debugLog: KeyboardDebugLog?
  /// Why the log is paused in this field ("password", "one-time-code", "card"), nil while it records.
  private var debugSkip: String?
  /// The bar as last logged, so only changes are written.
  private var loggedBar: [String] = []
  /// The fields a dictation or an entry of My details went into: from then on the log keeps no text read back from
  /// them (the text before the cursor, the bar's words, picked words), since that text holds those words.
  private var dictatedFields = Set<UUID>()
  /// A key was typed since the keyboard opened or the host app changed the text or moved the cursor. Until then
  /// the bar's words come from text the keyboard did not type (a dictation before the keyboard reopened, a paste),
  /// so they are not recorded.
  private var typedSinceHost = false
  /// True while nothing read back from the current field may be logged.
  private var fieldRedacted: Bool {
    !typedSinceHost || engine.holdsReadBackText || documentID.map(dictatedFields.contains) ?? false || fillingDetail
  }
  /// An entry of My details is going in: the log records its length only, even in a field with no identifier.
  private var fillingDetail = false
  /// The field's identifier, nil while the keyboard closes. Swift declares `documentIdentifier` non-optional, but
  /// iOS hands back nil then, and reading it straight crashes the keyboard (as the debug log UI test found).
  private var documentID: UUID? { (textDocumentProxy as? NSObject)?.value(forKey: "documentIdentifier") as? UUID }
  private var decoders: [SwipeDecoder] = []
  /// Which keys start a dictation, from Settings › Keyboard.
  private var dictationKeys = DictationKeys.inUse
  private var keyboardView: KeyboardView!
  private let bar = SuggestionBar()
  private let panel = RecordingPanel(isCompact: UIDevice.current.userInterfaceIdiom == .phone)
  /// The user cancelled the current dictation: it shows no panel while it is still listening or transcribing;
  /// cleared once the app is idle again.
  private var cancelled = false
  /// Tracks when Done was tapped (keyed on the request id) and the "Done in" duration until the panel hides (#170).
  private var waitTimer = DictationWaitTimer()
  private var heightConstraint: NSLayoutConstraint?
  private var keysHeightConstraint: NSLayoutConstraint?
  private let haptics = UIImpactFeedbackGenerator(style: .light)
  /// Space turning into the dictation key under a held finger: heavier than a key's tap, to be told from it unseen.
  private let holdHaptic = UIImpactFeedbackGenerator(style: .medium)
  private let decodeQueue = DispatchQueue(label: "v2t.swipe", qos: .userInteractive)
  /// Bumped by every edit, cursor move or host change: a swipe still decoding when it moves is dropped, so its
  /// word never lands in another place or after a later key.
  private var inputEpoch = 0
  /// True while the engine edits the document, so our own edits don't trigger a resync.
  private var engineEditing = false
  private lazy var dictation = DictationClient(controller: self)
  /// The speech model inside the keyboard (#243), loaded once per keyboard process and kept across opens.
  private static var speech: SpeechLoader?
  /// The keyboard's own microphone, a hidden web view (#243).
  private var webCapture: WebAudioCapture?
  /// Made when the emoji key is tapped, dropped when the panel closes.
  private var emojiPanel: EmojiPanel?
  /// Contact names and no-shortcut phrases from the system's supplementary lexicon.
  private var systemWords = Set<String>()
  /// Open while the user searches emoji: the keys type into it instead of the document.
  private var emojiSearch: EmojiSearchBar? { didSet { searchShift = false; syncSpace() } }
  /// Emoji search's own one-tap shift.
  private var searchShift = false
  /// The emoji keywords by language, memory-mapped: the bar's emoji and emoji search.
  private let emojiIndexes: [String: EmojiIndex] = Dictionary(uniqueKeysWithValues: KeyboardLanguage.allCases.compactMap { l in
    Bundle.main.url(forResource: "emoji-keywords-\(l.rawValue)", withExtension: "txt").flatMap { try? EmojiIndex(contentsOf: $0) }.map { (l.rawValue, $0) }
  })
  /// The emoji with skin tones (EmojiData.toned), read from the panel's data the first time the bar or emoji
  /// search offers an emoji, so they come in the tone the user picked.
  private lazy var tonedEmoji: [String: Emoji] = EmojiData.toned(EmojiStore.categories())
  private var barHeightConstraint: NSLayoutConstraint?
  /// The suggestion bar's height, taller while emoji search uses its place, and by the search field's row while
  /// the emoji panel covers it (more while the panel browses every emoji).
  private var barHeight: CGFloat {
    if emojiSearch != nil { return EmojiSearchBar.height }
    if keyboardView.layout.field.isPad, detailsKind == nil, emojiPanel == nil { return 0 }  // Apple's number pad has no bar
    return emojiPanel == nil ? SuggestionBar.height : SuggestionBar.height + EmojiPanel.searchHeight + emojiBrowseHeight
  }

  /// What the expanded emoji panel adds to the keyboard's height (#384).
  private var emojiBrowseHeight: CGFloat {
    guard let p = emojiPanel, p.expanded else { return 0 }
    let screen = view.window?.windowScene?.screen.bounds.height ?? 0
    return EmojiPanel.browseExtra(panel: SuggestionBar.height + EmojiPanel.searchHeight + keyboardView.layout.height, screenHeight: screen)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    language = Settings.shared.layoutLanguage
    let lexicons = Settings.shared.suggestionLanguages.compactMap { LexiconStore.load($0) }
    let layout = makeLayout(width: max(320, view.bounds.width), page: .letters)
    proxy = ProxyAdapter(self)
    engine = TypingEngine(proxy: proxy, suggester: Suggester(lexicons: lexicons, layout: layout))
    engine.learned = userWords()
    // leaving the app mid-dictation (home, an app switch) can suspend the keyboard without viewDidDisappear: the
    // recording is kept as at Done before iOS suspends or ends the keyboard (#273)
    hostObserver = NotificationCenter.default.addObserver(forName: .NSExtensionHostDidEnterBackground, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.dictation.hostLeft()
        self?.flushPersonalModel(wait: false)
      }
    }
    // Low Power Mode and heat can each hold the screen at 60 Hz: the log says when either changes mid-session
    powerObservers = ([.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] as [Notification.Name]).map {
      NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.dlog("power", Self.powerFields()) }
      }
    }
    syncObserver = DictationChannel.observe(DictationChannel.dictionarySynced) { [weak self] in
      guard let self else { return }
      engine.learned = userWords()
      refresh()
    }
    personalObserver = DictationChannel.observe(PersonalLanguageStore.changedNotification) { [weak self] in
      guard let self else { return }
      engine.discardPendingPersonal()
      applyPersonalLearning(reload: true)
      refresh()
    }
    engine.onLearn = { Settings.shared.learn($0) }
    engine.onPersonalRecord = { [weak self] in
      guard let self, let model = self.personalModel, model.pendingWrites >= PersonalLanguageStore.flushEveryWords,
            let dir = PersonalLanguageStore.groupDirectory else { return }
      self.personalQueue.async { _ = model.flush(to: dir) }
    }
    // a word you keep that no word list knows ("marimo") becomes a v2t dictionary term, for dictation too
    engine.onNewWord = { [weak self] word in
      guard (try? PersonalDictionary().addTerm(word)) != nil else { return }  // already there, or the App Group is closed
      self?.bar.showNotice(Self.addedLabel(word))
    }
    engine.emojiIndexes = emojiIndexes
    engine.emojiShown = { [weak self] e in self.flatMap { EmojiStore.shown([e], toned: $0.tonedEmoji).first } ?? e }
    decoders = lexicons.map { SwipeDecoder(lexicon: $0, layout: layout) }

    // no background of our own: the system's keyboard glass shows through around and behind the keys, as it
    // does behind Apple's keyboard (an opaque fill sat inside the glass as a lighter or darker box, #111)
    view.backgroundColor = .clear
    // iOS disables its own dictation key (the mic below the keyboard on Face ID iPhones): v2t's mic key dictates
    hasDictationKey = true
    keyboardView = KeyboardView(layout: layout, spaceDictates: dictationKeys.holdsSpace)
    keyboardView.delegate = self
    keyboardView.clipsToBounds = false
    bar.onPick = { [weak self] word, slot in
      guard let self else { return }
      guard !barIsStale else { return refreshBar() }  // the word tapped was for the text before the last key
      let emoji = engine.emojiSuggestion == word
      dlog("pick", [.init("slot", .i(slot))] + (fieldRedacted ? [] : [.init("word", .s(word))]) + [.init("emoji", .b(emoji))])
      edit("pick") { $0.pick(word) }
      if emoji { EmojiStore.record(word, toned: tonedEmoji) }  // the bar's emoji joins the panel's recents
    }
    bar.onDismiss = { [weak self] in self?.dismissKeyboard() }
    bar.onHistory = { [weak self] in self?.showHistory(true) }
    bar.showsHistory = true
    bar.onStrip = { [weak self] in self?.showHistory(true, ready: true) }
    bar.onDetail = { [weak self] i in self?.fillDetail(i) }
    bar.showsDismiss = !layout.form.isPad
    panel.onStop = { [weak self] in
      guard let self else { return }
      waitTimer.stopTapped(requestId: dictation.requestId, at: panel.stoppedAt ?? Date())
      dictation.toggle()
    }
    panel.onCancel = { [weak self] in
      guard let self else { return }
      cancelled = true  // the keys come straight back; its transcription is not typed
      waitTimer.reset()
      dictation.cancel()
      showDictation(dictation.state)  // also restores the keys if cancel raced a completed dictation
    }
    // the app may end without another notification (quit or crashed): the panel checks the heartbeat itself
    panel.liveState = { [weak self] in self?.dictation.state }
    panel.levelsSource = { [weak self] in self?.dictation.levels() }
    panel.listeningSinceSource = { [weak self] in self?.dictation.listeningSince() }
    panel.microphoneSource = { [weak self] in self?.dictation.microphone() }
    panel.microphoneChoiceSource = { [weak self] in self?.dictation.microphoneChoice ?? .iPhone }
    panel.onChooseMicrophone = { [weak self] choice in
      guard let self else { return }
      self.dlog("mic-choice", [.init("choice", .s(choice.rawValue)), .init("from", .s("recording"))])
      self.dictation.chooseMicrophone(choice)
      self.panel.refreshMicrophone(force: true)
    }
    panel.onPickerToggle = { [weak self] in self?.updateHeight() }
    dictation.onNotice = { [weak self] in self?.bar.showNotice($0) }
    panel.onStateChange = { [weak self] state in self?.showDictation(state) }
    panel.isHidden = true
    for v in [bar, keyboardView!, panel] as [UIView] {
      v.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(v)
    }
    view.bringSubviewToFront(keyboardView)
    stray.keys = keyboardView
    stray.onStray = { [weak self] p, hit in self?.dlog("stray", [.init("p", .pt(p)), .init("in", .s(hit))]) }
    stray.onLost = { [weak self] p, cancelled, holders, generation in
      self?.dlog("lost", [.init("p", .pt(p)), .init("cancelled", .b(cancelled)), .init("by", .s(holders.joined(separator: " ")))],
                 generation: generation)
    }
    stray.onTouch = { [weak self] c, generation in
      self?.dlog("touch", [.init("ms", .d((c.ended - c.began) * 1000)), .init("radius", .d(c.radius)), .init("cancelled", .b(c.cancelled)),
                           .init("reached", c.reached.map { .b($0) } ?? .null)], at: c.ended, generation: generation)
    }
    view.addGestureRecognizer(stray)
    view.bringSubviewToFront(panel)  // the recording view covers the keys (key previews draw outside them)
    let h = view.heightAnchor.constraint(equalToConstant: SuggestionBar.height + layout.height)
    h.priority = .defaultHigh
    heightConstraint = h
    barHeightConstraint = bar.heightAnchor.constraint(equalToConstant: SuggestionBar.height)
    let kh = keyboardView.heightAnchor.constraint(equalToConstant: layout.height)
    keysHeightConstraint = kh
    NSLayoutConstraint.activate([
      h, kh,
      bar.topAnchor.constraint(equalTo: view.topAnchor),
      bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      barHeightConstraint!,
      keyboardView.topAnchor.constraint(equalTo: bar.bottomAnchor),
      keyboardView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      keyboardView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      panel.topAnchor.constraint(equalTo: view.topAnchor),
      panel.bottomAnchor.constraint(equalTo: panel.isCompact ? view.bottomAnchor : keyboardView.bottomAnchor),
      panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
    dictation.onText = { [weak self] text in
      guard let self else { return }
      // the log keeps a dictation's length, not its words: History already holds them, in the app
      dlog("dictation", [.init("chars", .i(text.count)), .init("words", .i(text.split(whereSeparator: \.isWhitespace).count))])
      logLocalDictation()
      if let id = documentID { dictatedFields.insert(id) }
      edit("dictation") { $0.insertFinished(text) }
      waitTimer.textArrived(requestId: dictation.requestId, cancelled: cancelled)
      if !cancelled { readyAfter = true }  // the keyboard stays on the mic for the next one (#282)
      if panel.isHidden { enterReadyIfNeeded() }  // otherwise once the panel closes
      showDoneIn()
    }
    dictation.onState = { [weak self] state in self?.showDictation(state) }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    reloadSettings()
    applyDebugLog()
    applyTraits()
    engine.resync()
    refresh()
    emojiPanel?.reload()  // the default skin tone may have changed in the app meanwhile
    emojiSearch?.refresh()
    dictation.attach()
    panel.canChooseMicrophone = hasFullAccess || Settings.shared.previewRecording != nil
    if Settings.shared.keyboardOpensOnLetters { opensAsDictation = false }
    // a number field keeps its digits; a dictation on screen, or a strip already up after one, stays as it is
    if Settings.shared.previewRecording == nil, opensAsDictation, !fieldNumeric, panel.isHidden, historyPanel == nil {
      showHistory(true, ready: true)
      historyPanel?.status = "Ready to dictate"
    }
    if let p = Settings.shared.previewRecording {
      if p == "ready" {
        showHistory(true, ready: true)  // UI tests: the keyboard as it stays after a dictation (#282)
        historyPanel?.status = DictationState.doneLabel(elapsed: 1.4)
      } else if p == "done" {
        bar.showNotice(DictationState.doneLabel(elapsed: 1.4), for: 600)  // UI tests: the bar once the text is in
      } else if p != Settings.previewWhenAsked {
        panel.preview = true
        showDictation(DictationState(rawValue: p).flatMap { $0 == .listening ? nil : $0 } ?? .listening)
      }
    }
    // tells the app's setup list the keyboard is on with Full Access; without it the keyboard cannot write here
    if hasFullAccess { Settings.shared.keyboardFullAccessSeen = Date() }
    else { DictationChannel.post(DictationChannel.keyboardLacksFullAccess) }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    releaseEdgeTouches()
    view.window?.addGestureRecognizer(stray)  // from the view: the window is the first to see a touch
    #if targetEnvironment(simulator)
    if let key = Settings.shared.plantedLostTouch { keyboardView.addGestureRecognizer(TouchThief(key: key)) }
    #endif
    if hasFullAccess {
      haptics.prepare()  // the first key's tap comes with the key too
      if dictationKeys.holdsSpace { holdHaptic.prepare() }
    }
    setUpLocalDictation()
  }

  /// iOS holds back touches within about 30 pt of the screen's left and right edges while its own edge gestures
  /// decide whether a swipe is starting, so q, a, p, l, delete and 123 act late: a debug log from an iPhone 17 Pro
  /// (build 123) has delete acting 96 ms after the touch there against 19 ms elsewhere, and character keys 38 ms
  /// after the lift against 20 ms. The recognisers that hold the touches sit on the keyboard's window; told not
  /// to delay them, they still recognise their own swipes. The log's `edge-gates` line says how many there were
  /// (`recognisers` -1 or 0 means iOS holds the touches somewhere this process cannot reach), and kb_log_report.py's touch delivery
  /// shows whether the delay went.
  private func releaseEdgeTouches() {
    let gates = view.window?.gestureRecognizers?.filter(\.delaysTouchesBegan) ?? []
    gates.forEach { $0.delaysTouchesBegan = false }
    dlog("edge-gates", [.init("recognisers", .i(view.window?.gestureRecognizers?.count ?? -1)), .init("released", .i(gates.count))])
  }

  /// The bar's note when a word kept on the keyboard goes into the v2t dictionary, which dictation spells from too.
  static func addedLabel(_ word: String) -> String { "Added “\(word)” to your dictionary" }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    flushPersonalModel(wait: true)
    showHistory(false)  // it opens with the dictations as they are then
    dictation.detach()
    panel.stopTimer()
    webCapture?.tearDown()
    frameProbe.stop()
    keyboardView.frameBoost.stop()
    view.addGestureRecognizer(stray)  // off the window, which outlives this keyboard
    dlog("disappear")
    debugLog?.flush(wait: true)  // iOS may end a closed keyboard before a queued write runs
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let current = keyboardView.layout, wanted = makeLayout(width: view.bounds.width, page: current.page)
    if view.bounds.width > 0, abs(current.width - view.bounds.width) > 0.5 || current.form != wanted.form || current.metrics != wanted.metrics
      || current.field != wanted.field || current.nextKeyboardKey != wanted.nextKeyboardKey {
      refresh(page: current.page)
    }
  }

  /// The full keyboard on a 13-inch iPad, the iPad keyboard on other iPads (not their phone-sized floating
  /// keyboard), taller in landscape; the iPhone keyboard everywhere else, lower in landscape on an iPhone and with the
  /// field's own keys.
  private func makeLayout(width: CGFloat, page: KeyboardPage) -> KeyboardLayout {
    let iPad = traitCollection.userInterfaceIdiom == .pad
    var landscape = width > (iPad ? 1100 : 500), shortSide = width
    if let screen = view.window?.windowScene?.screen {
      landscape = screen.bounds.width > screen.bounds.height
      shortSide = min(screen.bounds.width, screen.bounds.height)
    }
    let form = KeyboardForm.choose(isPad: iPad, width: width, screenShortSide: shortSide)
    // iOS draws its own globe below the keyboard on Face ID iPhones; the emoji key then takes our globe's slot
    return KeyboardLayout(width: width, page: page, language: language, form: form, landscape: landscape && form.isPad == iPad,
                          currency: Locale.current.currencySymbol, nextKeyboardKey: Settings.shared.previewGlobeKey ?? needsInputModeSwitchKey, micKey: dictationKeys.mic,
                          field: keysField, region: Locale.current.region?.identifier, decimalSeparator: Locale.current.decimalSeparator)
  }

  /// What the keys follow: the field, or letters and a space bar while emoji search owns them.
  private var keysField: KeyboardField { emojiSearch == nil ? field : .standard }

  static func field(_ type: UIKeyboardType) -> KeyboardField {
    switch type {
    case .emailAddress: .email
    case .URL: .web
    case .webSearch: .webSearch
    case .twitter: .twitter
    case .numberPad, .asciiCapableNumberPad: .numberPad
    case .decimalPad: .decimalPad
    default: .standard
    }
  }

  /// Words autocorrect never changes: the ones the user kept, v2t's dictionary and the system's (contact
  /// names, phrases in Text Replacement with no shortcut).
  private func userWords() -> Set<String> {
    Settings.shared.learnedWords.union(PersonalDictionary().autocorrectExclusions).union(systemWords)
  }

  /// The app may have changed the layout language, the suggestion languages or the learned words.
  /// The user's text replacements and contact names, as Apple's keyboard uses them (UILexicon). Asked for
  /// each time the keyboard appears, so a replacement changed in Settings meanwhile applies.
  private func loadSystemLexicon() {
    // iOS calls this on its XPC reply queue, not the main thread: a main-actor closure here crashes the keyboard
    // the moment it opens (Swift's isolation check), so everything happens in a hop to main
    requestSupplementaryLexicon { @Sendable [weak self] lexicon in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self else { return }
          let entries = lexicon.entries.map { (input: $0.userInput, text: $0.documentText) }
          let (replacements, words) = TypingEngine.systemLexicon(entries)
          self.engine.replacements = replacements
          self.systemWords = words
          self.engine.learned = self.userWords()
          self.refresh()
        }
      }
    }
  }

  private func reloadSettings() {
    loadSystemLexicon()
    let settings = Settings.shared
    myDetails = MyDetails.load(from: settings.defaults)
    engine.learned = userWords()
    applyPersonalLearning(reload: true)
    let keys = DictationKeys.inUse, keysChanged = keys != dictationKeys
    dictationKeys = keys
    let wanted = settings.suggestionLanguages.map(\.rawValue)
    if settings.layoutLanguage != language || engine.suggester.lexicons.map(\.language) != wanted {
      language = settings.layoutLanguage
      let lexicons = settings.suggestionLanguages.compactMap { LexiconStore.load($0) }
      engine.replaceLayout(with: Suggester(lexicons: lexicons, layout: keyboardView.layout))
      relayout(page: .letters)
    } else if keysChanged {
      relayout(page: keyboardView.layout.page)
    }
  }

  /// Holding space dictates when that is on, except in emoji search, where the mic key does nothing.
  private func syncSpace() {
    keyboardView.spaceDictates = dictationKeys.holdsSpace && emojiSearch == nil
  }

  /// Connects or detaches the on-device personal word/pair store according to Full Access and the app's switch (#191).
  private func applyPersonalLearning(reload: Bool) {
    let on = hasFullAccess && Settings.shared.personalLearningEnabled
    guard on, let dir = PersonalLanguageStore.groupDirectory else {
      engine.suggester.personal = nil
      engine.recordPersonal = false
      engine.discardPendingPersonal()
      if let model = personalModel, let dir = hasFullAccess ? PersonalLanguageStore.groupDirectory : nil {
        // Persist any pending counts before releasing; if a write fails, keep the detached model so re-enabling
        // retries instead of losing unpersisted counts.
        personalQueue.sync { model.sync(with: dir) }
        if model.pendingWrites == 0 { personalModel = nil }
      } else {
        personalModel = nil
      }
      return
    }
    let model = personalModel ?? PersonalLanguageModel()
    if personalModel == nil {
      personalQueue.sync { model.load(from: dir) }
      personalModel = model
    } else if reload {
      personalQueue.sync { model.sync(with: dir) }
    }
    engine.suggester.personal = model
    engine.recordPersonal = Self.unloggedReason(textDocumentProxy) == nil
  }

  private func flushPersonalModel(wait: Bool) {
    engine.flushPersonal()
    guard let model = personalModel, let dir = PersonalLanguageStore.groupDirectory else { return }
    if wait {
      // Drain any in-flight async flush and flush remaining/restored deltas before the extension disappears.
      personalQueue.sync {
        if model.pendingWrites > 0 { _ = model.flush(to: dir) }
      }
    } else if model.pendingWrites > 0 {
      personalQueue.async { _ = model.flush(to: dir) }
    }
  }

  /// Change the keys only. The caller refreshes suggestions once the edit and layout are both final.
  private func relayout(page: KeyboardPage) {
    let layout = makeLayout(width: view.bounds.width, page: page)
    dlog("page", [.init("page", .s("\(page)")), .init("form", .s("\(layout.form)")), .init("width", .d(Double(layout.width)))])
    keyboardView.setLayout(layout)
    syncSpace()
    bar.showsDismiss = !layout.form.isPad
    updateHeight()
    keysHeightConstraint?.constant = layout.height
    if !panel.isCompact, !panel.isHidden { showDictation(panel.state) }  // the iPad buttons follow the bottom row
    syncEmojiPanel()  // the layout language or the keyboard's form may have changed under an open panel
    if page == .letters {
      engine.replaceLayout(with: Suggester(lexicons: engine.suggester.lexicons, layout: layout))
      decoders = engine.suggester.lexicons.map { SwipeDecoder(lexicon: $0, layout: layout) }
    }
  }

  override func textDidChange(_ textInput: UITextInput?) {
    super.textDidChange(textInput)
    latencyLog.debug("host textDidChange engineEditing=\(self.engineEditing, privacy: .public)")
    guard !engineEditing else { return }
    inputEpoch += 1
    applyTraits()
    engine.resync()
    logHost("text")
    lettersIfHostEmptiedField()
    refresh()
  }

  override func selectionDidChange(_ textInput: UITextInput?) {
    super.selectionDidChange(textInput)
    latencyLog.debug("host selectionDidChange engineEditing=\(self.engineEditing, privacy: .public)")
    guard !engineEditing else { return }
    inputEpoch += 1
    engine.resync()
    logHost("selection")
    lettersIfHostEmptiedField()
    refresh()
  }

  // MARK: debug log

  /// Starts or stops the debug log as the app's switch says. The keyboard reads the switch from the App Group,
  /// which iOS opens to it only with Full Access: without it the switch reads off and nothing is recorded. When it
  /// can read the switch but not write there, the log goes to the keyboard's own container instead.
  private func applyDebugLog() {
    // only for an install the app has found may use Debugging: not an App Store build that replaced a TestFlight
    // one with the log on, before v2t is opened (a path compare, no StoreKit call while the keyboard appears)
    let install = DebuggingVisibility.install(of: Bundle.main.bundleURL)
    guard let until = DebuggingVisibility.keyboardLogUntil(settings: .shared, thisInstall: install) else {
      keyboardView.frameBoost.trial = nil
      debugLog?.stop()
      setDebugLog(nil)
      return
    }
    if debugLog == nil {
      let group = hasFullAccess ? KeyboardLogStore.groupDirectory : nil
      let writable = group.map { (try? FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)) != nil } ?? false
      setDebugLog(KeyboardDebugLog(directory: writable ? group! : KeyboardLogStore.localDirectory,
                                   generation: writable ? KeyboardLogStore.generation : nil))
    }
    debugLog?.start(until: until)
    let sooner = FrameTrial.next()
    keyboardView.frameBoost.trial = FrameTrial(view: keyboardView, sooner: sooner)
    dlog("appear", [.init("sooner", .b(sooner)), .init("fullAccess", .b(hasFullAccess)), .init("store", .s(debugLog?.directory == KeyboardLogStore.localDirectory ? "keyboard" : "group")),
                    .init("layout", .s(language.rawValue)), .init("languages", .list(engine.suggester.lexicons.map { .s($0.language) })),
                    .init("width", .d(Double(view.bounds.width))), .init("form", .s("\(keyboardView.layout.form)")),
                    .init("wall", .s(Date().ISO8601Format())),  // anchors the uptime clock, which restarts with the phone
                    // the screen's top rate, and whether this extension may draw above 60 Hz on an iPhone (#237)
                    .init("maxFPS", .i(view.window?.windowScene?.screen.maximumFramesPerSecond ?? -1)),
                    .init("over60", .b(Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool ?? false)),
                    .init("os", .s(UIDevice.current.systemVersion)), .init("model", .s(Recommendation.Device.hardwareModel)),
                    .init("reduceMotion", .b(UIAccessibility.isReduceMotionEnabled))] + Self.powerFields() + [
                    .init("version", .s(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))])
    loggedField = nil  // the field gets its line again, after this one
    typedSinceHost = false
  }

  /// Low Power Mode, the thermal state and the battery: what can hold the screen at 60 Hz whatever the keyboard asks
  /// for. iOS gives a keyboard no public way to tell which app it is typing in (#310's review), so these stand in.
  static func powerFields() -> [LogField] {
    let device = UIDevice.current
    device.isBatteryMonitoringEnabled = true
    let state = switch device.batteryState {
    case .charging: "charging"
    case .full: "full"
    case .unplugged: "unplugged"
    default: "unknown"
    }
    return [.init("lowPower", .b(ProcessInfo.processInfo.isLowPowerModeEnabled)),
            .init("thermal", .s(thermalName(ProcessInfo.processInfo.thermalState))),
            .init("battery", .d(Double(device.batteryLevel))), .init("charging", .s(state))]
  }

  static func thermalName(_ t: ProcessInfo.ThermalState) -> String {
    switch t {
    case .nominal: "nominal"
    case .fair: "fair"
    case .serious: "serious"
    case .critical: "critical"
    @unknown default: "unknown"
    }
  }

  /// The field the log last described, so each field gets one line.
  private var loggedField: UUID?

  private func setDebugLog(_ log: KeyboardDebugLog?) {
    debugLog = log
    keyboardView.debugLog = log
    proxy.log = log
    proxy.redact = { [weak self] in self?.fieldRedacted == true }
    loggedBar = []
    debugSkip = nil
    engine.onEvent = log.map { log in
      { [weak self] event in
        // the words of a field a dictation went into may be dictated ones: the decision is kept, the words not
        if self?.fieldRedacted == true { log.log(event.name, [.init("redacted", .b(true))]); return }
        switch event {
        case .autocorrected(let o, let r): log.log("autocorrect", [.init("from", .s(o)), .init("to", .s(r))])
        case .revertOffered(let o, let r): log.log("revert-offer", [.init("from", .s(o)), .init("to", .s(r))])
        case .reverted(let o, let r, let how): log.log("revert", [.init("from", .s(o)), .init("to", .s(r)), .init("how", .s(how))])
        case .picked(let w, let replaced): log.log("picked", [.init("word", .s(w)), .init("replaced", .s(replaced))])
        case .swiped(let w, let alts): log.log("swiped", [.init("word", .s(w)), .init("alternatives", .list(alts.map { .s($0) }))])
        }
      }
    }
    bar.showsDebugDot = log?.isOn == true && debugSkip == nil
  }

  /// One debug log line, when the log is on; `fields` is only built then.
  private func dlog(_ event: String, _ fields: @autoclosure () -> [LogField] = [], at t: TimeInterval? = nil, generation: Int? = nil) {
    guard let log = debugLog, log.isOn else { return }
    log.log(event, fields(), at: t, generation: generation)
  }

  /// The host changed the text or moved the cursor: how much text is before the cursor, as far as the engine
  /// reads it (TypingContext's last 160 characters), but not the text: it may hold dictated words, and a keyboard
  /// reopened after a dictation has no way to tell (#162).
  private func logHost(_ kind: String) {
    typedSinceHost = false
    dlog("host", [.init("kind", .s(kind)), .init("chars", .i(min(160, (textDocumentProxy.documentContextBeforeInput ?? "").count)))])
  }

  /// Fields the log never records. iOS never shows a third-party keyboard in a secure text field (it swaps in its
  /// own), so these are the fields that ask for a password, a one-time code or card details through their content
  /// type. keyboardType has no password or card value, so it marks nothing on its own.
  static func unloggedReason(_ p: UITextDocumentProxy) -> String? {
    if p.isSecureTextEntry == true { return "secure" }
    guard let type = p.textContentType ?? nil else { return nil }
    switch type {
    case .password, .newPassword: return "password"
    case .oneTimeCode: return "one-time-code"
    case .creditCardNumber, .creditCardSecurityCode, .creditCardExpiration, .creditCardExpirationMonth, .creditCardExpirationYear,
         .creditCardName, .creditCardGivenName, .creditCardMiddleName, .creditCardFamilyName, .creditCardType:
      return "card"
    default: return nil
    }
  }

  /// Pauses the log in a field it must not record, and resumes it after.
  private func applyDebugSkip() {
    guard let log = debugLog else { return }
    let reason = Self.unloggedReason(textDocumentProxy)
    guard reason != debugSkip else { return }
    if let reason {
      log.log("skip", [.init("reason", .s(reason))])  // the last line before the pause: says why, records nothing of the field
      log.suspend(true)
    } else {
      log.suspend(false)
      log.log("resume")
      log.log("power", Self.powerFields())  // a change while the log was paused went unrecorded
    }
    debugSkip = reason
    bar.showsDebugDot = log.isOn
  }

  private func applyTraits() {
    let p = textDocumentProxy
    var t = FieldTraits()
    switch p.autocapitalizationType ?? .sentences {
    case .none: t.capitalization = .none
    case .words: t.capitalization = .words
    case .allCharacters: t.capitalization = .all
    default: t.capitalization = .sentences
    }
    let type = p.keyboardType ?? .default
    t.autocorrect = p.autocorrectionType != .no && ![.URL, .emailAddress, .webSearch, .twitter].contains(type)
    if [.URL, .emailAddress].contains(type) { t.capitalization = .none }
    engine.traits = t
    // Never count words typed in password, one-time-code, payment or secure fields (#191).
    engine.keepsWords = Self.unloggedReason(p) == nil
    let allowPersonal = hasFullAccess && Settings.shared.personalLearningEnabled && engine.keepsWords
    engine.recordPersonal = allowPersonal
    detailsKind = MyDetails.kind(for: p.textContentType ?? nil)
    if !allowPersonal { engine.discardPendingPersonal() }
    applyDebugSkip()
    if let log = debugLog, log.isOn, let id = documentID, id != loggedField {
      loggedField = id
      log.log("field", [.init("keyboardType", .i(type.rawValue)), .init("contentType", .s(p.textContentType??.rawValue ?? "")),
                        .init("autocorrect", .b(t.autocorrect)), .init("capitalization", .s("\(t.capitalization)")),
                        .init("return", .i((p.returnKeyType ?? .default).rawValue))])
    }
    let numeric = [.numberPad, .decimalPad, .numbersAndPunctuation, .phonePad, .asciiCapableNumberPad].contains(type)
    fieldNumeric = numeric
    field = Self.field(type)
    let shown = keyboardView.layout
    if let page = KeyboardPage.forField(numeric: numeric, current: shown.page, emojiSearch: emojiSearch != nil) {
      relayout(page: page)
    } else if !shown.form.isPad, shown.field != keysField {
      relayout(page: shown.field.isPad && !numeric ? .letters : shown.page)
    } else if barHeightConstraint?.constant != barHeight {
      updateHeight()  // another number pad, with details to offer or without
    }
  }

  /// The return key this field asks for. After a letter, called only once the letter is on its way (`refreshBar`).
  private func syncReturnKey() {
    keyboardView.returnKey = ReturnKey(textDocumentProxy.returnKeyType ?? .default, language, isPad: keyboardView.layout.form.isPad,
                                       waits: returnKeyWaits)
  }

  /// The field takes return only once it has text, as a search or message field may ask.
  private var returnKeyWaits: Bool {
    emojiSearch == nil && !keyboardView.layout.form.isPad && textDocumentProxy.enablesReturnKeyAutomatically == true
      && !textDocumentProxy.hasText
  }

  /// Runs an engine edit without treating the resulting text change as the host's. Logs how long our own
  /// handling took (engine, proxy calls, suggestion refresh): `log stream --predicate 'category == "latency"'`.
  private func edit(_ name: String = "key", lift: TimeInterval? = nil, returnToLetters: Bool = false,
                    _ body: (TypingEngine) -> Void) {
    let t0 = CACurrentMediaTime()
    if name != "swipe-apply" { inputEpoch += 1 }  // a swipe's own word leaves the next queued swipe valid
    bar.clearNotice()  // typing again (by touch or VoiceOver): the suggestions come back
    engineEditing = true
    body(engine)
    engineEditing = false
    let t1 = CACurrentMediaTime()
    refreshKeys(page: returnToLetters && keyboardView.layout.page != .letters ? .letters : nil)
    let keysMs = (CACurrentMediaTime() - t0) * 1000
    if let log = debugLog, log.isOn {
      // when the next frame shows the edit (#226)
      let lift = lift ?? (name == "key" ? keyboardView.lastLift : nil)
      frameProbe.arm(kind: name, lift: lift, edited: t0) { [weak self] f in
        self?.dlog("frame", [.init("kind", .s(f.kind)), .init("fromLift", f.fromLift.map { .d($0) } ?? .null), .init("fromEdit", .d(f.fromEdit)),
                             .init("commit", f.commit.map { .d($0) } ?? .null), .init("tick", .d(f.tick)), .init("vsync", .d(f.vsync)),
                             .init("period", .d(f.period))])
      }
      keyboardView.frameBoost.trial?.arm(lift: lift) { [weak self] f in
        self?.dlog("drawn", [.init("kind", .s(name)), .init("sooner", .b(f.sooner)), .init("fromLift", f.fromLift.map { .d($0) } ?? .null),
                             .init("spare", .d(f.spare)), .init("immediate", .b(f.immediate)), .init("updates", .i(f.updates)), .init("missed", .i(f.missed))])
      }
    }
    afterSending { [weak self] in
      guard let self else { return }
      let b0 = CACurrentMediaTime()
      let refreshed = self.barIsStale  // edits sent together share one search
      if refreshed { self.refreshBar() }
      let ms = keysMs + (CACurrentMediaTime() - b0) * 1000
      latencyLog.log("\(name, privacy: .public) \(String(format: "%.2f", ms), privacy: .public) ms")
      // the debug log's timing of this edit: the engine and the document, the bar's words, the bold slot, and all of
      // it with the keys and the bar redrawn; the letter waits for `sent` only
      let bar: [LogField] = refreshed ? [.init("bar", .d(self.refreshTimes.bar)), .init("bold", .d(self.refreshTimes.bold))] : []
      self.dlog("kt", [.init("kind", .s(name)), .init("engine", .d((t1 - t0) * 1000)), .init("sent", .d(keysMs))] + bar + [.init("ms", .d(ms))])
    }
  }

  /// Runs `body` once iOS has sent the edit to the app. `insertText` only queues its text: the app gets it when the
  /// keyboard's main thread is back in its run loop, so work done in the same turn as the insert holds the letter back
  /// (on the Simulator, 400 ms of it put the letter on screen 415 ms later).
  private func afterSending(_ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(body) }
  }

  /// The bar's words, once a letter typed in the same turn (a slide from shift or 123) is on its way.
  private func refreshBarAfterSending() {
    afterSending { [weak self] in if self?.barIsStale == true { self?.refreshBar() } }
  }

  /// The bar shows the words from before the last edit, and is due a refresh.
  private var barIsStale = false

  /// How long the last refresh took to find the bar's words and the bold slot, in ms, for the debug log.
  private var refreshTimes = (bar: 0.0, bold: 0.0)
  /// Times when the frame after an edit is shown, while the debug log records.
  private let frameProbe = FrameProbe()
  private let stray = StrayTouchLog(target: nil, action: nil)

  /// Whether the field held text at the last refresh, and whether its keyboard type is a numeric one: what
  /// `KeyboardPage.afterHostEdit` needs when the host changes the text.
  private var hostText = HostTextWatch()

  // MARK: My details (#382)

  /// Your name, emails, phones and address, as the app keeps them; read again each time the keyboard shows.
  private var myDetails = MyDetails()
  /// What the field asks for, from its content type; nil for a field that asks for none of them.
  private var detailsKind: MyDetails.Kind?
  /// The entries the bar offers now, in the order its taps report them.
  private var detailsOffered: [String] = []

  /// The text before the cursor on its line: what a filled entry replaces.
  private var typedLine: String {
    String((textDocumentProxy.documentContextBeforeInput ?? "").split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
  }

  /// None while text follows the cursor on its line or is selected: a tap would replace only what comes before.
  private func offeredDetails() -> [String] {
    let after = textDocumentProxy.documentContextAfterInput ?? ""
    guard let kind = detailsKind, emojiSearch == nil, after.prefix(while: { !$0.isNewline }).isEmpty,
          (textDocumentProxy.selectedText ?? "").isEmpty else { return [] }
    return myDetails.offers(for: kind, typed: typedLine)
  }

  /// Puts entry `i` in the field, in place of what was typed of it on this line.
  private func fillDetail(_ i: Int) {
    guard detailsOffered.indices.contains(i) else { return }
    let value = detailsOffered[i], typed = typedLine
    dlog("detail", [.init("slot", .i(i))])  // which slot only: never the entry
    if let id = documentID { dictatedFields.insert(id) }
    fillingDetail = true
    edit("detail") { $0.replaceTyped(typed.count, with: value) }
    afterSending { [weak self] in self?.fillingDetail = false }  // once the bar that follows it is logged
  }

  private var fieldNumeric = false
  private var field = KeyboardField.standard

  /// The app emptied a field that had text (a sent message, a typing exercise's next sentence): back to
  /// letters. Called from both host callbacks, before either refreshes, since iOS sends them in either order.
  private func lettersIfHostEmptiedField() {
    let emptied = hostText.emptied(hasText: textDocumentProxy.hasText)
    if let page = KeyboardPage.afterHostEdit(emptied: emptied, numeric: fieldNumeric, current: keyboardView.layout.page,
                                             emojiSearch: emojiSearch != nil) {
      relayout(page: page)
    }
  }

  private func refresh(page: KeyboardPage? = nil) {
    refreshKeys(page: page)
    refreshBar()
  }

  /// The keys: their page, and the shift the next letter is typed with.
  private func refreshKeys(page: KeyboardPage? = nil) {
    if let page { relayout(page: page) }
    hostText.note(hasText: textDocumentProxy.hasText)
    // search has its own shift, off unless tapped, and types the shifted mark only (EmojiIndex folds case)
    if emojiSearch == nil {
      keyboardView.setShift(engine.shift, manual: engine.shiftManual)
    } else {
      keyboardView.setShift(searchShift ? .on : .off, manual: true)
    }
    barIsStale = true
  }

  /// The bar's words, from the text as it is now.
  private func refreshBar() {
    barIsStale = false
    syncReturnKey()
    let r0 = CACurrentMediaTime()
    let suggestions = engine.suggestions()
    let r1 = CACurrentMediaTime()
    let pending = engine.pendingAutocorrection
    refreshTimes = ((r1 - r0) * 1000, (CACurrentMediaTime() - r1) * 1000)
    detailsOffered = offeredDetails()
    if detailsOffered.isEmpty { bar.show(suggestions, pending: pending) } else { bar.showDetails(detailsOffered) }
    bar.showsDebugDot = debugLog?.isOn == true  // off once the 24 hours are up, and in fields it skips
    if let log = debugLog, log.isOn {
      let words = suggestions.map(\.word) + [pending ?? ""]
      if words != loggedBar {
        loggedBar = words
        if fieldRedacted { log.log("bar", [.init("count", .i(suggestions.count)), .init("redacted", .b(true))]); return }
        log.log("bar", [.init("words", .list(suggestions.map { .s($0.word) })), .init("kinds", .list(suggestions.map { .s("\($0.kind)") })),
                        .init("bold", pending.map { .s($0) } ?? .null)])
      }
    }
  }

  // MARK: KeyboardViewDelegate

  func keyboardViewKeyDown(_ v: KeyboardView) {
    bar.clearNotice()  // any key touch, shift and page keys too, brings the suggestions back
    if hasFullAccess {
      haptics.impactOccurred(intensity: 0.6)
      haptics.prepare()  // for the next key: an unprepared engine starts up first, and the tap is felt late
    }
    UIDevice.current.playInputClick()
  }

  func keyboardView(_ v: KeyboardView, typed text: String, at point: CGPoint?, landed: TimeInterval?) {
    typedSinceHost = true
    // `before`: how much text the app has before this letter, which shows one it did not keep; -1 when it won't say
    dlog("key", [.init("text", .s(text)), .init("p", point.map { .pt($0) } ?? .null), .init("search", .b(emojiSearch != nil)),
                 .init("before", .i(textDocumentProxy.documentContextBeforeInput?.count ?? -1))])
    if let s = emojiSearch {
      s.type(text)
      let back = v.layout.page != .letters && text == "'"
      if searchShift || back {
        searchShift = false
        refresh(page: back ? .letters : nil)
      }
      return
    }
    edit(returnToLetters: text == " " || text == "'") { $0.character(text, at: point, landed: landed, now: CACurrentMediaTime()) }
  }

  func keyboardView(_ v: KeyboardView, action: KeyAction) {
    bar.clearNotice()  // every key action, VoiceOver's shift and page keys included, brings the suggestions back
    dlog("act", [.init("a", .s("\(action)")), .init("search", .b(emojiSearch != nil))])
    if let s = emojiSearch {
      switch action {
      case .space:
        s.type(" ")
        if v.layout.page != .letters { refresh(page: .letters) }  // as when typing the document
        return
      case .returnKey, .emoji: endEmojiSearch(); return
      case .shift: searchShift.toggle(); refresh(); return  // its own shift: "!" on the full iPad keyboard
      case .mic, .tab, .capsLock: return  // and the document's shift is left alone
      default: break  // pages, the globe and hide work as usual
      }
    }
    switch action {
    case .space:
      edit(returnToLetters: true) { $0.space(now: CACurrentMediaTime()) }
    case .returnKey: if !returnKeyWaits { edit { $0.returnKey() } }
    case .shift: engine.shiftTap(now: CACurrentMediaTime()); refreshKeys(); refreshBarAfterSending()
    case .capsLock: engine.capsLockTap(); refresh()
    case .tab: edit { $0.character("\t") }
    case .page(let p): refreshKeys(page: p); refreshBarAfterSending()
    case .mic: startDictation()
    case .emoji: showEmoji(true)
    case .nextKeyboard: advanceToNextInputMode()
    case .dismiss: dismissKeyboard()
    case .character, .delete: break
    }
  }

  func keyboardViewHeldMic(_ v: KeyboardView) {
    guard emojiSearch == nil, historyPanel == nil else { return }
    haptics.impactOccurred()
    showHistory(true)
  }

  func keyboardViewSpaceWillDictate(_ v: KeyboardView) {
    if hasFullAccess { holdHaptic.impactOccurred() }
  }

  func keyboardViewDelete(_ v: KeyboardView, wholeWord: Bool) {
    dlog("act", [.init("a", .s(wholeWord ? "deleteWord" : "delete")), .init("search", .b(emojiSearch != nil))])
    if let s = emojiSearch { s.deleteBackward(); return }
    edit("delete") { wholeWord ? $0.deleteWord() : $0.delete() }
  }

  func keyboardView(_ v: KeyboardView, moveCursor by: Int) {
    guard emojiSearch == nil else { return }  // the space-bar trackpad must not move the document's cursor
    dlog("cursor", [.init("by", .i(by))])
    inputEpoch += 1
    engineEditing = true
    textDocumentProxy.adjustTextPosition(byCharacterOffset: by)
    engineEditing = false
    engine.resync()
    refreshKeys()
    refreshBarAfterSending()
  }

  func keyboardView(_ v: KeyboardView, swiped trace: [CGPoint], gesture: Int) {
    let gestureField: [LogField] = gesture > 0 ? [.init("n", .i(gesture))] : []
    // search takes taps only; the line tells the report this lifted swipe has no decode coming
    guard emojiSearch == nil else { dlog("swipe", gestureField + [.init("ignored", .s("emoji search"))]); return }
    var decoder = MultiSwipeDecoder(decoders)
    decoder.languagePrior = engine.suggester.languagePrior  // the language last written in, as the bar's
    decoder.personal = engine.suggester.personal
    let swipeDecoder = decoder
    let t0 = CACurrentMediaTime()
    let epoch = inputEpoch, document = documentID
    // the words before the swipe pick the language and promote the words that usually come next; the engine's
    // leave out a word still being typed, which the swipe ends, and keep a swiped one, which has no space yet
    let context = engine.context
    // decided now: by the time the decode returns, focus may have moved out of a field the log must skip, or Clear
    // log may have run in the app (capture the generation alongside liftedAt so a pre-clear swipe stays cleared, #171)
    let loggable = debugLog?.isOn == true, liftedAt = v.lastLift ?? ProcessInfo.processInfo.systemUptime
    let logGeneration = debugLog?.generation.current
    decodeQueue.async {
      defer { latencyLog.log("swipe-decode \(String(format: "%.2f", (CACurrentMediaTime() - t0) * 1000), privacy: .public) ms") }
      let d0 = CACurrentMediaTime()  // after any earlier swipe's decode: decodeMs is the decoder's own time
      let scored = swipeDecoder.decodeScored(trace, context: context, limit: 4)
      let words = scored.map(\.word), ms = (CACurrentMediaTime() - d0) * 1000
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        let applies = !words.isEmpty && self.inputEpoch == epoch && self.emojiSearch == nil
          && document != nil && self.documentID == document  // nil once the keyboard has closed
        if loggable { self.dlog("swipe", gestureField + [.init("points", .i(trace.count)), .init("trace", .list(KeyboardDebugLog.sample(trace, limit: 48).map { .pt($0) })),
                            .init("candidates", .list(scored.map { .obj([.init("w", .s($0.word)), .init("s", .d($0.score))]) })),
                            .init("applied", .b(applies)), .init("decodeMs", .d(ms))], at: liftedAt, generation: logGeneration) }
        guard applies else { return }
        self.edit("swipe-apply", lift: liftedAt) { $0.swipe(Array(words.prefix(4))) }
      }
    }
  }

  // MARK: recent dictations (#278)

  /// Open while the recent dictations show; dropped when they close.
  private var historyPanel: HistoryPanel?
  /// The ready strip's status while its clock has the list open, so ✕ goes back to the strip as it was.
  private var listFromReady: String??

  /// The keyboard opens as it was left (#375): the ready strip once it has shown, the letters once its keyboard
  /// key brings them back. Kept in the keyboard's own defaults, which need no Full Access.
  private var opensAsDictation: Bool {
    get { UserDefaults.standard.bool(forKey: "opensAsDictation") }
    set { UserDefaults.standard.set(newValue, forKey: "opensAsDictation") }
  }

  /// Shows the recent dictations over the bar and the keys (the bar's clock, or a held mic key), or the ready strip
  /// after a dictation (`ready`), or takes them away.
  private func showHistory(_ on: Bool, ready: Bool = false) {
    historyPanel?.removeFromSuperview()
    historyPanel = nil
    if !on || ready { listFromReady = nil }
    if on, ready { opensAsDictation = true }
    if on {
      if emojiPanel != nil { showEmoji(false) }
      if emojiSearch != nil { endEmojiSearch(); showEmoji(false) }
      let p = HistoryPanel(ready: ready)
      p.onInsert = { [weak self] text in
        guard let self else { return }
        dlog("history", [.init("chars", .i(text.count))])  // its length only, as for a dictation
        if let id = documentID { dictatedFields.insert(id) }
        closeList()
        edit("history") { $0.insertFinished(text) }
      }
      p.onCopy = { [weak self] text in
        guard let self else { return }
        UIPasteboard.general.string = text
        haptics.impactOccurred()
        closeList(status: "Copied")
      }
      p.onClose = { [weak self] in self?.closeList() }
      p.onLetters = { [weak self] in
        guard let self else { return }
        opensAsDictation = false
        showHistory(false)
        if keyboardView.layout.page != .letters { refresh(page: .letters) }  // the keyboard key means letters, from any page
      }
      p.onDictate = { [weak self] in self?.startDictation() }
      p.onOpenList = { [weak self] in
        guard let self else { return }
        let status = historyPanel?.status
        showHistory(true)
        listFromReady = .some(status)
      }
      p.microphoneChoice = dictation.microphoneChoice
      p.activeMicrophone = dictation.microphone()
      p.showsMicrophonePicker = hasFullAccess || Settings.shared.previewRecording != nil
      p.onChooseMicrophone = { [weak self] choice in
        guard let self else { return }
        self.dlog("mic-choice", [.init("choice", .s(choice.rawValue)), .init("from", .s(ready ? "ready" : "history"))])
        self.dictation.chooseMicrophone(choice)
        self.historyPanel?.activeMicrophone = self.dictation.microphone()
      }
      p.onPickerToggle = { [weak self] in self?.updateHeight() }
      p.translatesAutoresizingMaskIntoConstraints = false
      view.insertSubview(p, belowSubview: panel)
      NSLayoutConstraint.activate([
        p.topAnchor.constraint(equalTo: view.topAnchor),
        p.bottomAnchor.constraint(equalTo: ready ? view.bottomAnchor : keyboardView.bottomAnchor),
        p.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        p.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      ])
      // without Full Access iOS keeps the App Group, and so the dictations, from the keyboard
      let empty = hasFullAccess ? "Your dictations show here once you have dictated."
        : "Allow Full Access to v2t in Settings to see your dictations here."
      p.show(hasFullAccess ? RecentDictations.read() : [], emptyText: empty)
      historyPanel = p
    }
    // both cover the bar and the keys
    keyboardView.isHidden = on || !panel.isHidden
    keyboardView.accessibilityElementsHidden = on
    bar.isHidden = on || !panel.isHidden
    bar.accessibilityElementsHidden = on
    updateHeight()
    UIAccessibility.post(notification: .screenChanged, argument: historyPanel)
  }

  /// Leaves the list for where it was opened from: the ready strip (showing `status`, if given, else as it was), or
  /// the letters (with `status` as a notice in the bar).
  private func closeList(status: String? = nil) {
    guard let h = historyPanel, !h.ready else { return }
    if let back = listFromReady {
      showHistory(true, ready: true)
      historyPanel?.status = status ?? back
    } else {
      showHistory(false)
      if let status { bar.showNotice(status) }
    }
  }

  // MARK: emoji

  /// Covers the bar and the keys with the emoji panel, or takes it away (ABC). The panel is dropped when it
  /// closes, with the emoji it has drawn: a keyboard's memory is tight.
  private func showEmoji(_ on: Bool) {
    if on, historyPanel != nil { showHistory(false) }
    if on {
      let p = emojiPanel ?? makeEmojiPanel()
      emojiPanel = p
      syncEmojiPanel()
      resizeBar()  // the keyboard grows by the panel's search row
      view.layoutIfNeeded()  // a new panel gets its size before it picks the section to open at
      p.show()
      p.isHidden = !panel.isHidden  // a recording already on screen stays on top until it ends
    } else {
      emojiPanel?.removeFromSuperview()
      emojiPanel = nil
      resizeBar()
    }
    keyboardView.accessibilityElementsHidden = on
    bar.accessibilityElementsHidden = on
    // the panel is clear like the rest of the keyboard, so the keys and bar it covers are hidden
    keyboardView.isHidden = on || !panel.isHidden
    bar.isHidden = on || !panel.isHidden
    UIAccessibility.post(notification: .screenChanged, argument: on ? emojiPanel : nil)
  }

  /// The panel's category names follow the layout language, the full iPad keyboard's has a hide key, and it
  /// has a globe wherever the keys have one.
  private func syncEmojiPanel() {
    guard let p = emojiPanel else { return }
    if p.language != language { p.language = language }
    let pad = keyboardView.layout.form.isPad
    if pad != (p.onDismiss != nil) { p.onDismiss = pad ? { [weak self] in self?.dismissKeyboard() } : nil }
    let globe = keyboardView.layout.nextKeyboardKey
    if globe != (p.onNextKeyboard != nil) { p.onNextKeyboard = globe ? { [weak self] in self?.advanceToNextInputMode() } : nil }
  }

  private func makeEmojiPanel() -> EmojiPanel {
    let p = EmojiPanel(categories: EmojiStore.categories(), history: EmojiStore.load())
    p.onEmoji = { [weak self] e in
      self?.dlog("emoji", [.init("emoji", .s(e)), .init("from", .s("panel"))])
      self?.edit("emoji") { $0.emoji(e) }
    }
    p.onDelete = { [weak self] in self?.edit("delete") { $0.delete() } }
    p.onSearch = { [weak self] in self?.startEmojiSearch() }
    p.onExpand = { [weak self] _ in
      guard let self else { return }
      if hasFullAccess { haptics.impactOccurred(intensity: 0.6) }
      resizeBar()
      view.layoutIfNeeded()  // the panel gets its new size now and keeps its category in view
    }
    p.onLetters = { [weak self] in
      guard let self else { return }
      if keyboardView.layout.page != .letters { relayout(page: .letters) }  // ABC means letters, from any page
      showEmoji(false)  // resizing the bar refreshes suggestions
    }
    p.translatesAutoresizingMaskIntoConstraints = false
    view.insertSubview(p, belowSubview: panel)  // dictation's panel still covers everything
    NSLayoutConstraint.activate([
      p.topAnchor.constraint(equalTo: view.topAnchor),
      p.bottomAnchor.constraint(equalTo: keyboardView.bottomAnchor),
      p.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      p.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
    return p
  }

  /// Emoji search: the keys come back with the search field and its results in the bar's place.
  private func startEmojiSearch() {
    guard emojiSearch == nil else { return }
    inputEpoch += 1  // a swipe still decoding must not land in the document while search is open
    // the suggestion languages' keywords, the layout language's first
    let langs = [language] + Settings.shared.suggestionLanguages.filter { $0 != language }
    let s = EmojiSearchBar(indexes: langs.compactMap { emojiIndexes[$0.rawValue] }, recents: { EmojiStore.load().recents },
                           tone: { [weak self] list in self.map { EmojiStore.shown(list, toned: $0.tonedEmoji) } ?? list })
    s.onPick = { [weak self] e in
      guard let self else { return }
      dlog("emoji", [.init("emoji", .s(e)), .init("from", .s("search"))])
      edit("emoji") { $0.emoji(e) }
      EmojiStore.record(e, toned: tonedEmoji)
    }
    s.onClose = { [weak self] in self?.endEmojiSearch() }
    s.translatesAutoresizingMaskIntoConstraints = false
    emojiSearch = s
    view.insertSubview(s, belowSubview: keyboardView)  // key previews still draw over it, as over the bar
    NSLayoutConstraint.activate([
      s.topAnchor.constraint(equalTo: bar.topAnchor),
      s.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
      s.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      s.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
    emojiPanel?.isHidden = true
    bar.isHidden = true
    keyboardView.isHidden = false  // the keys come back to type the search
    if keyboardView.layout.page != .letters || keyboardView.layout.field != .standard { relayout(page: .letters) }
    resizeBar()
    keyboardView.accessibilityElementsHidden = false
    UIAccessibility.post(notification: .screenChanged, argument: s)
  }

  /// Back to the emoji panel.
  private func endEmojiSearch() {
    guard let s = emojiSearch else { return }
    s.removeFromSuperview()
    emojiSearch = nil
    bar.isHidden = false
    resizeBar()
    applyTraits()  // a numbers field's page comes back, under the panel, once search no longer owns the keys
    showEmoji(true)
  }

  private func resizeBar() {
    updateHeight()
    refresh()
  }

  private func updateHeight() {
    // the bar's own height too: the expanded emoji panel's share of it follows the screen, which a rotation changes
    barHeightConstraint?.constant = barHeight
    bar.alpha = barHeight == 0 ? 0 : 1  // its words would show above a number pad's keys
    if panel.isCompact, !panel.isHidden {
      heightConstraint?.constant = panel.preferredCompactHeight
    } else if let h = historyPanel, h.ready {
      heightConstraint?.constant = h.preferredReadyHeight
    } else {
      heightConstraint?.constant = barHeight + keyboardView.layout.height
    }
  }

  // MARK: dictation

  /// Lets the mic key dictate inside the keyboard when there is no warm session (#243): with Full Access, the model on
  /// the device and memory to spare, it loads the model in the background (once per keyboard process) and readies the
  /// hidden web view that records. Otherwise the mic key opens the app, as before.
  private func setUpLocalDictation() {
    func off(_ reason: String) {
      dictation.local = nil
      dlog("local-dictation-off", [.init("reason", .s(reason)), .init("avail_mb", .i(SpeechLoader.availableMB))])
    }
    // a UI test's clip: checked before anything else, so an unreadable one stops the test whatever path it takes
    let fixture = Settings.shared.keyboardFixtureAudio.map { path in
      FixtureAudio(path: path) ?? { preconditionFailure("V2T_KEYBOARD_FIXTURE_AUDIO is set but unreadable: \(path)") }()
    }
    guard hasFullAccess else { return off("no full access") }
    // The app's session is the default: it records through a lock and app switches (#280).
    guard Settings.shared.keyboardRecordsItself else { return off("records through v2t") }
    let defaults = Settings.shared.defaults
    guard !defaults.bool(forKey: DictationChannel.modelMissingKey) else { return off("no model") }
    guard let picked = SpeechLoader.picked(defaults: defaults) else { return off("model not usable here") }
    // The user picked another model while this keyboard process still holds the last one: let go of it before the new
    // one loads, as the keyboard has no room for two.
    if let held = Self.speech, !held.serves(picked) {
      dictation.local = nil
      Self.speech = nil
    }
    if Self.speech == nil {
      guard SpeechLoader.hasRoom(for: picked) else { return off("memory") }
      Self.speech = SpeechLoader.forThisDevice()
    }
    guard let speech = Self.speech else { return off("model not usable here") }
    guard !speech.failed else { return off("load failed") }
    speech.preload { [model = speech.speech] in
      guard Self.tidy == nil else { return }
      Self.tidy = Task.detached(priority: .utility) { await ModelLoads.shared.tidyOnce(.forDevice(model)) }
    }
    let source: AudioSource
    if let fixture {
      source = fixture  // a UI test's clip; the app records it too, should the mic key open the app
    } else {
      let capture = webCapture ?? WebAudioCapture()
      webCapture = capture
      capture.onFailure = { [weak self] reason, heardAudio in
        guard let self else { return }
        dlog("local-dictation-failed", [.init("reason", .s(reason)), .init("heard", .b(heardAudio))])
        if heardAudio { dictation.local?.microphoneStopped() } else { dictation.localCouldNotRecord() }
      }
      capture.prepare(in: view)
      source = capture
    }
    guard dictation.local == nil else { return }
    dictation.local = LocalDictation(source: source, speech: speech, cleaner: {
      // the downloaded cleanup model runs only in the app (#343)
      Cleaner.forKeyboard(Recommendation.current, settings: Settings.shared)
    })
    dictation.local?.onNothingTyped = { [weak self] in self?.logLocalDictation() }
  }

  /// The debug log's line for a dictation the keyboard did by itself: how long each part took and its memory.
  private func logLocalDictation() {
    guard let r = dictation.local?.takeReport() else { return }
    var fields: [LogField] = [
      .init("typed", .b(r.typed)), .init("peak", .d(Double(r.peak))), .init("audio_s", .d(r.audio)), .init("total_ms", .i(Int(r.total * 1000))), .init("load_wait_ms", .i(Int(r.loadWait * 1000))),
      .init("mem_mb", .i(Self.footprint().now)), .init("mem_peak_mb", .i(Self.footprint().peak)), .init("avail_mb", .i(SpeechLoader.availableMB)),
    ]
    if let c = r.cleanup { fields.append(.init("cleanup_ms", .i(Int(c * 1000)))) }
    if let a = webCapture?.firstAudioAfter { fields.append(.init("first_audio_ms", .i(Int(a * 1000)))) }
    if let l = Self.speech?.loadSeconds { fields.append(.init("load_s", .d(l))) }
    // whether Apple Intelligence answers inside the keyboard, where cleanup runs for this path
    fields.append(.init("ai_available", .b(AppleIntelligenceStatus.current.available)))
    if let speech = Self.speech { fields.append(.init("model", .s(speech.speech.rawValue))) }
    dlog("local-dictation", fields)
    logCompiledCopies()
  }

  /// The debug log's `storage` line of this process: the keyboard has compiled copies of its own, in a folder the app
  /// cannot read (#480). Once a process, after a dictation, so opening the keyboard and typing never wait for it.
  private static var tidy: Task<ModelLoads.Tidy, Never>?
  private static var loggedCopies = false
  private func logCompiledCopies() {
    guard !Self.loggedCopies, let tidy = Self.tidy, let log = debugLog, log.isOn else { return }
    Self.loggedCopies = true
    Task.detached(priority: .utility) {
      let freed = await tidy.value
      let fields = [LogField("why", .s("keyboard"))] + StorageLog.freed(freed) + StorageLog.build()
      log.log("storage", fields + StorageLog.copies(in: ModelStore.compiledCopies))
    }
  }

  /// This process's memory footprint now and at its peak, in MB.
  static func footprint() -> (now: Int, peak: Int) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    guard kr == KERN_SUCCESS else { return (-1, -1) }
    return (Int(info.phys_footprint / 1_048_576), Int(info.ledger_phys_footprint_peak / 1_048_576))
  }

  private func startDictation() {
    if historyPanel != nil { showHistory(false) }
    if Settings.shared.previewRecording == Settings.previewWhenAsked {
      panel.preview = true
      return showDictation(.listening)
    }
    // without it iOS keeps the keyboard from the microphone and from the v2t app
    guard hasFullAccess else { return bar.showNotice("Allow Full Access in Settings to dictate", for: 4) }
    // a new request, whether or not its listening state is ever seen here (the app hand-off): no old timing
    waitTimer.reset()
    dictation.toggle()
  }

  /// Replaces the keys while dictating; the keys come back once the text is in.
  private func showDictation(_ state: DictationState) {
    historyPanel?.activeMicrophone = dictation.microphone()
    historyPanel?.microphoneChoice = dictation.microphoneChoice
    if state != loggedDictationState {  // the report times the mic key to the panel from these lines
      loggedDictationState = state
      dlog("dictation-state", [.init("state", .s(state.rawValue))])
    }
    let active = [.listening, .transcribing, .cleaningUp].contains(state)
    let waitStop = waitTimer.stateChanged(to: state, requestId: dictation.requestId, cancelled: cancelled)
    if !active { cancelled = false }
    guard (active && !cancelled) || panel.preview else {
      setPanel(visible: false)
      enterReadyIfNeeded()
      showDoneIn()
      return
    }
    if panel.preview, !active {
      panel.refreshMicrophone(force: true)
      return
    }
    if active { readyAfter = false }
    var bottomRow = CGRect.zero
    if !panel.isCompact {
      view.layoutIfNeeded()
      let layout = keyboardView.layout
      let row = layout.keys.filter { $0.row == layout.metrics.rows - 1 }.map(\.frame).reduce(CGRect.null) { $0.union($1) }
      bottomRow = keyboardView.convert(row, to: panel)
    }
    panel.show(state, bottomRow: bottomRow, stoppedAt: waitStop)
    // show() can find the app gone and hide the panel at once (onStateChange): then the keys must come back
    setPanel(visible: !panel.isHidden)
    showDoneIn()
  }

  private var loggedDictationState: DictationState?

  /// "Done in 1.4 s" in the bar, once, when the text is in and the panel has closed.
  private func showDoneIn() {
    guard let seconds = waitTimer.takeDoneIn(panelHidden: panel.isHidden) else { return }
    let label = DictationState.doneLabel(elapsed: seconds)
    if let h = historyPanel, h.ready { h.status = label } else { bar.showNotice(label) }
  }

  /// A dictation's text came in: the keyboard stays ready for the next one instead of going back to the keys.
  private var readyAfter = false

  private func enterReadyIfNeeded() {
    guard readyAfter, panel.isHidden else { return }
    readyAfter = false
    showHistory(true, ready: true)
  }

  /// While the panel covers them, the keys and the bar are hidden from VoiceOver and focus moves to Done.
  private func setPanel(visible: Bool) {
    if !visible { panel.hide() }
    let wasModal = panel.accessibilityViewIsModal
    // the emoji panel covers the keys and the bar; emoji search brings the keys back, in place of the bar
    let emoji = emojiPanel != nil && emojiSearch == nil
    // recent dictations, list or ready strip, cover the bar and the keys whatever state comes in next
    let history = historyPanel != nil
    keyboardView.accessibilityElementsHidden = visible || emoji || history
    bar.accessibilityElementsHidden = visible || emojiPanel != nil || history
    // the panel is clear like the rest of the keyboard, so the keys and bar it replaces are hidden
    keyboardView.isHidden = visible || emoji || history
    bar.isHidden = visible || emojiPanel != nil || history
    emojiPanel?.isHidden = visible || emojiSearch != nil  // the clear recording panel would show the emoji grid through it
    emojiSearch?.isHidden = visible
    updateHeight()
    panel.accessibilityViewIsModal = visible
    if visible != wasModal { UIAccessibility.post(notification: .screenChanged, argument: visible ? panel.focusTarget : nil) }
  }
}

/// Times the first frame after an edit, for the debug log: a display link woken by the edit reads when the frame
/// that follows the edit's commit to Core Animation is shown (`targetTimestamp`), on the same clock as a touch's
/// timestamp, so the keyboard can say how long after the finger lifted its change reached the screen. An estimate:
/// the host app draws the typed text in its own process, maybe a frame later. Paused between edits, so it costs
/// nothing while the log is off.
@MainActor final class FrameProbe {
  private var link: CADisplayLink?
  private var pending: (kind: String, lift: TimeInterval?, edited: TimeInterval, commit: TimeInterval?, report: (FrameTiming) -> Void)?

  /// When each part of an edit's way to the screen came, in ms from the start of its handling: the run loop's
  /// commit of the change to Core Animation, the display link's callback, the vsync it belongs to, and the frame it
  /// targets; plus the link's frame period, which says the rate the keyboard's frames run at (#237).
  struct FrameTiming {
    var kind: String, fromLift: Double?, fromEdit: Double, commit: Double?, tick: Double, vsync: Double, period: Double
  }

  func arm(kind: String, lift: TimeInterval?, edited: TimeInterval, report: @escaping (FrameTiming) -> Void) {
    // a newer edit before the frame: the frame shows both, and is timed from the older lift
    if pending == nil {
      pending = (kind, lift, edited, nil, report)
      // after UIKit's own before-waiting observer (order 2,000,000), which commits the change to Core Animation
      let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) { [weak self] _, _ in
        MainActor.assumeIsolated { if self?.pending?.commit == nil { self?.pending?.commit = CACurrentMediaTime() } }
      }
      CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
    if link == nil {
      let l = CADisplayLink(target: Target(self), selector: #selector(Target.tick(_:)))
      l.add(to: .main, forMode: .common)
      link = l
    }
    link?.isPaused = false
  }

  fileprivate func tick(_ l: CADisplayLink) {
    let now = CACurrentMediaTime()
    guard let p = pending else { l.isPaused = true; return }
    // a frame that began before the edit reached Core Animation cannot show it: while another display link runs
    // (FrameRateBoost), the run loop that handles the touch also delivers the tick of the frame already under way,
    // before the edit is committed, and that frame's target is in the past
    guard let committed = p.commit, l.timestamp >= committed else { return }
    l.isPaused = true
    pending = nil
    let shown = l.targetTimestamp, ms = { ($0 - p.edited) * 1000 }
    p.report(FrameTiming(kind: p.kind, fromLift: p.lift.map { (shown - $0) * 1000 }, fromEdit: ms(shown), commit: p.commit.map(ms),
                         tick: ms(now), vsync: ms(l.timestamp), period: (shown - l.timestamp) * 1000))
  }

  /// Takes the display link out of the run loop (the keyboard closed).
  func stop() {
    link?.invalidate()
    link = nil
    pending = nil
  }

  /// The display link holds its target strongly: this holds the probe weakly.
  /// On the main actor like the probe: the link runs in the main run loop.
  @MainActor private final class Target: NSObject {
    weak var probe: FrameProbe?
    init(_ p: FrameProbe) { probe = p }
    @objc func tick(_ l: CADisplayLink) { probe?.tick(l) }
  }
}

/// `playInputClick` sounds only while an input view that asks for clicks is on screen (UIDevice.h), and iOS makes the
/// keyboard's own input view a plain UIInputView. Whether it sounds is still Settings › Sounds & Haptics › Keyboard
/// Feedback, as for Apple's keyboard.
extension UIInputView: @retroactive UIInputViewAudioFeedback {
  public var enableInputClicksWhenVisible: Bool { true }
}

/// UITextDocumentProxy as the engine's TextProxy.
/// With the debug log on, records every insert and delete it makes in the document.
final class ProxyAdapter: TextProxy {
  private weak var controller: UIInputViewController?
  var log: KeyboardDebugLog?
  /// True in a field a dictation went into: inserts are logged by length only.
  var redact: () -> Bool = { false }
  init(_ c: UIInputViewController) { controller = c }
  var documentContextBeforeInput: String? { controller?.textDocumentProxy.documentContextBeforeInput }
  func insertText(_ text: String) {
    if let log, log.isOn { log.log("ins", redact() ? [.init("chars", .i(text.count))] : [.init("text", .s(text))]) }
    controller?.textDocumentProxy.insertText(text)
  }
  func deleteBackward() {
    if let log, log.isOn { log.log("del") }
    controller?.textDocumentProxy.deleteBackward()
  }
}

/// Loads the bundled lexicons, memory-mapped, once per process: iOS makes a new view controller each time the
/// keyboard opens, and a lexicon's table of common words takes the whole list to make.
@MainActor enum LexiconStore {
  private static var loaded: [KeyboardLanguage: Lexicon] = [:]

  static func load(_ lang: KeyboardLanguage) -> Lexicon? {
    if let lexicon = loaded[lang] { return lexicon }
    guard let url = Bundle.main.url(forResource: lang.rawValue, withExtension: "v2tlex", subdirectory: "lexicons") else { return nil }
    guard let lexicon = try? Lexicon(contentsOf: url, language: lang.rawValue) else { return nil }
    loaded[lang] = lexicon
    DispatchQueue.global(qos: .userInitiated).async { lexicon.prepare() }
    return lexicon
  }
}
