@preconcurrency import AVFoundation
import UIKit
import WebKit
#if V2T_TESTS
@testable import V2T
#endif

/// The keyboard's own microphone (#243). iOS refuses a keyboard extension's AVAudioEngine (`kAUStartIO` fails), but a
/// web view records with getUserMedia: WebKit captures in its own processes, outside the keyboard's audio limits. So
/// an invisible web view in the keyboard records, its page sends the samples here as 16-bit PCM, and they are turned
/// into 16 kHz mono floats, as the app's `Recorder` gives. Nothing leaves the phone: the page is a string with no
/// network access, and the audio goes only to this process.
///
/// WebKit behaviour Apple does not promise: Lockdown Mode restricts it, and any iOS release may change it. Every
/// failure before the first audio is reported through `onFailure`, and the keyboard then opens the app as before.
final class WebAudioCapture: NSObject, AudioSource, @unchecked Sendable {
  /// Called on the main actor when recording fails: `heardAudio` false when no sample ever arrived (no permission,
  /// Lockdown Mode, WebKit refused), true when the microphone stopped mid-recording (a call, Siri).
  var onFailure: (@MainActor (_ reason: String, _ heardAudio: Bool) -> Void)?
  /// Seconds from begin() to the first samples, for the debug log.
  private(set) var firstAudioAfter: TimeInterval?

  private let lock = NSLock()
  private var samples: [Float] = []
  private var capturing = false
  private var lastLevel: Float = 0
  private var heardAudio = false
  /// Reset on each start/switch attempt so a mid-recording switch still times out if the new mic never produces audio.
  private var heardAudioInCurrentAttempt = false
  private var label = ""
  private var began: Date?
  private var converter: AVAudioConverter?
  private var sourceRate: Double = 0
  private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
  /// Counts recordings, so a late timeout or message from an earlier one is ignored.
  private var attempt = 0

  @MainActor private var webView: WKWebView?
  @MainActor private var pageLoaded = false
  /// begin() came before the page had loaded: start once it has.
  @MainActor private var startWhenLoaded = false
  @MainActor private var pageDelegate: PageDelegate?
  /// The choice requested by the latest begin() or switchMicrophone(to:), used if "ready" arrives after the call.
  @MainActor private var pendingChoice: MicrophoneChoice = .iPhone

  /// Test seams (nil in production, where the real WKWebView, DispatchQueue and Settings are used).
  @MainActor var pageExecutor: ((String) -> Void)?
  @MainActor var timeoutScheduler: ((TimeInterval, @escaping @MainActor () -> Void) -> Void)?
  @MainActor var microphoneChoiceProvider: (() -> MicrophoneChoice)?

  /// Seconds to wait for the first samples before giving up and falling back to the app.
  static let firstAudioTimeout: TimeInterval = 3

  var running: Bool { lock.lock(); defer { lock.unlock() }; return capturing }
  func warmUp() throws {}
  func coolDown() {}

  /// Loads the page into an invisible web view in `view`, ready to record, without opening the microphone; call when
  /// the keyboard appears, so the mic key does not wait for WebKit to start.
  @MainActor func prepare(in view: UIView) {
    if let w = webView, w.superview === view { return }
    webView?.removeFromSuperview()
    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    config.userContentController.add(WeakHandler(self), name: "v2t")
    let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
    w.alpha = 0.01  // in the window and not hidden: WebKit throttles a web view outside one
    w.isUserInteractionEnabled = false
    w.isAccessibilityElement = false
    w.accessibilityElementsHidden = true
    let delegate = pageDelegate ?? PageDelegate()
    pageDelegate = delegate
    w.uiDelegate = delegate
    view.insertSubview(w, at: 0)
    webView = w
    pageLoaded = false
    w.loadHTMLString(Self.page, baseURL: URL(string: "https://v2t-keyboard.invalid/"))
  }

