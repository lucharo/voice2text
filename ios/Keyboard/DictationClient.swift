import UIKit

/// The keyboard's side of dictation. With a warm session in the app, the mic key records in place through the app.
/// Without one, the keyboard records and transcribes by itself (`local`, #243) when it can; otherwise it opens the
/// v2t app once (the only route iOS leaves a keyboard), which starts the session and sends the user back.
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

  var state: DictationState {
    guard controller?.hasFullAccess == true else { return .unavailable }
    if let local, local.isActive { return local.state }
    let beat = defaults.double(forKey: DictationChannel.heartbeatKey)
    guard Date().timeIntervalSince1970 - beat < DictationChannel.heartbeatTimeout else { return .needsApp }
    return DictationState(rawValue: defaults.string(forKey: DictationChannel.stateKey) ?? "") ?? .needsApp
  }

  func attach() {
    observer = DictationChannel.observe(DictationChannel.changed) { [weak self] in self?.changed() }
    changed()  // a result that finished while the keyboard was away (the user was in the v2t app)
  }

  /// The keyboard closed: an in-keyboard recording ends unkept (nothing could type it); one already transcribing
  /// carries on into History.
  func detach() {
    observer = nil
    if let local, local.state == .listening { local.cancel() }
  }

  /// The levels for the recording panel's waveform: the keyboard's own while it records, else the app's file.
  func levels() -> [Float]? {
    if let local, local.isActive { return local.levels }
    return DictationChannel.readLevels()
  }

  /// The microphone the recording panel names: the keyboard's own while it records, else the app's.
  func microphone() -> Microphone? {
    if let local, local.isActive { return local.microphone }
    return DictationChannel.readMicrophone(from: defaults)
  }

  func toggle() {
    if let local, local.isActive {
      if local.state == .listening {
        stampDocument()  // the field the user is in when they stop is where the text goes
        local.stop()
      }
      onState?(state)
      return
    }
    // no speech model yet (or deleted): open v2t, which offers the download, rather than record for nothing
    if defaults.bool(forKey: DictationChannel.modelMissingKey), state == .idle || state == .needsApp {
      newRequest()
      openApp()
      onState?(state)
      return
    }
    switch state {
    case .idle:
      newRequest()
      DictationChannel.post(DictationChannel.start)
    case .listening:
      stampDocument()  // the field the user is in when they stop is where the text goes
      DictationChannel.post(DictationChannel.stop)
    case .needsApp:
      newRequest()
      if let local, local.canRecord { local.start() } else { openApp() }
    case .transcribing, .cleaningUp, .unavailable:
      break
    }
    onState?(state)
  }

  /// The keyboard's own microphone could not record (no permission, Lockdown Mode, WebKit refused): as before #243,
  /// the app takes the dictation.
  func localCouldNotRecord() {
    guard let local, local.state == .listening else { return }
    local.cancel()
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
        fn(r, sel, DictationChannel.url as NSURL, [:] as NSDictionary, nil)
        return
      }
      responder = r.next
    }
  }
}
