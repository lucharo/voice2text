import Foundation

enum Trial {
  static let letters = Array("a little bird flew over the hill and landed beside a quiet lake")
  static let blocks: [(keyboard: String, delay: Int)] = [
    ("apple", 30), ("v2t", 30), ("apple", 0), ("v2t", 0),
    ("apple", 0), ("v2t", 0), ("apple", 0),
  ]
  #if targetEnvironment(simulator)
  static let interval = 1.0  // a Simulator only shows that the test works, and may take longer than 250 ms a letter
  #else
  static let interval = 0.250
  #endif
  static let hold = 0.060

  // One pad location per index: losing a touch cannot renumber later letters.
  static func marker(_ index: Int, in rect: CGRect) -> CGPoint {
    let rows = (letters.count + 7) / 8
    return CGPoint(x: rect.minX + (CGFloat(index % 8) + 0.5) * rect.width / 8,
                   y: rect.minY + (CGFloat(index / 8) + 0.5) * rect.height / CGFloat(rows))
  }
}