  /// Drops the web view (the keyboard closed).
  @MainActor func tearDown() {
    stopPage()
    webView?.removeFromSuperview()
    webView = nil
    pageLoaded = false
    startWhenLoaded = false
  }

  func begin() {
    lock.lock()
    samples = []; lastLevel = 0; heardAudio = false; heardAudioInCurrentAttempt = false; capturing = true; began = Date(); firstAudioAfter = nil
    attempt += 1
    let current = attempt
    lock.unlock()
    MainActor.assumeIsolated {
      let choice = microphoneChoiceProvider?() ?? Settings.shared.microphoneChoice
      startCapture(choice: choice, attempt: current)
    }
  }

  /// Switches the active microphone mid-dictation while keeping already-captured samples (#248).
  func switchMicrophone(to choice: MicrophoneChoice) throws {
    lock.lock()
    guard capturing else { lock.unlock(); return }
    heardAudioInCurrentAttempt = false
    attempt += 1
    let current = attempt
    lock.unlock()
    MainActor.assumeIsolated {
      stopPage()
      startCapture(choice: choice, attempt: current)
    }
  }

  @MainActor private var hasPage: Bool { pageExecutor != nil || webView != nil }

  @MainActor private func eval(_ js: String) {
    if let pageExecutor {
      pageExecutor(js)
    } else {
      webView?.evaluateJavaScript(js, completionHandler: nil)
    }
  }

