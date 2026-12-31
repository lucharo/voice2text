import XCTest

/// Screenshots of the keyboard's recording view, using the keyboard's preview mode (V2T_PREVIEW_RECORDING),
/// which needs no microphone session or Full Access; and of the numbers and symbols pages.
@MainActor final class RecordingViewUITests: XCTestCase {
  let app = XCUIApplication.v2t()

  func key(_ id: String) -> XCUIElement { app.descendants(matching: .any)["key.\(id)"] }

  func showKeyboard(preview: String?) {
    continueAfterFailure = false
    app.launchEnvironment["V2T_LAYOUT"] = "en"
    if let preview { app.launchEnvironment["V2T_PREVIEW_RECORDING"] = preview } else { app.launchEnvironment.removeValue(forKey: "V2T_PREVIEW_RECORDING") }
    app.launch()
    // a fresh Simulator clone has not added the keyboard yet: add it once, as KeyboardUITests does
    if !keyboardIsOn(app, timeout: 5) {
      app.terminate()
      allowFullAccess()
      app.launch()
    }
    openTab(app, "Try")
    let field = app.textFields["v2t.try"]
    XCTAssertTrue(field.waitForExistence(timeout: 10))
    sleep(2)  // the setup list settles before the field is tapped
    field.tap()
    // while the recording view is up the keys are hidden from accessibility, so look for the panel instead
    let v2t = preview == nil || preview == "done" ? key("letters-q") : app.staticTexts["v2t.recording.status"]
    for _ in 0..<5 where !v2t.waitForExistence(timeout: 3) {
      // a fresh Simulator's Apple keyboard first shows a one-time introduction with a Continue button
      if app.buttons["Continue"].exists { app.buttons["Continue"].tap(); continue }
      let globe = app.buttons["Next keyboard"]
      if globe.exists { globe.tap() }
    }
    XCTAssertTrue(v2t.waitForExistence(timeout: 10), app.debugDescription)
    if preview != nil, preview != "done" { XCTAssertFalse(key("letters-q").exists, "keys under the recording view are still in the accessibility tree") }
    sleep(2)  // let the preview waveform fill
  }

  func testRecordingView() {
    showKeyboard(preview: "listening")
    XCTAssertTrue(app.buttons["v2t.recording.done"].isHittable && app.buttons["v2t.recording.cancel"].isHittable)
    shot("rec-listening")
    app.terminate()
    showKeyboard(preview: "loading")
    XCTAssertEqual(app.staticTexts["v2t.recording.status"].label, "Loading the model after\nthe update… Just a moment!")
    XCTAssertTrue(app.buttons["v2t.recording.cancel"].isHittable)
    shot("rec-loading")
    app.terminate()
    showKeyboard(preview: "transcribing")
    XCTAssertFalse(app.buttons["v2t.recording.done"].isHittable)
    // a slow transcription can always be ended from the keyboard
    XCTAssertTrue(app.buttons["v2t.recording.cancel"].isHittable)
    // the wait after Done counts up in tenths of a second: the stage is the label, the time its value
    let status = app.staticTexts["v2t.recording.status"]
    XCTAssertEqual(status.label, "Transcribing…")
    let first = "\(status.value ?? "")"
    sleep(1)
    let later = "\(status.value ?? "")"
    XCTAssertTrue(first.hasSuffix(" s") && later.hasSuffix(" s") && first != later, "timer not ticking: \(first) then \(later)")
    shot("rec-transcribing")
    app.terminate()
    showKeyboard(preview: "cleaningUp")
    XCTAssertEqual(app.staticTexts["v2t.recording.status"].label, "Cleaning up…")
    XCTAssertTrue(app.buttons["v2t.recording.cancel"].isHittable)
    shot("rec-cleaning-up")
    app.terminate()
  }

  /// On iPad the waveform runs the panel's whole width in both orientations (#227): the bars at its left end move
  /// like those at its right. With fewer levels than bars, the left end stayed a row of flat dots.
  func testTheIPadWaveformFillsThePanel() throws {
    try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad only")
    defer { XCUIDevice.shared.orientation = .portrait }
    for (orientation, name) in [(UIDeviceOrientation.portrait, "portrait"), (.landscapeLeft, "landscape")] {
      XCUIDevice.shared.orientation = orientation
      showKeyboard(preview: "listening")
      let status = app.staticTexts["v2t.recording.status"].frame, done = app.buttons["v2t.recording.done"].frame
      let screenshot = XCUIScreen.main.screenshot()
      // the bars start 12 pt in from the panel's left edge and sit between the timer and the buttons
      let band = CGRect(x: 0, y: status.maxY + 4, width: app.frame.width, height: done.minY - 4 - status.maxY - 4)
      let left = Self.tallestBar(in: screenshot.image, band: band, from: 12, bars: 10)
      let right = Self.tallestBar(in: screenshot.image, band: band, from: 12 + 6 * (floor((app.frame.width - 24) / 6) - 10), bars: 10)
      shot("rec-ipad-\(name)")
      // a bar with no level is a 3 pt dot; the preview's quietest level draws a bar several times taller
      XCTAssertGreaterThan(right, 6, "\(name): no bars measured at the right end (the measurement itself failed)")
      XCTAssertGreaterThan(left, 6, "\(name): the left end of the waveform is flat (\(left) pt) while the right moves (\(right) pt)")
      app.terminate()
    }
  }

  /// The tallest of `bars` bars (one every 6 pt, 3 pt wide, from x = `from`) inside `band`, in points: the longest
  /// vertical run of pixels that differ from the panel's background at each bar's centre.
  static func tallestBar(in image: UIImage, band: CGRect, from: CGFloat, bars: Int) -> CGFloat {
    // redrawn upright at 2x: a landscape screenshot's pixels can be stored rotated, its size never is
    let format = UIGraphicsImageRendererFormat()
    format.scale = 2
    let upright = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
    guard let cg = upright.cgImage else { return 0 }
    let scale: CGFloat = 2
    var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let ctx = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
      return true
    }
    guard drawn else { return 0 }
    func luminance(_ x: Int, _ y: Int) -> Double {
      let i = (y * cg.width + x) * 4
      return (0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])) / 255
    }
    let top = Int(band.minY * scale), bottom = Int(band.maxY * scale)
    let background = luminance(Int(6 * scale), (top + bottom) / 2)  // left of the first bar
    var tallest = 0
    for b in 0..<bars {
      let x = Int((from + CGFloat(b) * 6 + 1.5) * scale)
      var run = 0
      for y in top..<bottom {
        run = abs(luminance(x, y) - background) > 0.3 ? run + 1 : 0
        tallest = max(tallest, run)
      }
    }
    return CGFloat(tallest) / scale
  }

  /// Once the text is in, the keys are back and the bar says how long it took, for a moment.
  func testTheBarSaysHowQuickItWas() {
    showKeyboard(preview: "done")
    let notice = app.staticTexts["v2t.notice"]
    XCTAssertTrue(notice.waitForExistence(timeout: 5))
    XCTAssertEqual(notice.label, "Done in 1.4 s")
    shot("rec-done-in")
    key("letters-a").tap()  // typing again brings the suggestions back
    let gone = Date().addingTimeInterval(3)
    while notice.exists, Date() < gone { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
    XCTAssertFalse(notice.exists, "the notice stays after a key")
    app.terminate()
  }

  func testNumbersPage() {
    showKeyboard(preview: nil)
    key("page").tap()
    XCTAssertTrue(key("numbers-1").waitForExistence(timeout: 5))
    shot("numbers-page")
    key("symbols").tap()
    shot("symbols-page")
  }
}
