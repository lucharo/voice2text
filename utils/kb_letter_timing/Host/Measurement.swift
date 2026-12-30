import QuartzCore
import UIKit

@MainActor final class Pad: UIView {
  var measurement: Measurement?
  override var canBecomeFirstResponder: Bool { false }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard let touch = touches.first, let measurement else { return }
    let p = touch.location(in: self), area = bounds
    let index = Trial.letters.indices.min { a, b in
      func distance(_ i: Int) -> CGFloat {
        let q = Trial.marker(i, in: area)
        return hypot(q.x - p.x, q.y - p.y)
      }
      return distance(a) < distance(b)
    }!
    measurement.down[index] = touch.timestamp
    measurement.active = index
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    if let i = measurement?.active { measurement?.up[i] = touches.first?.timestamp }
    measurement?.active = nil
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    measurement?.active = nil
  }
}

@MainActor final class Measurement: NSObject, UITextViewDelegate {
  private struct Change {
    let time: Double, letter: Character
    var shown: Double?
  }

  let block: Int
  private let link: UIUpdateLink
  private var changes = [Change](), frames = [Double]()
  private var previousLength = 0, replaying = false
  var active: Int?
  var down = [Int: Double](), up = [Int: Double]()

  init(block: Int, field: UITextView) {
    self.block = block
    link = UIUpdateLink(view: field)
    super.init()
    field.delegate = self
    link.addAction(to: .afterCATransactionCommit) { [weak self] _, info in
      guard let self, !self.down.isEmpty else { return }
      let shown = info.estimatedPresentationTime
      frames.append(shown)
      for i in changes.indices.reversed() {
        if changes[i].shown != nil { break }
        changes[i].shown = shown
      }
    }
    link.isEnabled = true
  }

  func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
    let delay = Trial.blocks[block].delay
    guard delay > 0, !replaying, !text.isEmpty else { return true }
    // Do not block the main thread or hold up a frame already in flight.
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self, weak textView] in
      guard let self, let textView, textView.isFirstResponder,
            NSMaxRange(range) <= textView.textStorage.length else { return }
      self.replaying = true
      if textView.selectedRange != range { textView.selectedRange = range }
      textView.insertText(text)
      self.replaying = false
    }
    return false
  }

  func textViewDidChange(_ textView: UITextView) {
    let time = CACurrentMediaTime()
    let length = textView.textStorage.length
    defer { previousLength = length }
    guard length > previousLength, let letter = textView.text.lowercased().last else { return }
    changes.append(Change(time: time, letter: letter))
  }

  func finish(initial: String) throws -> String {
    link.isEnabled = false
    let trial = Trial.blocks[block], process = ProcessInfo.processInfo
    let base: [String: Any] = ["block": block, "keyboard": trial.keyboard, "delay": trial.delay]
    var lines = [String]()
    func row(_ values: [String: Any]) throws {
      let data = try JSONSerialization.data(withJSONObject: base.merging(values) { _, v in v }, options: .sortedKeys)
      lines.append(String(decoding: data, as: UTF8.self))
    }
    // A passive link skips idle frames. Estimate one active frame from the closest observed updates.
    let gaps = zip(frames, frames.dropFirst()).map { $1 - $0 }.filter { $0 > 0 }
    func number(_ value: Double?) -> Any { value as Any? ?? NSNull() }
    try row(["type": "block", "count": Trial.letters.count, "interval": Trial.interval, "changes": changes.count, "initial": initial,
             "lowPower": process.isLowPowerModeEnabled, "thermal": process.thermalState.rawValue,
             "frameMs": number(gaps.min().map { $0 * 1000 })])
    for (i, letter) in Trial.letters.enumerated() {
      let start = down[i]
      let end = start.map { min($0 + Trial.interval, down[i + 1] ?? .infinity) }
      let change = changes.first { $0.time >= (start ?? .infinity) && $0.time < (end ?? 0) && $0.letter == letter }
      let updates = frames.filter { $0 >= (start ?? .infinity) && $0 < (end ?? 0) }.count
      let duration = (end ?? 0) - (start ?? 0)
      try row(["type": "letter", "index": i, "down": number(start), "up": number(up[i]),
               "changed": number(change?.time), "shown": number(change?.shown), "updates": updates,
               "rate": number(duration > 0 ? Double(updates) / duration : nil)])
    }
    return lines.joined(separator: "\n") + "\n"
  }
}
