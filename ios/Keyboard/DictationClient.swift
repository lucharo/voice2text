import UIKit

/// The keyboard's side of dictation. Background uses the app's session, opening v2t once if it is cold.
/// Keyboard records and transcribes here (`local`, #243), even when the app has a warm session.
@MainActor final class DictationClient {
  private weak var controller: UIInputViewController?
  private let defaults = Settings.shared.defaults
  private var observer: DarwinObserver?
  var onText: ((String) -> Void)?
  var onState: ((DictationState) -> Void)?
  /// A message for the suggestion bar (an in-keyboard dictation that failed after Done).
  var onNotice: ((String) -> Void)?
  /// Dictation inside the keyboard, set while the keyboard can do it (Full Access, the model on the device).
  var local: LocalDictation? {
    didSet {
      oldValue?.cancel()
      local?.onState = { [weak self] _ in guard let self else { return }; onState?(state) }
      local?.onText = { [weak self] text in self?.localFinished(text) }
      local?.onError = { [weak self] message in self?.onNotice?(message) }
    }
  }

  init(controller: UIInputViewController) { self.controller = controller }

  /// The current dictation request's id, used to keep the wait timer across a transient heartbeat lapse (#170).
  var requestId: String { defaults.string(forKey: DictationChannel.requestIdKey) ?? "" }

  var state: DictationState {
    guard controller?.hasFullAccess == true else { return .unavailable }
    if let local, local.isActive { return local.state }
    guard DictationChannel.sessionIsAlive(in: defaults) else { return .needsApp }
    return DictationState(rawValue: defaults.string(forKey: DictationChannel.stateKey) ?? "") ?? .needsApp
  }

  var progress: DictationProgress? {
    if let local, local.isActive { return local.progress }
    return DictationProgress.read(request: requestId, from: defaults)
  }

  func attach() {
    observer = DictationChannel.observe(DictationChannel.changed) { [weak self] in self?.changed() }
    changed()  // a result that finished while the keyboard was away (the user was in the v2t app)
  }

  /// The keyboard closed (an app switch, the keyboard swiped away): an in-keyboard recording stops as at Done and goes
  /// to History, kept unfinished until transcribed, so the app can finish it if iOS ends the keyboard first (#273). It
  /// is not typed: the field it was for is gone.
  func detach() {
    observer = nil
    hostLeft()
  }

  /// The app the keyboard types into went to the background, or the keyboard closed: an in-keyboard recording is
  /// kept as at Done, never typed (#273).
  func hostLeft() {
    guard let local, local.state == .listening else { return }
    dictationLog.log("host left or keyboard closed mid-dictation")
    defaults.set("", forKey: DictationChannel.requestDocumentKey)
    local.keyboardClosed()
  }

  /// The levels for the recording panel's waveform: the keyboard's own while it records, else the app's file.
  func levels() -> [Float]? {
    if let local, local.isActive { return local.levels }
    return DictationChannel.readLevels()
  }

  /// When the app's recording began, for the recording panel's timer; nil for the keyboard's own recording, which
  /// cannot outlive the panel that times it.
  func listeningSince() -> Date? {
    if let local, local.isActive { return nil }
    let t = defaults.double(forKey: DictationChannel.listeningSinceKey)
    guard t > 0, state == .listening else { return nil }
    let since = Date(timeIntervalSince1970: t)
    return since <= Date() ? since : nil
  }

  /// The microphone the recording panel names: the keyboard's own while it records, else the app's.
  func microphone() -> Microphone? {
    if let local, local.isActive { return local.microphone }
    return DictationChannel.readMicrophone(from: defaults)
  }

  /// The stored microphone choice shared with the app (#248).
  var microphoneChoice: MicrophoneChoice { Settings(defaults: defaults).microphoneChoice }

  /// Saves `choice` and switches the active recording or warm session in place (#248). Reselecting the current
  /// choice is a no-op so tapping the already-selected pill to dismiss the picker never interrupts capture.
  func chooseMicrophone(_ choice: MicrophoneChoice) {
    guard controller?.hasFullAccess == true else { return }
    let settings = Settings(defaults: defaults)
    guard choice != settings.microphoneChoice else { return }
    settings.microphoneChoice = choice
    if let local, local.isActive {
      local.switchMicrophone(to: choice)
    } else {
      DictationChannel.post(DictationChannel.microphoneChanged)
    }
  }

  /// iPad's automatic route may fall back to opening the app. An explicit Keyboard choice never does.
  private var keepInKeyboard = false

