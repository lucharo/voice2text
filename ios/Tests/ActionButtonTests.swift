import Foundation
import Testing
@testable import V2T

struct ActionButtonTests {
  /// Identifiers as Apple ships them: the 15 Pro was the first with the button, the plain 15 the last without.
  @Test(arguments: [
    ("iPhone14,7", false),  // iPhone 14
    ("iPhone15,4", false),  // iPhone 15
    ("iPhone16,1", true),   // iPhone 15 Pro
    ("iPhone17,3", true),   // iPhone 16
    ("iPhone17,5", true),   // iPhone 16e
    ("iPhone18,1", true),   // iPhone 17 Pro
    ("iPad16,3", false), ("arm64", false), ("", false),
  ]) func onlyIPhonesWithTheButtonSayHowToUseIt(model: String, has: Bool) {
    #expect(ActionButton.exists(on: model) == has)
  }
}
