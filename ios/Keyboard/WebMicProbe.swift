import UIKit
import WebKit

/// #243 feasibility probe, not for release: can the keyboard record through WebKit? AVAudioEngine in the keyboard's
/// own process is refused (kAUStartIO fails), but a WKWebView captures media in WebKit's own processes. An
/// invisible web view asks for the microphone with getUserMedia, counts the samples it gets for about 2 s, and the
/// result goes to `micProbeResult` beside MicProbe's, for the app to show (V2T_MIC_PROBE_READ=1).
@MainActor final class WebMicProbe: NSObject, WKUIDelegate, WKScriptMessageHandler {
  private static var running: WebMicProbe?
  private var webView: WKWebView?
  private var steps: [String] = []

  static func runIfAsked(in view: UIView) {
    let d = Settings.shared.defaults
    guard d.bool(forKey: "webMicProbe"), running == nil else { return }
    d.set(false, forKey: "webMicProbe")
    let p = WebMicProbe()
    running = p
    p.start(in: view)
  }

  private func finish(_ line: String) {
    steps.append(line)
    let d = Settings.shared.defaults
    d.set(((d.string(forKey: "micProbeResult") ?? "") + " || web: " + steps.joined(separator: "; ")), forKey: "micProbeResult")
    webView?.removeFromSuperview()
    webView = nil
    Self.running = nil
  }

  private func start(in view: UIView) {
    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    config.userContentController.add(self, name: "probe")
    let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
    w.alpha = 0.01  // in the window, not hidden: WebKit throttles a web view outside one
    w.uiDelegate = self
    view.addSubview(w)
    webView = w
    let page = """
    <html><body><script>
    const post = m => window.webkit.messageHandlers.probe.postMessage(m);
    (async () => {
      try {
        if (navigator.audioSession) navigator.audioSession.type = 'play-and-record';
        const s = await navigator.mediaDevices.getUserMedia({audio: true});
        const ctx = new AudioContext();
        const src = ctx.createMediaStreamSource(s);
        const proc = ctx.createScriptProcessor(4096, 1, 1);
        let frames = 0, peak = 0;
        proc.onaudioprocess = e => { const d = e.inputBuffer.getChannelData(0); frames += d.length; for (const v of d) peak = Math.max(peak, Math.abs(v)); };
        src.connect(proc); proc.connect(ctx.destination);
        post('stream ok, rate ' + ctx.sampleRate + ', state ' + ctx.state);
        setTimeout(() => { s.getTracks().forEach(t => t.stop()); ctx.close(); post('done frames ' + frames + ' peak ' + peak.toFixed(4)); }, 2000);
      } catch (e) { post('done error ' + e.name + ': ' + e.message); }
    })();
    </script></body></html>
    """
    w.loadHTMLString(page, baseURL: URL(string: "https://v2t-mic-probe.invalid/"))
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
      if let self, self.webView != nil { self.finish("timeout") }
    }
  }

  func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
               type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
    steps.append("permission asked")
    decisionHandler(type == .microphone ? .grant : .deny)
  }

  nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    let text = "\(message.body)"
    MainActor.assumeIsolated {
      if text.hasPrefix("done") { finish(text) } else { steps.append(text) }
    }
  }
}