  func toggle(in place: DictationPlace? = nil) {
    if let local, local.isActive {
      if local.state == .listening {
        stampDocument()  // the field the user is in when they stop is where the text goes
        local.stop()
      }
      onState?(state)
      return
    }
    let current = state
    switch current {
    case .idle, .needsApp:
      let route = DictationPlace.route(place, warm: current == .idle,
                                       missing: defaults.bool(forKey: DictationChannel.modelMissingKey),
                                       canRecord: local?.canRecord == true)
      switch route {
      case .cannotRecordHere:
        onNotice?("Can’t record here. Try Background.")
        return
      case .warmSession:
        newRequest()
        DictationChannel.askToStart(in: defaults)
      case .openApp:
        newRequest()
        openApp()
      case .keyboard:
        newRequest()
        keepInKeyboard = place == .keyboard
        local?.start()
        return  // local reports its own state
      }
    case .listening:
      stampDocument()  // the field the user is in when they stop is where the text goes
      DictationChannel.post(DictationChannel.stop)
    case .transcribing, .cleaningUp, .unavailable:
      break
    }
    onState?(state)
  }

  /// WebKit refused the microphone, e.g. in Lockdown Mode. Only the automatic route can switch apps.
  func localCouldNotRecord() {
    guard let local, local.state == .listening else { return }
    local.cancel()
    if keepInKeyboard {
      onNotice?("Can’t use the microphone here. Try Background.")
      return
    }
    newRequest()
    openApp()
    onState?(state)
  }

  /// Types an in-keyboard dictation's text only in the field the user stopped in; in any other it stays in History.
  private func localFinished(_ text: String) {
    let now = document
    guard !now.isEmpty, now == defaults.string(forKey: DictationChannel.requestDocumentKey) else { return }
    onText?(text)
  }

  /// While recording: stops and drops the result; the request id moves on, so the text that comes back answers
  /// an older request and is never typed (the app still keeps it in History). After Done, while the app
  /// transcribes or cleans up: the app stops that work and keeps nothing, so a slow or stuck transcription
  /// never holds the keyboard.
  func cancel() {
    if let local, local.isActive {
      local.cancel()
      onState?(state)
      return
    }
    switch state {
    case .listening:
      defaults.set(UUID().uuidString, forKey: DictationChannel.requestIdKey)
      DictationChannel.post(DictationChannel.stop)
    case .transcribing, .cleaningUp:
      defaults.set(UUID().uuidString, forKey: DictationChannel.requestIdKey)  // a result already on its way is not typed
      DictationChannel.post(DictationChannel.cancel)
    case .idle, .needsApp, .unavailable:
      return
    }
    onState?(state)
  }

  private func newRequest() {
    defaults.set(UUID().uuidString, forKey: DictationChannel.requestIdKey)
    stampDocument()
  }

  /// The field's identifier, empty while the keyboard is closed: Swift declares `documentIdentifier` non-optional but
  /// iOS hands back nil then, and reading it straight crashes the keyboard (an in-keyboard dictation can finish after
  /// the keyboard closed).
  private var document: String {
    ((controller?.textDocumentProxy as? NSObject)?.value(forKey: "documentIdentifier") as? UUID)?.uuidString ?? ""
  }

  private func stampDocument() { defaults.set(document, forKey: DictationChannel.requestDocumentKey) }

  /// Types the result once, and only the answer to the latest request.
  private func changed() {
    onState?(state)
    if DictationChannel.takeFailure(of: requestId, from: defaults) { onNotice?(LocalDictation.keptMessage) }
    let id = defaults.string(forKey: DictationChannel.resultIdKey) ?? ""
    guard !id.isEmpty, id == defaults.string(forKey: DictationChannel.requestIdKey),
          id != defaults.string(forKey: DictationChannel.deliveredIdKey),
          let text = defaults.string(forKey: DictationChannel.resultKey), !text.isEmpty else { return }
    // another field (this or a later keyboard): leave it untyped; it is in History
    guard document == defaults.string(forKey: DictationChannel.requestDocumentKey) else { return }
    defaults.set(id, forKey: DictationChannel.deliveredIdKey)
    onText?(text)
  }

  /// Keyboards have no public way to open their app (NSExtensionContext.open is for Today and iMessage
  /// extensions, and UIApplication.open is unavailable to extensions). Like other dictation keyboards, we
  /// find the UIApplication in the responder chain and send it openURL:options:completionHandler:.
  private func openApp() {
    typealias OpenFn = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?) -> Void
    let sel = NSSelectorFromString("openURL:options:completionHandler:")
    var responder: UIResponder? = controller
    while let r = responder {
      if r.isKind(of: UIApplication.self), r.responds(to: sel) {
        let fn = unsafeBitCast(r.method(for: sel), to: OpenFn.self)
        fn(r, sel, DictationChannel.url(request: requestId) as NSURL, [:] as NSDictionary, nil)
        return
      }
      responder = r.next
    }
  }
}