  @MainActor private func startCapture(choice: MicrophoneChoice, attempt current: Int) {
    guard hasPage else { fail("no web view", attempt: current); return }
    pendingChoice = choice
    let call = "start(\(choice == .iPhone), \(current))"
    if pageLoaded { eval(call) } else { startWhenLoaded = true }
    let check: @MainActor () -> Void = { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let silent = self.capturing && !self.heardAudioInCurrentAttempt && self.attempt == current
      self.lock.unlock()
      if silent { self.fail("no audio from the microphone after \(Int(Self.firstAudioTimeout)) s", attempt: current) }
    }
    if let timeoutScheduler {
      timeoutScheduler(Self.firstAudioTimeout, check)
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstAudioTimeout) {
        MainActor.assumeIsolated { check() }
      }
    }
  }

  func end() -> [Float] {
    lock.lock()
    capturing = false
    let out = samples
    samples = []
    lock.unlock()
    MainActor.assumeIsolated { stopPage() }
    return out
  }

  func captured(from offset: Int) -> [Float] {
    lock.lock(); defer { lock.unlock() }
    return capturing && offset < samples.count ? Array(samples[max(0, offset)...]) : []
  }

  var level: Float { lock.lock(); defer { lock.unlock() }; return capturing ? lastLevel : 0 }

  /// What WebKit calls the input ("iPhone Microphone"), once recording has started.
  var microphone: Microphone? {
    lock.lock(); defer { lock.unlock() }
    return capturing && !label.isEmpty ? Microphone(name: label) : nil
  }

  /// The page's start call for the microphone requested by begin() or switchMicrophone(to:): "This iPhone" asks for
  /// the built-in one, as the app's `Recorder` does, so a wired headset does not take over.
  @MainActor private var startCall: String {
    lock.lock(); let current = attempt; lock.unlock()
    return "start(\(pendingChoice == .iPhone), \(current))"
  }

  @MainActor private func stopPage() {
    startWhenLoaded = false
    if pageLoaded { eval("stop()") }
  }

  @MainActor private func fail(_ reason: String, attempt current: Int) {
    lock.lock()
    guard current == attempt, capturing else { lock.unlock(); return }
    let heard = heardAudio
    lock.unlock()
    stopPage()
    onFailure?(reason, heard)
  }

  @MainActor func received(_ body: Any) {
    guard let m = body as? [String: Any], let kind = m["t"] as? String else { return }
    if kind != "ready" {
      // a message from an earlier recording's start (one that resolved after Stop) is not this recording's
      lock.lock(); let current = attempt; lock.unlock()
      guard (m["g"] as? Int) == current else { return }
    }
    switch kind {
    case "ready":
      pageLoaded = true
      if startWhenLoaded { startWhenLoaded = false; eval(startCall) }
    case "started":
      lock.lock()
      label = m["label"] as? String ?? ""
      sourceRate = m["rate"] as? Double ?? 0
      converter = nil  // made for this recording's rate with its first samples
      lock.unlock()
    case "pcm":
      guard let b64 = m["d"] as? String, let data = Data(base64Encoded: b64) else { return }
      append(data)
    case "error":
      lock.lock(); let current = attempt; lock.unlock()
      fail("\(m["name"] as? String ?? "Error"): \(m["message"] as? String ?? "")", attempt: current)
    case "ended":
      lock.lock(); let current = attempt; lock.unlock()
      fail("the microphone stopped", attempt: current)
    default: break
    }
  }

  /// 16-bit samples at the page's rate to 16 kHz floats.
  private func append(_ data: Data) {
    lock.lock()
    guard capturing, sourceRate > 0 else { lock.unlock(); return }
    if converter == nil, let from = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false) {
      converter = AVAudioConverter(from: from, to: target)
    }
    let conv = converter, rate = sourceRate
    lock.unlock()
    guard let conv else { return }
    let count = data.count / 2
    guard count > 0, let input = AVAudioPCMBuffer(pcmFormat: conv.inputFormat, frameCapacity: AVAudioFrameCount(count)),
          let ch = input.floatChannelData?[0] else { return }
    data.withUnsafeBytes { raw in
      let s = raw.bindMemory(to: Int16.self)
      for i in 0..<count { ch[i] = Float(s[i]) / 32768 }
    }
    input.frameLength = AVAudioFrameCount(count)
    let capacity = AVAudioFrameCount(Double(count) * target.sampleRate / rate + 32)
    guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
    nonisolated(unsafe) var fed = false
    var error: NSError?
    conv.convert(to: out, error: &error) { _, status in
      if fed { status.pointee = .noDataNow; return nil }
      fed = true
      status.pointee = .haveData
      return input
    }
    guard error == nil, let o = out.floatChannelData else { return }
    let chunk = Array(UnsafeBufferPointer(start: o[0], count: Int(out.frameLength)))
    let rms = chunk.isEmpty ? 0 : (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot()
    lock.lock()
    if capturing {
      samples += chunk
      lastLevel = rms
      heardAudioInCurrentAttempt = true
      if !heardAudio, let began { heardAudio = true; firstAudioAfter = Date().timeIntervalSince(began) }
    }
    lock.unlock()
  }

  /// The page: getUserMedia with the voice processing off (the app's microphone records raw input too), each block of
  /// samples posted as base64 16-bit PCM at the context's own rate.
  static let page = """
  <!doctype html><html><body><script>
  const post = m => window.webkit.messageHandlers.v2t.postMessage(m);
  let stream = null, ctx = null, src = null, proc = null, cur = -1;
  function b64(i16) {
    const u = new Uint8Array(i16.buffer); let s = '';
    for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode.apply(null, u.subarray(i, i + 0x8000));
    return btoa(s);
  }
  const raw = { echoCancellation: false, noiseSuppression: false, autoGainControl: false, channelCount: 1 };
  const builtIn = label => /iphone|ipad|built-in/i.test(label || '');
  async function start(wantBuiltIn, g) {
    cur = g;
    const gone = () => cur !== g;  // stop(), or a newer start, came while this one awaited
    const drop = st => { if (st) st.getTracks().forEach(t => t.stop()); };
    let st = null, c = null;
    try {
      if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) throw { name: 'Unavailable', message: 'getUserMedia is not available' };
      if (navigator.audioSession) navigator.audioSession.type = 'play-and-record';
      st = await navigator.mediaDevices.getUserMedia({ audio: raw });
      if (gone()) { drop(st); return; }
      const first = st.getAudioTracks()[0];
      if (wantBuiltIn && first && first.label && !builtIn(first.label)) {
        // another input took over (a wired headset): ask for the built-in microphone by its id, or give up
        drop(st); st = null;
        const mic = (await navigator.mediaDevices.enumerateDevices()).find(d => d.kind === 'audioinput' && builtIn(d.label));
        if (gone()) return;
        if (!mic) throw { name: 'WrongInput', message: 'the built-in microphone is not available' };
        st = await navigator.mediaDevices.getUserMedia({ audio: Object.assign({ deviceId: { exact: mic.deviceId } }, raw) });
        if (gone()) { drop(st); return; }
        if (!builtIn(st.getAudioTracks()[0].label)) throw { name: 'WrongInput', message: 'the built-in microphone was not given' };
      } else if (!wantBuiltIn && first && builtIn(first.label)) {
        // user asked for a connected headset: switch to an external audio input if one is available (#248)
        const ext = (await navigator.mediaDevices.enumerateDevices()).find(d => d.kind === 'audioinput' && d.label && !builtIn(d.label));
        if (gone()) { drop(st); return; }
        if (ext) {
          drop(st); st = null;
          st = await navigator.mediaDevices.getUserMedia({ audio: Object.assign({ deviceId: { exact: ext.deviceId } }, raw) });
          if (gone()) { drop(st); return; }
        }
      }
      c = new AudioContext();
      if (c.state !== 'running') await c.resume();
      if (gone()) { drop(st); c.close(); return; }
      // this start is the current one: only now does it take the globals stop() ends
      stream = st; ctx = c;
      src = ctx.createMediaStreamSource(stream);
      proc = ctx.createScriptProcessor(2048, 1, 1);
      proc.onaudioprocess = e => {
        if (gone()) return;
        const d = e.inputBuffer.getChannelData(0), o = new Int16Array(d.length);
        for (let i = 0; i < d.length; i++) { const v = Math.max(-1, Math.min(1, d[i])); o[i] = v < 0 ? v * 32768 : v * 32767; }
        post({ t: 'pcm', g, d: b64(o) });
      };
      src.connect(proc); proc.connect(ctx.destination);
      const track = stream.getAudioTracks()[0];
      track.onended = () => { if (!gone()) post({ t: 'ended', g }); };
      post({ t: 'started', g, rate: ctx.sampleRate, label: track.label || '' });
    } catch (e) {
      if (gone()) { drop(st); if (c) c.close(); return; }
      drop(st); if (c) c.close();
      if (navigator.audioSession) navigator.audioSession.type = 'ambient';
      cur = -1;
      post({ t: 'error', g, name: (e && e.name) || 'Error', message: (e && e.message) || String(e) });
    }
  }
  function stop() {
    cur = -1;
    try {
      if (proc) { proc.onaudioprocess = null; proc.disconnect(); }
      if (src) src.disconnect();
      if (stream) stream.getTracks().forEach(t => { t.onended = null; t.stop(); });
      if (ctx) ctx.close();
      // release play-and-record so other apps' music is not held at call/record routing after dictation (#112)
      if (navigator.audioSession) navigator.audioSession.type = 'ambient';
    } catch (e) {}
    stream = ctx = src = proc = null;
  }
  post({ t: 'ready' });
  </script></body></html>
  """
}

/// Grants the page the microphone: the keyboard asked for it itself (the mic key), and WebKit asks here first.
@MainActor private final class PageDelegate: NSObject, WKUIDelegate {
  func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
               type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
    decisionHandler(type == .microphone ? .grant : .deny)
  }
}

/// The content controller keeps its handlers alive; this keeps it from keeping the capture alive.
@MainActor private final class WeakHandler: NSObject, WKScriptMessageHandler {
  weak var target: WebAudioCapture?
  init(_ target: WebAudioCapture) { self.target = target }
  nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    MainActor.assumeIsolated { target?.received(message.body) }
  }
}
